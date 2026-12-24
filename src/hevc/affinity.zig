//! Optional per-layer full-search placement. No global pool or CPU registry.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const CpuAffinity = struct {
    /// Linux logical CPU IDs. Null selects the calling thread's allowed set.
    cpus: ?[]const u16 = null,
    /// Share the selected mask or pin each participant to a distinct CPU.
    placement: enum { shared, cores_first } = .cores_first,
    /// Zero-based partition of the available physical cores. Cooperating
    /// encoders use the same CPU set and partition count, with distinct indices.
    partition: u16 = 0,
    partitions: u16 = 1,
};

const capacity = 1024;
pub const Mask = std.StaticBitSet(capacity);

pub fn current() !Mask {
    if (builtin.os.tag != .linux) return error.UnsupportedAffinity;
    var mask: Mask = undefined;
    if (linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &mask.masks) != 0)
        return error.AffinityUnavailable;
    return mask;
}

pub fn bind(mask: Mask) !void {
    if (builtin.os.tag != .linux) return error.UnsupportedAffinity;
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
fn coreKey(cpu: usize) !u16 {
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

pub const Plan = struct {
    group: Mask,
    // No CU ever has more than 35 luma directions.
    pins: [35]u16 = undefined,
    pinned: bool,
    automatic: usize,

    pub fn init(options: CpuAffinity) !Plan {
        return build(options, try current(), coreKey);
    }

    fn build(options: CpuAffinity, allowed: Mask, comptime key: anytype) !Plan {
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
            const id = try key(cpu);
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

fn mockCore(cpu: usize) !u16 {
    return @intCast(cpu % 6);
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
