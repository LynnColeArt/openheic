// Read RBSP syntax directly from escaped NAL payloads.
const Bits = @This();
bytes: []const u8,
zeros: u8 = 0,
current: u8 = 0,
left: u4 = 0,

fn refill(b: *Bits) !void {
    if (b.bytes.len == 0) return error.Truncated;
    if (b.zeros == 2) {
        if (b.bytes[0] < 3) return error.InvalidEscape;
        if (b.bytes[0] == 3) {
            if (b.bytes.len < 2 or b.bytes[1] > 3) return error.InvalidEscape;
            b.bytes = b.bytes[1..];
            b.zeros = 0;
        }
    }
    b.current = b.bytes[0];
    b.bytes = b.bytes[1..];
    b.zeros = if (b.current == 0) b.zeros + 1 else 0;
    b.left = 8;
}

pub fn flag(b: *Bits) !bool {
    if (b.left == 0) try b.refill();
    b.left -= 1;
    return (b.current >> @intCast(b.left)) & 1 != 0;
}

pub fn read(b: *Bits, n: u6) !u32 {
    if (n > 32) return error.InvalidSyntax;
    var value: u32 = 0;
    for (0..n) |_| value = (value << 1) | @intFromBool(try b.flag());
    return value;
}

pub fn skip(b: *Bits, n: usize) !void {
    for (0..n) |_| _ = try b.flag();
}

pub fn ue(b: *Bits, max: u32) !u32 {
    var prefix: u6 = 0;
    while (!try b.flag()) {
        prefix += 1;
        if (prefix == 32) return error.InvalidSyntax;
    }
    const value = (@as(u32, 1) << @intCast(prefix)) - 1 + try b.read(prefix);
    if (value > max) return error.InvalidSyntax;
    return value;
}

pub fn se(b: *Bits, min: i32, max: i32) !i32 {
    const code = try b.ue(0xfffffffe);
    const mag: i32 = @intCast((code + 1) / 2);
    const value = if (code & 1 == 0) -mag else mag;
    if (value < min or value > max) return error.InvalidSyntax;
    return value;
}

pub fn finish(b: *Bits) !void {
    if (!try b.flag() or b.bytes.len != 0 or try b.read(b.left) != 0) return error.InvalidTrailingBits;
}
