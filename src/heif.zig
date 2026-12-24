const std = @import("std");
const bmff = @import("bmff.zig");
const Reader = bmff.Reader;
const Box = bmff.Box;
const is = bmff.is;
const Allocator = std.mem.Allocator;

pub const Dimensions = struct { width: u32, height: u32 };
pub const Grid = struct {
    rows: u16,
    columns: u16,
    output: Dimensions,
    /// Item IDs in row-major order.
    tiles: []const u32,
};
pub const Property = struct { kind: [4]u8, payload: []const u8, essential: bool };
pub const Reference = struct { kind: [4]u8, targets: []const u32 };

pub const Item = struct {
    id: u32,
    kind: [4]u8,
    name: []const u8,
    hidden: bool,
    content_type: ?[]const u8 = null,
    content_encoding: ?[]const u8 = null,
    extents: []const []const u8 = &.{},
    properties: std.ArrayList(Property) = .empty,
    references: std.ArrayList(Reference) = .empty,
    dimensions: ?Dimensions = null,
    grid: ?Grid = null,

    pub fn property(self: *const Item, kind: *const [4]u8) ?Property {
        for (self.properties.items) |p| if (is(p.kind, kind)) return p;
        return null;
    }
};

const Index = std.AutoArrayHashMapUnmanaged(u32, Item);

pub const Container = struct {
    arena: std.heap.ArenaAllocator,
    file_type: bmff.FileType,
    primary_id: u32,
    index: Index,

    pub fn deinit(self: *Container) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn items(self: *const Container) []const Item {
        return self.index.values();
    }

    pub fn item(self: *const Container, id: u32) ?*const Item {
        return self.index.getPtr(id);
    }

    pub fn primary(self: *const Container) *const Item {
        return self.item(self.primary_id).?;
    }
};

/// The input must remain alive and unchanged until Container.deinit().
pub fn parse(allocator: Allocator, bytes: []const u8) !Container {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const top = try bmff.collect(struct {
        ftyp: ?Reader = null,
        meta: ?Reader = null,
    }, bytes);
    const ft = try bmff.parseFileType((top.ftyp orelse return error.MissingFileType).rest);
    var meta = top.meta orelse return error.MissingMeta;
    _ = try meta.full(0);
    const boxes = try bmff.collect(struct {
        hdlr: ?Reader = null,
        pitm: ?Reader = null,
        iinf: ?Reader = null,
        iloc: ?Reader = null,
        idat: ?Reader = null,
        iref: ?Reader = null,
        iprp: ?Reader = null,
    }, meta.rest);
    var handler = boxes.hdlr orelse return error.MissingHandler;
    _ = try handler.full(0);
    _ = try handler.take(4);
    if (!std.mem.eql(u8, try handler.take(4), "pict")) return error.UnsupportedHandler;
    _ = try handler.take(12);
    var pitm = boxes.pitm orelse return error.MissingPrimary;
    const header = try pitm.full(1);
    const primary_id = try pitm.id(header.version == 1);
    try pitm.finish();

    var index: Index = .empty;
    try readInfo(a, &index, boxes.iinf orelse return error.MissingItemInfo);
    if (!index.contains(primary_id)) return error.UnknownItem;
    const idat = boxes.idat;
    try readLocations(a, &index, boxes.iloc orelse return error.MissingLocations, bytes, idat);
    if (boxes.iref) |refs| try readReferences(a, &index, refs);
    if (boxes.iprp) |props| try readProperties(a, &index, props.rest);
    for (index.values()) |*it| {
        if (it.extents.len == 0) return error.MissingLocation;
        if (is(it.kind, "grid")) it.grid = try readGrid(it);
    }
    return .{ .arena = arena, .file_type = ft, .primary_id = primary_id, .index = index };
}

fn readInfo(a: Allocator, index: *Index, input: Reader) !void {
    var r = input;
    const h = try r.full(1);
    const count = try r.id(h.version == 1);
    for (0..count) |_| {
        const box = try Box.next(&r.rest) orelse return error.Truncated;
        if (!is(box.kind, "infe")) return error.InvalidItemInfo;
        var entry = Reader{ .rest = box.payload };
        const info = try entry.full(3);
        if (info.version < 2) return error.UnsupportedVersion;
        const id = try entry.id(info.version == 3);
        if (try entry.int(u16) != 0) return error.ProtectedItem;
        const kind = (try entry.take(4))[0..4].*;
        const end = std.mem.indexOfScalar(u8, entry.rest, 0) orelse return error.InvalidItemInfo;
        const slot = try index.getOrPut(a, id);
        if (slot.found_existing) return error.DuplicateItem;
        slot.value_ptr.* = .{ .id = id, .kind = kind, .hidden = info.flags & 1 != 0, .name = entry.rest[0..end] };
        if (is(kind, "mime")) {
            const fields = entry.rest[end + 1 ..];
            const mime = std.mem.sliceTo(fields, 0);
            if (mime.len == fields.len) return error.InvalidItemInfo;
            slot.value_ptr.content_type = mime;
            const encoding = std.mem.sliceTo(fields[mime.len + 1 ..], 0);
            if (encoding.len != 0) slot.value_ptr.content_encoding = encoding;
        }
    }
    try r.finish();
}

fn readLocations(a: Allocator, index: *Index, input: Reader, file: []const u8, idat: ?Reader) !void {
    var r = input;
    const version = (try r.full(2)).version;
    const sizes = try r.int(u8);
    const extra = try r.int(u8);
    const offset_size = sizes >> 4;
    const length_size = sizes & 15;
    const base_size = extra >> 4;
    const index_size = if (version == 0) 0 else extra & 15;
    const count = try r.id(version == 2);
    for (0..count) |_| {
        const it = index.getPtr(try r.id(version == 2)) orelse return error.UnknownItem;
        if (it.extents.len != 0) return error.DuplicateLocation;
        const method = if (version == 0) 0 else try r.int(u16) & 15;
        const source = switch (method) {
            0 => file,
            1 => (idat orelse return error.MissingItemData).rest,
            else => return error.UnsupportedConstruction,
        };
        if (try r.int(u16) != 0) return error.ExternalData;
        const base = try r.field(base_size);
        const n = try r.int(u16);
        if (n == 0) return error.MissingLocation;
        // A zero-width record must not amplify a tiny input into thousands of slices.
        const stride = offset_size + length_size + index_size;
        if (stride == 0 and n > 1) return error.InvalidExtent;
        if (@as(usize, n) * stride > r.rest.len) return error.Truncated;
        const extents = try a.alloc([]const u8, n);
        for (extents) |*extent| {
            _ = try r.field(index_size);
            const offset = try r.field(offset_size);
            const length = try r.field(length_size);
            if (base > source.len or offset > source.len - base) return error.InvalidExtent;
            const start: usize = @intCast(base + offset);
            const tail = source[start..];
            if (length > tail.len) return error.InvalidExtent;
            extent.* = if (length == 0) tail else tail[0..@intCast(length)];
        }
        it.extents = extents;
    }
    try r.finish();
}

fn readReferences(a: Allocator, index: *Index, input: Reader) !void {
    var r = input;
    const wide = (try r.full(1)).version == 1;
    while (try Box.next(&r.rest)) |box| {
        var ref = Reader{ .rest = box.payload };
        const from = index.getPtr(try ref.id(wide)) orelse return error.UnknownItem;
        const count = try ref.int(u16);
        if (ref.rest.len != @as(usize, count) * @as(usize, if (wide) 4 else 2)) return error.InvalidReference;
        const targets = try a.alloc(u32, count);
        for (targets) |*target| {
            target.* = try ref.id(wide);
            if (target.* == from.id or !index.contains(target.*)) return error.InvalidReference;
        }
        try from.references.append(a, .{ .kind = box.kind, .targets = targets });
    }
}

fn readProperties(a: Allocator, index: *Index, bytes: []const u8) !void {
    const boxes = try bmff.collect(struct { ipco: ?Reader = null }, bytes);
    var table = boxes.ipco orelse return error.MissingProperties;
    var props: std.ArrayList(Box) = .empty;
    while (try Box.next(&table.rest)) |p| try props.append(a, p);

    var rest = bytes;
    while (try Box.next(&rest)) |box| {
        if (!is(box.kind, "ipma")) continue;
        var r = Reader{ .rest = box.payload };
        const header = try r.full(1);
        const wide = header.flags & 1 != 0;
        const flag: u16 = if (wide) 0x8000 else 0x80;
        const count = try r.int(u32);
        for (0..count) |_| {
            const it = index.getPtr(try r.id(header.version == 1)) orelse return error.UnknownItem;
            const n = try r.int(u8);
            for (0..n) |_| {
                const raw: u16 = if (wide) try r.int(u16) else try r.int(u8);
                const number = raw & (flag - 1);
                if (number == 0) continue;
                if (number > props.items.len) return error.InvalidPropertyIndex;
                const p = props.items[number - 1];
                try it.properties.append(a, .{ .kind = p.kind, .payload = p.payload, .essential = raw & flag != 0 });
                if (is(p.kind, "ispe")) {
                    if (it.dimensions != null) return error.DuplicateDimensions;
                    var dims = Reader{ .rest = p.payload };
                    _ = try dims.full(0);
                    it.dimensions = try dimensions(&dims, true);
                    try dims.finish();
                }
            }
        }
        try r.finish();
    }
}

fn dimensions(r: *Reader, wide: bool) !Dimensions {
    const width = try r.id(wide);
    const height = try r.id(wide);
    if (width == 0 or height == 0) return error.InvalidDimensions;
    return .{ .width = width, .height = height };
}

fn readGrid(it: *const Item) !Grid {
    // Only the descriptor needs to be contiguous, even for fragmented items.
    var buf: [12]u8 = undefined;
    var used: usize = 0;
    for (it.extents) |part| {
        if (part.len > buf.len - used) return error.InvalidGrid;
        @memcpy(buf[used..][0..part.len], part);
        used += part.len;
    }
    var r = Reader{ .rest = buf[0..used] };
    if (try r.int(u8) != 0) return error.UnsupportedVersion;
    const flags = try r.int(u8);
    const rows = @as(u16, try r.int(u8)) + 1;
    const columns = @as(u16, try r.int(u8)) + 1;
    const output = try dimensions(&r, flags & 1 != 0);
    try r.finish();
    if (it.dimensions) |dims| {
        if (!std.meta.eql(dims, output)) return error.InvalidGrid;
    }
    var tiles: ?[]const u32 = null;
    for (it.references.items) |ref| {
        if (!is(ref.kind, "dimg")) continue;
        if (tiles != null or ref.targets.len != @as(usize, rows) * columns) return error.InvalidGrid;
        tiles = ref.targets;
    }
    return .{ .rows = rows, .columns = columns, .output = output, .tiles = tiles orelse return error.InvalidGrid };
}
