//! Windows hard affinity. A GROUP_AFFINITY snapshot cannot describe a
//! thread spanning multiple groups, so never narrow one irreversibly.
const std = @import("std");
const windows = std.os.windows;

const Group = extern struct {
    mask: usize,
    number: u16,
    reserved: [3]u16 = @splat(0),
};

extern "kernel32" fn GetActiveProcessorGroupCount() callconv(.winapi) u16;
extern "kernel32" fn GetThreadGroupAffinity(thread: windows.HANDLE, group: *Group) callconv(.winapi) i32;
extern "kernel32" fn SetThreadGroupAffinity(thread: windows.HANDLE, group: *const Group, previous: ?*Group) callconv(.winapi) i32;
extern "kernel32" fn GetLogicalProcessorInformationEx(relation: u32, buffer: [*]u8, size: *u32) callconv(.winapi) i32;

pub fn current() !usize {
    if (GetActiveProcessorGroupCount() != 1) return error.UnsupportedAffinity;
    var group: Group = undefined;
    if (GetThreadGroupAffinity(windows.GetCurrentThread(), &group) == 0 or
        group.number != 0 or group.mask == 0) return error.AffinityUnavailable;
    return group.mask;
}

pub fn bind(mask: usize) !void {
    const group = Group{ .mask = mask, .number = 0 };
    if (SetThreadGroupAffinity(windows.GetCurrentThread(), &group, null) == 0 or
        try current() != mask) return error.AffinityUnavailable;
}

// SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX for RelationProcessorCore.
// The OS returns one GROUP_AFFINITY per core for this relationship.
const Core = extern struct {
    relationship: u32 = 0,
    size: u32 = @sizeOf(Core),
    attributes: [22]u8 = @splat(0),
    group_count: u16 = 1,
    group: Group,
};

const width = @bitSizeOf(usize);
pub const Topology = struct {
    keys: [width]u16 = @splat(width),

    pub fn init() !Topology {
        var buffer: [width * @sizeOf(Core)]u8 = undefined;
        var len: u32 = buffer.len;
        if (GetLogicalProcessorInformationEx(0, &buffer, &len) == 0 or len > buffer.len)
            return error.TopologyUnavailable;
        return parse(buffer[0..len]);
    }

    fn parse(bytes: []const u8) !Topology {
        var topology = Topology{};
        var rest = bytes;
        while (rest.len != 0) {
            if (rest.len < @sizeOf(Core)) return error.TopologyUnavailable;
            const core = std.mem.bytesToValue(Core, rest[0..@sizeOf(Core)]);
            if (core.size < @sizeOf(Core) or core.size > rest.len or core.relationship != 0 or
                core.group_count != 1 or core.group.number != 0 or core.group.mask == 0)
                return error.TopologyUnavailable;
            var siblings = core.group.mask;
            while (siblings != 0) : (siblings &= siblings - 1) {
                const cpu = @ctz(siblings);
                if (topology.keys[cpu] != width) return error.TopologyUnavailable;
                topology.keys[cpu] = @ctz(core.group.mask);
            }
            rest = rest[core.size..];
        }
        return topology;
    }

    pub fn key(self: *const Topology, cpu: usize) !u16 {
        if (cpu >= width or self.keys[cpu] == width) return error.TopologyUnavailable;
        return self.keys[cpu];
    }
};

test "Windows core records preserve sibling identities and reject incomplete maps" {
    const t = std.testing;
    var cores = [_]Core{
        .{ .group = .{ .mask = 0b1001, .number = 0 } },
        .{ .group = .{ .mask = 0b0110, .number = 0 } },
    };
    const bytes = std.mem.asBytes(&cores);
    const topo = try Topology.parse(bytes);
    try t.expectEqual(0, try topo.key(3));
    try t.expectEqual(1, try topo.key(2));
    try t.expectError(error.TopologyUnavailable, topo.key(4));
    try t.expectError(error.TopologyUnavailable, Topology.parse(bytes[0 .. bytes.len - 1]));
    cores[1].group.mask = 1;
    try t.expectError(error.TopologyUnavailable, Topology.parse(bytes));
    cores[0].size = 0;
    try t.expectError(error.TopologyUnavailable, Topology.parse(bytes));
}
