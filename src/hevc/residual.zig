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

fn prefix(d: *Decoder, ctx: *[18]cabac.Context, log: u32, chroma: bool) !u32 {
    const base = if (chroma) 15 else 3 * (log - 2) + ((log - 1) >> 2);
    const shift: u5 = @intCast(if (chroma) log - 2 else (log + 1) >> 2);
    var i: u32 = 0;
    while (i < 2 * log - 1 and try d.decision(&ctx[base + (i >> shift)])) i += 1;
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

fn levels(d: *Decoder, c: *Contexts, positions: []const usize, local: []const Point, origin: usize, stride: usize, set: usize, hide: bool, out: []i16) !bool {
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
        const p = local[pos];
        const value: i32 = @intCast(abs);
        out[origin + p.y * stride + p.x] = @intCast(if (negative) -value else value);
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
    const local = orderTable(2, order);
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
        var positions: [16]usize = undefined;
        var count: usize = 0;
        var j = if (i == last) end + 1 else 16;
        while (j != 0) {
            j -= 1;
            const inferred = (i == last and j == end) or (i != 0 and j == 0 and count == 0);
            if (inferred or try d.decision(&c.significant[significance(log, chroma, order, adjacent, i, local[j])])) {
                positions[count] = j;
                count += 1;
            }
        }
        if (count == 0) continue;
        const base: usize = if (chroma) 4 else if (i != 0) 2 else 0;
        const set = base + @as(usize, @intFromBool(previous_large));
        previous_large = try levels(d, c, positions[0..count], local, 4 * (g.y * stride + g.x), stride, set, hide, out);
    }
}
