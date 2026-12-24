//! Annex B framing and H.265 binary arithmetic coding.
const std = @import("std");
const Context = @import("cabac.zig").Context;

pub const Stream = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    escape: bool = true,
    zeros: u2 = 0,
    partial: u8 = 0,
    used: u4 = 0,

    pub fn start(s: *Stream, kind: u6) !void {
        std.debug.assert(s.used == 0);
        try s.bytes.appendSlice(s.allocator, &.{ 0, 0, 0, 1, @as(u8, kind) << 1, 1 });
        s.zeros = 0;
    }

    // Escape only finalized bytes, after arithmetic carries have settled.
    pub fn byte(s: *Stream, v: u8) !void {
        if (!s.escape) return s.bytes.append(s.allocator, v);
        if (s.zeros == 2 and v <= 3) {
            try s.bytes.append(s.allocator, 3);
            s.zeros = 0;
        }
        try s.bytes.append(s.allocator, v);
        s.zeros = if (v == 0) s.zeros + 1 else 0;
    }

    pub fn flag(s: *Stream, value: bool) !void {
        s.partial = (s.partial << 1) | @intFromBool(value);
        s.used += 1;
        if (s.used == 8) {
            try s.byte(s.partial);
            s.used = 0;
        }
    }

    pub fn bits(s: *Stream, value: u32, count: u6) !void {
        var i = count;
        while (i > 0) {
            i -= 1;
            try s.flag((value >> @intCast(i)) & 1 != 0);
        }
    }

    pub fn ue(s: *Stream, value: u32) !void {
        const n = 31 - @clz(value + 1);
        try s.bits(0, n);
        try s.bits(value + 1, n + 1);
    }

    pub fn se(s: *Stream, value: i32) !void {
        try s.ue(2 * @abs(value) - @as(u32, @intFromBool(value > 0)));
    }

    pub fn alignOne(s: *Stream) !void {
        try s.flag(true);
        while (s.used != 0) try s.flag(false);
    }
};

pub const Arithmetic = struct {
    stream: *Stream,
    range: u16 = 510,
    low: u32 = 0,
    width: u5 = 9,
    pending: ?u8 = null,
    followers: usize = 0,

    // An outstanding 0xff run becomes zeros if the preceding byte carries.
    fn flush(a: *Arithmetic, carry: bool) !void {
        if (a.pending) |v| try a.stream.byte(v + @as(u8, @intFromBool(carry)));
        while (a.followers != 0) : (a.followers -= 1) try a.stream.byte(if (carry) 0 else 255);
    }

    // Keep nine unresolved bits, enough for the entire CABAC range.
    fn drain(a: *Arithmetic) !void {
        std.debug.assert(a.width == 17);
        const lead = a.low >> 9;
        a.low &= 511;
        a.width = 9;
        if (lead == 255) {
            a.followers += 1;
        } else {
            try a.flush(lead > 255);
            a.pending = @truncate(lead);
        }
    }

    fn normalize(a: *Arithmetic) !void {
        while (a.range < 256) {
            a.range <<= 1;
            a.low <<= 1;
            a.width += 1;
            if (a.width == 17) try a.drain();
        }
    }

    pub fn decision(a: *Arithmetic, c: *Context, value: bool) !void {
        const lps = c.lpsRange(a.range);
        a.range -= lps;
        const rare = c.mps != value;
        if (rare) {
            a.low += a.range;
            a.range = lps;
        }
        c.update(rare);
        try a.normalize();
    }

    pub fn bypass(a: *Arithmetic, value: bool) !void {
        try a.bypassBits(@intFromBool(value), 1);
    }

    // The interval width is constant for bypass bins, so a group of k
    // bins updates low in one step: low * 2^k + range * group.
    pub fn bypassBits(a: *Arithmetic, value: u32, count: u5) !void {
        var left = count;
        while (left != 0) {
            const n = @min(left, 17 - a.width);
            left -= n;
            const group = (value >> left) & ((@as(u32, 1) << n) - 1);
            a.low = (a.low << n) + group * a.range;
            a.width += n;
            if (a.width == 17) try a.drain();
        }
    }

    pub fn terminate(a: *Arithmetic, last: bool) !void {
        a.range -= 2;
        if (!last) return a.normalize();
        // The terminating interval has two consecutive code points. Select
        // the odd one so its low bit doubles as rbsp_stop_one_bit.
        a.low += a.range;
        try a.flush(a.low >> a.width != 0);
        try a.stream.bits(a.low >> 1, a.width - 1);
        try a.stream.alignOne();
    }
};

/// CABAC interval simulation for mode decisions. Low and byte carries
/// affect the bit pattern but not the width of the remaining interval.
pub const Rate = struct {
    range: u16,
    shifts: u32 = 0,

    // Rate trials visit the same probability states many times. Generate
    // transitions from the arithmetic coder's update rule, indexed by
    // the input bin and the packed 7-bit context.
    const transitions = blk: {
        @setEvalBranchQuota(10000);
        var table: [2][128]Context = undefined;
        for (&table, 0..) |*row, bit| {
            for (row, 0..) |*next, i| {
                next.* = @bitCast(@as(u7, @intCast(i)));
                next.update(next.mps != (bit != 0));
            }
        }
        break :blk table;
    };

    pub fn decision(a: *Rate, c: *Context, value: bool) error{}!void {
        const lps = c.lpsRange(a.range);
        const rare = c.mps != value;
        const index: u7 = @bitCast(c.*);
        c.* = transitions[@intFromBool(value)][index];
        a.range = if (rare) lps else a.range - lps;
        const n = @clz(a.range) - 7;
        a.range <<= @intCast(n);
        a.shifts += n;
    }

    pub fn bypass(a: *Rate, _: bool) error{}!void {
        a.shifts += 1;
    }
    pub fn bypassBits(a: *Rate, _: u32, count: u5) error{}!void {
        a.shifts += count;
    }

    const fractions = blk: {
        @setEvalBranchQuota(10000);
        var f: [256]u16 = undefined;
        for (&f, 256..) |*v, r| v.* = @intFromFloat(@round(256.0 * @log2(512.0 / @as(f64, @floatFromInt(r)))));
        break :blk f;
    };

    // Absolute offset cancels for candidates starting at the same range.
    pub fn bits256(a: Rate) u32 {
        return a.shifts * 256 + fractions[a.range - 256];
    }
};

test "rate simulation tracks arithmetic normalization, pending bytes and context transitions" {
    const t = std.testing;
    var stream = Stream{ .allocator = t.allocator, .escape = false };
    defer stream.bytes.deinit(t.allocator);
    var coder = Arithmetic{ .stream = &stream };
    var trial = Rate{ .range = coder.range };
    var model = Context.init(139, 27);
    var copy = model;
    var rand = std.Random.DefaultPrng.init(123);
    for (0..2048) |i| {
        const bit = rand.random().boolean();
        try coder.decision(&model, bit);
        try trial.decision(&copy, bit);
        if (i % 7 == 0) {
            try coder.bypassBits(31, 5);
            try trial.bypassBits(31, 5);
        }
        try t.expectEqual(model, copy);
        try t.expectEqual(coder.range, trial.range);
        const bytes = stream.bytes.items.len + coder.followers + @as(usize, @intFromBool(coder.pending != null));
        try t.expectEqual(bytes * 8 + coder.width - 9, trial.shifts);
    }
}

test "trial transitions match every CABAC probability state and bin" {
    for (0..128) |i| for ([_]bool{ false, true }) |bin| {
        var ctx: Context = @bitCast(@as(u7, @intCast(i)));
        var ref = ctx;
        ref.update(ref.mps != bin);
        var rate = Rate{ .range = 510 };
        try rate.decision(&ctx, bin);
        try std.testing.expectEqual(ref, ctx);
    };
}
