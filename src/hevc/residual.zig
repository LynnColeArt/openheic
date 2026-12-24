//! H.265 residual_coding. Decode in reverse scan order, emit in raster order.
const cabac = @import("cabac.zig");
const Decoder = cabac.Decoder;
const Contexts = cabac.IntraContexts;
pub const Order = enum { diagonal, horizontal, vertical };
pub const Point = struct { x: usize, y: usize };

fn scan(comptime n: usize, comptime order: Order) [n * n]Point {
    var table: [n * n]Point = undefined;
    var i: usize = 0;
    for (0..2 * n - 1) |sum| {
        for (sum -| (n - 1)..@min(sum + 1, n)) |x| {
            table[i] = switch (order) {
                .diagonal => .{ .x = x, .y = sum - x },
                .horizontal => .{ .x = i % n, .y = i / n },
                .vertical => .{ .x = i / n, .y = i % n },
            };
            i += 1;
        }
    }
    return table;
}

pub fn orderTable(log: u32, order: Order) []const Point {
    inline for (0..4) |l| if (log == l) {
        const n = 1 << l;
        return switch (order) {
            inline else => |o| &comptime scan(n, o),
        };
    };
    unreachable;
}

// Rank a coordinate without walking the scan. Diagonals grow to length
// n then shrink symmetrically, so either end uses a triangular number.
fn rank(n: usize, order: Order, x: usize, y: usize) usize {
    switch (order) {
        .horizontal => return y * n + x,
        .vertical => return x * n + y,
        .diagonal => {
            const sum = x + y;
            if (sum < n) return sum * (sum + 1) / 2 + x;
            const tail = 2 * n - 2 - sum;
            return n * n - 1 - (tail * (tail + 1) / 2 + (n - 1 - x));
        },
    }
}

test "inverse scan covers each group and coefficient exactly once" {
    inline for (.{ Order.diagonal, Order.vertical, Order.horizontal }) |order| {
        for (0..4) |log| {
            const points = orderTable(@intCast(log), order);
            for (points, 0..) |p, i| try @import("std").testing.expectEqual(i, rank(@as(usize, 1) << @intCast(log), order, p.x, p.y));
        }
    }
}

fn prefixIndex(log: u32, chroma: bool, i: u32) usize {
    const base = if (chroma) 15 else 3 * (log - 2) + ((log - 1) >> 2);
    const shift: u5 = @intCast(if (chroma) log - 2 else (log + 1) >> 2);
    return base + (i >> shift);
}

fn prefix(d: *Decoder, ctx: *[18]cabac.Context, log: u32, chroma: bool) !u32 {
    var i: u32 = 0;
    while (i < 2 * log - 1 and try d.decision(&ctx[prefixIndex(log, chroma, i)])) i += 1;
    return i;
}

fn coordinate(d: *Decoder, p: u32) !u32 {
    if (p < 4) return p;
    const bits: u5 = @intCast((p >> 1) - 1);
    return ((2 + (p & 1)) << bits) + try d.bypassBits(bits);
}

pub fn significance(log: u32, chroma: bool, order: Order, neighbors: usize, group: usize, p: Point) usize {
    const base: usize = if (chroma) 27 else 0;
    if (log == 2) {
        const local = [_]u8{ 0, 1, 4, 5, 2, 3, 4, 5, 6, 6, 8, 8, 7, 7, 8, 8 };
        return base + local[4 * p.y + p.x];
    }
    if (group == 0 and p.x + p.y == 0) return base;
    const offset: usize = if (chroma) (if (log == 3) @as(usize, 9) else 12) else if (log > 3) 21 else if (order == .diagonal) 9 else 15;
    const inc: usize = switch (neighbors) {
        0 => if (p.x + p.y == 0) 2 else if (p.x + p.y < 3) 1 else 0,
        1 => 2 -| p.y,
        2 => 2 -| p.x,
        else => 2,
    };
    return base + offset + inc + @as(usize, if (!chroma and group != 0) 3 else 0);
}

fn remainder(d: *Decoder, rice: u5) !u32 {
    var q: u5 = 0;
    while (try d.bypass()) {
        if (q >= 18) return error.InvalidCoefficient;
        q += 1;
    }
    if (q < 3) return (@as(u32, q) << rice) + try d.bypassBits(rice);
    const k = q - 3 + rice;
    return (@as(u32, 2) << rice) + (@as(u32, 1) << k) + try d.bypassBits(k);
}

fn levels(d: *Decoder, c: *Contexts, positions: []const usize, offsets: *const [16]u8, origin: usize, set: usize, hide: bool, out: []i16) !bool {
    var magnitude = [_]u32{1} ** 16;
    var first: ?usize = null;
    var state: usize = 1;
    for (0..@min(8, positions.len)) |i| {
        if (try d.decision(&c.greater_one[set * 4 + state])) {
            if (first == null) first = i;
            magnitude[i] = 2;
            state = 0;
        } else if (state != 0 and state < 3) state += 1;
    }
    if (first) |i| magnitude[i] += @intFromBool(try d.decision(&c.greater_two[set]));
    const hidden = hide and positions[0] - positions[positions.len - 1] >= 4;
    const count = positions.len - @as(usize, @intFromBool(hidden));
    const signs = try d.bypassBits(@intCast(count));
    var rice: u5 = 0;
    var sum: u32 = 0;
    for (positions, 0..) |pos, i| {
        var abs = magnitude[i];
        if (i >= 8 or abs == (if (first == i) @as(u32, 3) else 2)) {
            abs += try remainder(d, rice);
            if (rice < 4 and abs > (@as(u32, 3) << rice)) rice += 1;
        }
        if (abs > 32768) return error.InvalidCoefficient;
        sum += abs;
        const negative = if (i == count) sum & 1 != 0 else (signs >> @intCast(count - 1 - i)) & 1 != 0;
        if (abs == 32768 and !negative) return error.InvalidCoefficient;
        const value: i32 = @intCast(abs);
        out[origin + offsets[pos]] = @intCast(if (negative) -value else value);
    }
    return state == 0;
}

pub fn scanOrder(mode: u8) Order {
    return switch (mode) {
        6...14 => .vertical,
        22...30 => .horizontal,
        else => .diagonal,
    };
}

pub fn decode(d: *Decoder, c: *Contexts, log: u32, chroma: bool, mode: u8, hide: bool, out: []i16) !void {
    @memset(out, 0);
    const order = scanOrder(mode);
    const px = try prefix(d, &c.last_x, log, chroma);
    const py = try prefix(d, &c.last_y, log, chroma);
    const a = try coordinate(d, px);
    const b = try coordinate(d, py);
    const x = if (order == .vertical) b else a;
    const y = if (order == .vertical) a else b;
    const groups = orderTable(log - 2, order);
    const table = &Scan.tables[log - 2][@intFromBool(chroma)][@intFromEnum(order)];
    const stride = @as(usize, 1) << @intCast(log);
    const last = rank(stride / 4, order, x / 4, y / 4);
    const end = rank(4, order, x % 4, y % 4);
    // A sentinel row and column represent unavailable neighbors.
    var marked = [_][9]bool{@splat(false)} ** 9;
    var previous_large = false;
    var i = last + 1;
    while (i != 0) {
        i -= 1;
        const g = groups[i];
        const adjacent = @as(usize, @intFromBool(marked[g.y][g.x + 1])) + 2 * @as(usize, @intFromBool(marked[g.y + 1][g.x]));
        const group_ctx = @as(usize, if (chroma) 2 else 0) + @as(usize, @intFromBool(adjacent != 0));
        if (i != last and i != 0 and !try d.decision(&c.significant_group[group_ctx])) continue;
        marked[g.y][g.x] = true;
        const ids = &table.contexts[@intFromBool(i != 0)][adjacent];
        var positions: [16]usize = undefined;
        var count: usize = 0;
        var j = if (i == last) end + 1 else 16;
        while (j != 0) {
            j -= 1;
            const inferred = (i == last and j == end) or (i != 0 and j == 0 and count == 0);
            if (inferred or try d.decision(&c.significant[ids[j]])) {
                positions[count] = j;
                count += 1;
            }
        }
        if (count == 0) continue;
        const base: usize = if (chroma) 4 else if (i != 0) 2 else 0;
        const set = base + @as(usize, @intFromBool(previous_large));
        previous_large = try levels(d, c, positions[0..count], &table.offsets, 4 * (g.y * stride + g.x), set, hide, out);
    }
}

fn writeRemainder(a: anytype, v: u32, rice: u5) !void {
    const q = v >> rice;
    // Emit the unary prefix, terminating zero and suffix in one group.
    // The longest i16 remainder fits exactly in 32 bins.
    const tail = if (q < 3) v else v - (@as(u32, 2) << rice);
    const k: u5 = if (q < 3) rice else @intCast(31 - @clz(tail));
    const ones: u5 = if (q < 3) @intCast(q) else 3 + k - rice;
    const count = @as(u6, ones) + 1 + k;
    const mask = (@as(u32, 1) << k) - 1;
    const bits = (~@as(u32, 1) << k) | (tail & mask);
    try a.bypassBits(bits, count);
}

fn writeLevels(a: anytype, c: *Contexts, values: []const i16, set: usize) !bool {
    const n = values.len;
    var state: usize = 1;
    var first: ?usize = null;
    for (values[0..@min(n, 8)], 0..) |v, i| {
        const large = @abs(v) > 1;
        try a.decision(&c.greater_one[4 * set + state], large);
        if (large) {
            if (first == null) first = i;
            state = 0;
        } else if (state != 0 and state < 3) state += 1;
    }
    if (first) |i| try a.decision(&c.greater_two[set], @abs(values[i]) > 2);
    var signs: u32 = 0;
    for (values[0..n]) |v| signs = (signs << 1) | @intFromBool(v < 0);
    try a.bypassBits(signs, @intCast(n));
    if (first == null and n <= 8) return false;
    var rice: u5 = 0;
    for (values[0..n], 0..) |v, i| {
        const magnitude = @abs(v);
        const base: u32 = if (i >= 8) 1 else if (first == i) 3 else 2;
        if (magnitude < base) continue;
        try writeRemainder(a, magnitude - base, rice);
        if (rice < 4 and magnitude > (@as(u32, 3) << rice)) rice += 1;
    }
    return state == 0;
}

fn writePrefix(a: anytype, ctx: *[18]cabac.Context, log: u32, chroma: bool, pos: u32) !u5 {
    const bits: u5 = if (pos < 4) 0 else @intCast(30 - @clz(pos));
    const p = 2 * @as(u32, bits) + (pos >> bits);
    for (0..2 * log - 1) |i| {
        try a.decision(&ctx[prefixIndex(log, chroma, @intCast(i))], i < p);
        if (i == p) break;
    }
    return bits;
}

// Group-local addresses and context ids depend on the scan and the
// neighboring group flags, never on the coefficient magnitudes.
const Scan = struct {
    offsets: [16]u8,
    contexts: [2][4][16]u8,

    const tables = blk: {
        @setEvalBranchQuota(50000);
        var result: [4][2][3]Scan = undefined;
        for (&result, 2..) |*size, log| {
            for (size, 0..) |*plane, chroma| {
                for (plane, 0..) |*table, direction| {
                    const order: Order = @enumFromInt(direction);
                    for (scan(4, order), 0..) |p, j| {
                        table.offsets[j] = @intCast((p.y << log) + p.x);
                        for (&table.contexts, 0..) |*set, group| {
                            for (set, 0..) |*ids, neighbors| {
                                ids[j] = @intCast(significance(log, chroma != 0, order, neighbors, group, p));
                            }
                        }
                    }
                }
            }
        }
        break :blk result;
    };
};

/// Encode a nonempty coefficient block. Only the last group and the
/// origin group have implicit group flags, even when the latter is empty.
pub fn encode(a: anytype, c: *Contexts, log: u32, chroma: bool, mode: u8, coeff: []const i16) !void {
    const order = scanOrder(mode);
    const groups = orderTable(log - 2, order);
    const local = orderTable(2, order);
    const table = &Scan.tables[log - 2][@intFromBool(chroma)][@intFromEnum(order)];
    const stride = @as(usize, 1) << @intCast(log);
    var marked = [_][9]bool{@splat(false)} ** 9;
    var previous_large = false;
    var found = false;
    var i = groups.len;
    while (i != 0) {
        i -= 1;
        const g = groups[i];
        const origin = 4 * (g.y * stride + g.x);
        var end: usize = 16;
        while (end != 0) : (end -= 1) {
            if (coeff[origin + table.offsets[end - 1]] != 0) break;
        }
        const adjacent = @as(usize, @intFromBool(marked[g.y][g.x + 1])) + 2 * @as(usize, @intFromBool(marked[g.y + 1][g.x]));
        const last = !found;
        if (last) {
            if (end == 0) continue;
            found = true;
            const p = local[end - 1];
            const x: u32 = @intCast(4 * g.x + p.x);
            const y: u32 = @intCast(4 * g.y + p.y);
            const u = if (order == .vertical) y else x;
            const v = if (order == .vertical) x else y;
            const bx = try writePrefix(a, &c.last_x, log, chroma, u);
            const by = try writePrefix(a, &c.last_y, log, chroma, v);
            try a.bypassBits(u, bx);
            try a.bypassBits(v, by);
        } else if (i != 0) {
            const index = @as(usize, if (chroma) 2 else 0) + @as(usize, @intFromBool(adjacent != 0));
            try a.decision(&c.significant_group[index], end != 0);
            if (end == 0) continue;
        }
        marked[g.y][g.x] = true;
        const ids = &table.contexts[@intFromBool(i != 0)][adjacent];
        var values: [16]i16 = undefined;
        var count: usize = 0;
        var j: usize = 16;
        // The last coefficient is known significant. In other non-origin
        // groups the DC flag is implicit only when it is the sole nonzero.
        if (last) {
            j = end - 1;
            values[0] = coeff[origin + table.offsets[j]];
            count = 1;
        }
        const infer_dc = i != 0 and end == 1;
        while (j != 0) {
            j -= 1;
            const v = coeff[origin + table.offsets[j]];
            if (j != 0 or !infer_dc) try a.decision(&c.significant[ids[j]], v != 0);
            // Compact significant levels without branching on the bin.
            values[count] = v;
            count += @intFromBool(v != 0);
        }
        if (count == 0) continue;
        const base: usize = if (chroma) 4 else if (i != 0) 2 else 0;
        previous_large = try writeLevels(a, c, values[0..count], base + @as(usize, @intFromBool(previous_large)));
    }
}

test "grouped bypass codes match unary and Rice bins for all i16 remainders" {
    const Bins = struct {
        bits: u64 = 0,
        count: u32 = 0,

        fn bypass(self: *@This(), bit: bool) !void {
            try self.bypassBits(@intFromBool(bit), 1);
        }

        fn bypassBits(self: *@This(), value: u32, n: u6) !void {
            self.bits = (self.bits << n) | (value & ((@as(u64, 1) << n) - 1));
            self.count += n;
        }
    };
    for (0..5) |r| {
        const rice: u5 = @intCast(r);
        for (0..32768) |m| {
            const v: u32 = @intCast(m);
            var expected = Bins{};
            var suffix = v;
            var k = rice;
            // Each unary one consumes the current bucket. After the
            // first three buckets the suffix grows by one bit per bucket.
            var unary: usize = 0;
            while (suffix >= @as(u32, 1) << k) {
                try expected.bypass(true);
                suffix -= @as(u32, 1) << k;
                unary += 1;
                if (unary > 3) k += 1;
            }
            try expected.bypass(false);
            try expected.bypassBits(suffix, k);
            var actual = Bins{};
            try writeRemainder(&actual, v, rice);
            try @import("std").testing.expectEqual(expected, actual);
        }
    }
}

test "residual trials and arithmetic coding agree across scans and group boundaries" {
    const std = @import("std");
    const write = @import("write.zig");
    const t = std.testing;
    var rand = std.Random.DefaultPrng.init(238);
    for ([_]u32{ 2, 3, 4, 5 }) |log| for ([_]u8{ 0, 10, 26 }) |mode| for ([_]bool{ false, true }) |chroma| {
        const n = @as(usize, 1) << @intCast(log);
        var data: [1024]i16 = undefined;
        const coeff = data[0 .. n * n];
        for (0..4) |pattern| {
            @memset(coeff, 0);
            switch (pattern) {
                0 => coeff[0] = -32768,
                1 => {
                    // Empty origin, one DC-only group and a final AC.
                    if (n > 4) coeff[4] = -1;
                    coeff[coeff.len - 1] = 32767;
                },
                2 => for (coeff) |*v| {
                    v.* = rand.random().intRangeAtMost(i16, -1, 1);
                },
                else => for (coeff) |*v| {
                    v.* = rand.random().int(i16);
                },
            }
            var stream = write.Stream{ .allocator = t.allocator };
            defer stream.bytes.deinit(t.allocator);
            var coder = write.Arithmetic{ .stream = &stream };
            var trial = write.Rate{ .range = coder.range };
            var model = Contexts.init(26);
            var predicted = model;
            var decoded = model;
            try encode(&coder, &model, log, chroma, mode, coeff);
            try encode(&trial, &predicted, log, chroma, mode, coeff);
            try t.expectEqualDeep(model, predicted);
            try t.expectEqual(coder.range, trial.range);
            try coder.terminate(true);
            var d = try Decoder.init(stream.bytes.items);
            var actual: [1024]i16 = undefined;
            try decode(&d, &decoded, log, chroma, mode, false, actual[0..coeff.len]);
            try t.expect(try d.terminate());
            try t.expectEqualDeep(model, decoded);
            try t.expectEqualSlices(i16, coeff, actual[0..coeff.len]);
        }
    };
}
