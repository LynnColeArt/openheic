//! Optional per-layer full-search placement. No global pool or CPU registry.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const win = @import("affinity_windows.zig");
const mac = @import("affinity_macos.zig");
const os = builtin.os.tag;

pub const CpuAffinity = struct {
    /// Logical CPU IDs within the caller's mask on Linux and Windows.
    /// macOS requires null and determines placement itself.
    cpus: ?[]const u16 = null,
    /// Share the mask or prefer distinct cores. Advisory on macOS.
    placement: enum { shared, cores_first } = .cores_first,
    /// Zero-based partition of the available physical cores. Cooperating
    /// encoders use the same CPU set and partition count, with distinct indices.
    partition: u16 = 0,
    partitions: u16 = 1,
};

const capacity = 1024;
pub const Mask = std.StaticBitSet(capacity);

pub fn current() !Mask {
    if (os == .windows) {
        var mask = Mask.initEmpty();
        mask.masks[0] = try win.current();
        return mask;
    }
    if (os != .linux) return error.UnsupportedAffinity;
    var mask: Mask = undefined;
    if (linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &mask.masks) != 0)
        return error.AffinityUnavailable;
    return mask;
}

pub fn bind(mask: Mask) !void {
    if (os == .windows) {
        if (mask.count() != @popCount(mask.masks[0])) return error.CpuNotAllowed;
        return win.bind(mask.masks[0]);
    }
    if (os != .linux) return error.UnsupportedAffinity;
    // Zero denotes the current thread. Kernels can silently intersect a
    // requested set with a cpuset that changed since topology discovery.
    if (linux.syscall3(.sched_setaffinity, 0, @sizeOf(linux.cpu_set_t), @intFromPtr(&mask.masks)) != 0 or
        !(try current()).eql(mask)) return error.AffinityUnavailable;
}

pub fn restore(original: Mask) !void {
    // A failure before binding (including a denied syscall) can leave
    // the original mask intact. Preserve the actual error in that case.
    if (current()) |mask| {
        if (mask.eql(original)) return;
    } else |_| {}
    bind(original) catch return error.AffinityRestoreFailed;
}

pub fn pin(cpu: u16) !void {
    var mask = Mask.initEmpty();
    mask.set(cpu);
    try bind(mask);
}

// The first ID in a sibling list is a system-wide core key, including
// when that particular sibling is outside the process's permitted set.
const LinuxTopology = struct {
    fn key(_: LinuxTopology, cpu: usize) !u16 {
        if (builtin.os.tag != .linux) return error.UnsupportedAffinity;
        var buf: [96]u8 = undefined;
        const path = std.fmt.bufPrintZ(&buf, "/sys/devices/system/cpu/cpu{d}/topology/thread_siblings_list", .{cpu}) catch unreachable;
        const fd = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
        if (linux.errno(fd) != .SUCCESS) return error.TopologyUnavailable;
        defer _ = linux.close(@intCast(fd));
        const n = linux.read(@intCast(fd), &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return error.TopologyUnavailable;
        const end = std.mem.indexOfAny(u8, buf[0..n], ",-\n") orelse return error.TopologyUnavailable;
        const id = std.fmt.parseInt(u16, buf[0..end], 10) catch return error.TopologyUnavailable;
        if (id > cpu) return error.TopologyUnavailable;
        return id;
    }
};

pub const Plan = struct {
    group: Mask,
    // No CU ever has more than 35 luma directions.
    pins: [35]u16 = undefined,
    pinned: bool,
    automatic: usize,

    pub fn init(options: CpuAffinity) !Plan {
        if (os == .macos) {
            if (options.cpus != null) return error.UnsupportedAffinity;
            return fromCounts(options, try mac.Topology.init());
        }
        const allowed = try current();
        if (os == .windows) {
            const topology = if (options.placement == .shared and options.partitions == 1)
                win.Topology{}
            else
                try win.Topology.init();
            return build(options, allowed, &topology);
        }
        return build(options, allowed, LinuxTopology{});
    }

    fn fromCounts(options: CpuAffinity, topology: mac.Topology) !Plan {
        if (topology.logical > capacity) return error.TopologyUnavailable;
        var slots = Mask.initEmpty();
        slots.setRangeValue(.{ .start = 0, .end = topology.logical }, true);
        return build(options, slots, topology);
    }

    fn build(options: CpuAffinity, allowed: Mask, topology: anytype) !Plan {
        if (options.partition >= options.partitions) return error.InvalidAffinity;
        var selected = allowed;
        if (options.cpus) |cpus| {
            selected = Mask.initEmpty();
            for (cpus) |cpu| {
                if (cpu >= capacity or selected.isSet(cpu)) return error.InvalidAffinity;
                if (!allowed.isSet(cpu)) return error.CpuNotAllowed;
                selected.set(cpu);
            }
        }
        if (selected.count() == 0) return error.InvalidAffinity;
        if (options.placement == .shared and options.partitions == 1)
            return .{ .group = selected, .pinned = false, .automatic = selected.count() };

        // Stripe entire physical cores across partitions in increasing
        // order of their first allowed CPU. Place SMT siblings last.
        var seen = Mask.initEmpty();
        var owned = Mask.initEmpty();
        var primary = Mask.initEmpty();
        var siblings = Mask.initEmpty();
        var cores: usize = 0;
        var it = selected.iterator(.{});
        while (it.next()) |cpu| {
            const id = try topology.key(cpu);
            if (seen.isSet(id)) {
                if (owned.isSet(id)) siblings.set(cpu);
                continue;
            }
            seen.set(id);
            if (cores % options.partitions == options.partition) {
                owned.set(id);
                primary.set(cpu);
            }
            cores += 1;
        }
        if (options.partitions > cores) return error.InvalidAffinity;
        var plan = Plan{ .group = primary, .pinned = options.placement == .cores_first, .automatic = primary.count() };
        plan.group.setUnion(siblings);
        if (!plan.pinned) {
            plan.automatic = plan.group.count();
            return plan;
        }
        var i: usize = 0;
        for ([_]*const Mask{ &primary, &siblings }) |set| {
            var ids = set.iterator(.{});
            while (ids.next()) |cpu| {
                if (i == plan.pins.len) return plan;
                plan.pins[i] = @intCast(cpu);
                i += 1;
            }
        }
        return plan;
    }
};

// Worker bindings borrow the plan for the lifetime of one joined pool.
pub const Binding = union(enum) {
    cpu: u16,
    group: *const Mask,
    tag: i32,

    pub fn apply(self: Binding) !void {
        switch (self) {
            .cpu => |id| try pin(id),
            .group => |mask| try bind(mask.*),
            .tag => |tag| if (os == .macos) {
                mac.setTag(tag) catch |err| switch (err) {
                    error.UnsupportedAffinity => {},
                    else => return err,
                };
            } else unreachable,
        }
    }
};

pub const Scope = struct {
    plan: *const Plan,
    saved: if (os == .macos) ?i32 else Mask,

    pub fn capture(plan: *const Plan) !Scope {
        if (os == .macos) return .{ .plan = plan, .saved = try mac.currentTag() };
        const original = try current();
        if (!plan.group.subsetOf(original)) return error.CpuNotAllowed;
        return .{ .plan = plan, .saved = original };
    }

    pub fn inherited(self: *const Scope) bool {
        return os == .linux and !self.plan.pinned;
    }

    pub fn binding(self: *const Scope, index: usize) ?Binding {
        const plan = self.plan;
        if (os == .macos) {
            if (self.saved == null) return null;
            // Tag zero removes a hint. Shared workers request cache locality
            // together, while cores_first requests distinct affinity sets.
            const slot: usize = if (plan.pinned) plan.pins[index] else plan.group.findFirstSet().?;
            return .{ .tag = @intCast(slot + 1) };
        }
        if (plan.pinned) return .{ .cpu = plan.pins[index] };
        // Linux inherits the spawning thread's mask. Windows workers
        // start with process affinity and must apply the mask themselves.
        if (index != 0 and self.inherited()) return null;
        return .{ .group = &plan.group };
    }

    pub fn finish(self: *const Scope) !void {
        if (os == .macos) {
            const tag = self.saved orelse return;
            const active = mac.currentTag() catch return error.AffinityRestoreFailed;
            if (active != tag) mac.setTag(tag) catch return error.AffinityRestoreFailed;
            return;
        }
        return restore(self.saved);
    }
};

const mockCore = mac.Topology{ .physical = 6, .logical = 12 };

test {
    _ = win;
}

test "macOS divides physical and logical budgets without reserving CPUs" {
    const t = std.testing;
    const counts = mac.Topology{ .physical = 5, .logical = 10 };
    const a = try Plan.fromCounts(.{ .partitions = 2 }, counts);
    const b = try Plan.fromCounts(.{ .partitions = 2, .partition = 1 }, counts);
    try t.expectEqual(3, a.automatic);
    try t.expectEqual(2, b.automatic);
    try t.expectEqual(6, a.group.count());
    try t.expectEqual(4, b.group.count());
    try t.expectEqualSlices(u16, &.{ 0, 2, 4, 5, 7, 9 }, a.pins[0..6]);
    try t.expectError(error.InvalidAffinity, Plan.fromCounts(.{ .partitions = 6 }, counts));
}

test "sparse CPU sets keep siblings together and prefer distinct cores" {
    const t = std.testing;
    const ids = [_]u16{ 2, 4, 5, 7, 8, 10, 13 };
    var allowed = Mask.initEmpty();
    for (ids) |id| allowed.set(id);
    const full = try Plan.build(.{}, allowed, mockCore);
    try t.expectEqual(4, full.automatic);
    try t.expectEqualSlices(u16, &ids, full.pins[0..ids.len]);

    const even = try Plan.build(.{ .partitions = 2 }, allowed, mockCore);
    const odd = try Plan.build(.{ .partitions = 2, .partition = 1 }, allowed, mockCore);
    try t.expectEqualSlices(u16, &.{ 2, 5, 8 }, even.pins[0..3]);
    try t.expectEqualSlices(u16, &.{ 4, 7, 10, 13 }, odd.pins[0..4]);
    try t.expectEqual(2, even.automatic);
    try t.expectEqual(2, odd.automatic);
    for (ids) |id| try t.expect(even.group.isSet(id) != odd.group.isSet(id));
    const shared = try Plan.build(.{ .placement = .shared, .partitions = 2, .partition = 1 }, allowed, mockCore);
    try t.expect(shared.group.eql(odd.group));
    try t.expectEqual(4, shared.automatic);
    const subset = try Plan.build(.{ .cpus = &.{ 13, 8, 7 } }, allowed, mockCore);
    try t.expectEqualSlices(u16, &.{ 7, 8, 13 }, subset.pins[0..3]);
}

test "invalid affinity never widens the inherited mask" {
    const t = std.testing;
    var allowed = Mask.initEmpty();
    allowed.set(1);
    allowed.set(7);
    try t.expectError(error.CpuNotAllowed, Plan.build(.{ .cpus = &.{ 1, 2 } }, allowed, mockCore));
    try t.expectError(error.InvalidAffinity, Plan.build(.{ .cpus = &.{} }, allowed, mockCore));
    try t.expectError(error.InvalidAffinity, Plan.build(.{ .cpus = &.{ 1, 1 } }, allowed, mockCore));
    try t.expectError(error.InvalidAffinity, Plan.build(.{ .cpus = &.{1024} }, allowed, mockCore));
    try t.expectError(error.InvalidAffinity, Plan.build(.{ .partitions = 0 }, allowed, mockCore));
    try t.expectError(error.InvalidAffinity, Plan.build(.{ .partition = 1 }, allowed, mockCore));
    try t.expectError(error.InvalidAffinity, Plan.build(.{ .partitions = 2 }, allowed, mockCore));
}
