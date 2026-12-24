//! Darwin exposes CPU counts and advisory cache affinity, not CPU IDs.
const std = @import("std");

extern "c" fn pthread_mach_thread_np(thread: std.c.pthread_t) u32;
extern "c" fn thread_policy_get(thread: u32, flavor: i32, policy: *i32, count: *u32, default: *i32) i32;
extern "c" fn thread_policy_set(thread: u32, flavor: i32, policy: *const i32, count: u32) i32;

const thread_affinity_policy = 4;
const invalid_policy = 28;
const not_supported = 46;

pub fn currentTag() !?i32 {
    var tag: i32 = 0;
    var count: u32 = 1;
    var default: i32 = 0;
    const thread = pthread_mach_thread_np(std.c.pthread_self());
    switch (thread_policy_get(thread, thread_affinity_policy, &tag, &count, &default)) {
        0 => return tag,
        invalid_policy, not_supported => return null,
        else => return error.AffinityUnavailable,
    }
}

pub fn setTag(tag: i32) !void {
    const thread = pthread_mach_thread_np(std.c.pthread_self());
    switch (thread_policy_set(thread, thread_affinity_policy, &tag, 1)) {
        0 => {},
        // Some kernels expose the policy but disable setting it.
        invalid_policy, not_supported => return error.UnsupportedAffinity,
        else => return error.AffinityUnavailable,
    }
}

fn cpuCount(name: [*:0]const u8) !usize {
    var value: i32 = undefined;
    var len: usize = @sizeOf(i32);
    if (std.c.sysctlbyname(name, &value, &len, null, 0) != 0 or len != @sizeOf(i32) or value <= 0)
        return error.TopologyUnavailable;
    return @intCast(value);
}

pub const Topology = struct {
    physical: usize,
    logical: usize,

    pub fn init() !Topology {
        const physical = try cpuCount("hw.physicalcpu");
        const logical = try cpuCount("hw.logicalcpu");
        if (physical > logical) return error.TopologyUnavailable;
        return .{ .physical = physical, .logical = logical };
    }

    // Slots are a distribution of the reported concurrency, not a map
    // of actual SMT siblings. Darwin chooses where each thread runs.
    pub fn key(self: Topology, slot: usize) !u16 {
        return @intCast(slot % self.physical);
    }
};
