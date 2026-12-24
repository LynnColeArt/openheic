const std = @import("std");
const t = std.testing;
const h = @import("hevc.zig");
const Bits = @import("hevc/bits.zig");

// Single-frame x265 color sources, checked against FFprobe.
const vps = "\x40\x01\x0c\x01\xff\xff\x01\x60\x00\x00\x03\x00\x90\x00\x00\x03\x00\x00\x03\x00\x1e\x95\x98\x09";
const sps = "\x42\x01\x01\x01\x60\x00\x00\x03\x00\x90\x00\x00\x03\x00\x00\x03\x00\x1e\xa0\x24\x83\x9c\x92\x65\x95\x9a\xe4\xca\xf0\x16\x80\x80\x00\x00\x03\x00\x80\x00\x00\x0c\x84";
const pps = "\x44\x01\xc1\x73\xd0\x89";
const idr = "\x28\x01\xaf\x1d\x80\xee\x23\x8f\xff\xd8\x86\x75\xef\x4c\x0b\xa3\x16\xd8\x00\x9f\xe2\x80";
const main10 = "\x42\x01\x01\x02\x20\x00\x00\x03\x00\x90\x00\x00\x03\x00\x00\x03\x00\x1e\xa0\x11\x20\x69\xc9\x23\x65\x95\x9a\x49\x32\xbc\x05\xa0\x20\x00\x00\x03\x00\x20\x00\x00\x03\x03\x21";

const start = "\x00\x00\x01";
const stream = "\x00" ++ start ++ vps ++ start ++ sps ++ start ++ pps ++ start ++ idr;

test "Annex B parameter sets, conformance window and IDR prefix" {
    var it = h.AnnexB{ .rest = stream };
    const v = try (try it.next()).?.vps();
    const s = try (try it.next()).?.sps();
    const p = try (try it.next()).?.pps();
    const slice = try (try it.next()).?.slicePrefix();
    try t.expect(try it.next() == null);
    try t.expectEqual(v.id, s.vps_id);
    try t.expectEqual(s.id, p.sps_id);
    try t.expectEqual(p.id, slice.pps_id);
    try t.expect(slice.first);
    try t.expectEqual(1, v.profile.idc);
    try t.expectEqual(30, s.profile.level_idc);
    try t.expectEqual(72, s.coded_width);
    try t.expectEqual(56, s.coded_height);
    try t.expectEqual(66, s.width);
    try t.expectEqual(50, s.height);
    try t.expectEqual(25, s.vui.?.timing.?.time_scale);
    try t.expectEqual(26, p.initial_qp);
}

test "Main 10 SPS with escaped 0x03" {
    const s = try (try h.Nal.parse(main10)).sps();
    try t.expectEqual(2, s.profile.idc);
    try t.expectEqual(10, s.luma_depth);
    try t.expectEqual(10, s.chroma_depth);
    try t.expectEqual(130, s.width);
    try t.expectEqual(98, s.height);
}

fn array(comptime unit: []const u8) [5 + unit.len]u8 {
    return [_]u8{ 128 | (unit[0] >> 1), 0, 1, 0, unit.len } ++ unit[0..unit.len].*;
}

const config = [_]u8{ 1, 1, 96, 0, 0, 0, 144, 0, 0, 0, 0, 0, 30, 240, 0, 252, 253, 248, 248, 0, 0, 15, 3 } ++ array(vps) ++ array(sps) ++ array(pps);

test "hvcC array boundaries, completeness and type consistency" {
    const c = try h.Config.parse(&config);
    var it = c.units();
    try t.expectEqual(h.Kind.vps, (try it.next()).?.kind);
    try t.expect(it.complete);
    try t.expectEqual(h.Kind.sps, (try it.next()).?.kind);
    try t.expectEqual(h.Kind.pps, (try it.next()).?.kind);
    try t.expect(try it.next() == null);
    for (0..config.len) |end| try t.expectError(error.Truncated, h.Config.parse(config[0..end]));
    var bad = config;
    bad[23] += 1;
    try t.expectError(error.InvalidArray, h.Config.parse(&bad));
    bad = config;
    bad[21] = 14;
    try t.expectError(error.InvalidLengthSize, h.Config.parse(&bad));
}

test "fragmented lengths and payloads, retry and zero-copy fast path" {
    const c = try h.Config.parse(&config);
    const bytes = "\x00\x00\x00" ++ [_]u8{idr.len} ++ idr;
    for (0..bytes.len + 1) |i| {
        const parts = [_][]const u8{ bytes[0..i], "", bytes[i..] };
        var it = c.samples(&parts);
        var scratch: [idr.len]u8 = undefined;
        const split = i > 4 and i < bytes.len;
        if (split) try t.expectError(error.ScratchTooSmall, it.next(&.{}));
        const unit = (try it.next(&scratch)).?;
        try t.expectEqualSlices(u8, idr[2..], unit.payload);
        if (!split) try t.expect(unit.payload.ptr == bytes[6..].ptr);
        try t.expect(try it.next(&scratch) == null);
    }
    var short = c.samples(&.{bytes[0 .. bytes.len - 1]});
    try t.expectError(error.Truncated, short.next(&.{}));
}

test "invalid headers, unescaped start codes and malformed escapes" {
    try t.expectError(error.InvalidHeader, h.Nal.parse("\x80\x01"));
    try t.expectError(error.InvalidHeader, h.Nal.parse("\x42\x00"));
    try t.expectError(error.WrongNalType, (try h.Nal.parse(pps)).sps());
    for ([_][]const u8{ "\x00\x00\x01", "\x00\x00\x03", "\x00\x00\x03\x04" }) |data| {
        var b = Bits{ .bytes = data };
        try t.expectError(error.InvalidEscape, b.read(24));
    }
}

test "Exp-Golomb signs and bounded prefix" {
    var b = Bits{ .bytes = "\xa6" }; // 1, 010, 011, 0
    try t.expectEqual(0, try b.ue(0));
    try t.expectEqual(1, try b.se(-1, 1));
    try t.expectEqual(-1, try b.se(-1, 1));
    var long = Bits{ .bytes = "\x00\x00\x03\x00\x00" };
    try t.expectError(error.InvalidSyntax, long.ue(0xffffffff));
}

test "parameter sets reject truncation and trailing data" {
    inline for (.{ vps, sps, pps }) |unit| {
        for (2..unit.len) |i| {
            const n = try h.Nal.parse(unit[0..i]);
            switch (n.kind) {
                .vps => if (n.vps()) |_| return error.UnexpectedSuccess else |_| {},
                .sps => if (n.sps()) |_| return error.UnexpectedSuccess else |_| {},
                .pps => if (n.pps()) |_| return error.UnexpectedSuccess else |_| {},
                else => unreachable,
            }
        }
    }
    try t.expectError(error.InvalidTrailingBits, (try h.Nal.parse(pps ++ "\x00")).pps());
}

test "one and two byte lengths preserve sample boundaries" {
    inline for (.{ 1, 2 }) |size| {
        const prefix = "\x00" ** (size - 1) ++ "\x03";
        const unit = prefix ++ "\x02\x01\xc0";
        var it = h.Samples{ .length_size = size, .extents = &.{unit ++ unit} };
        for (0..2) |_| {
            const n = (try it.next(&.{})).?;
            const slice = try n.slicePrefix();
            try t.expect(slice.first);
            try t.expectEqual(0, slice.pps_id);
        }
        try t.expect(try it.next(&.{}) == null);
    }
}

test "IDR header through the first CABAC byte, checked with FFmpeg trace_headers" {
    const s = try (try h.Nal.parse(sps)).sps();
    var p = try (try h.Nal.parse(pps)).pps();
    const n = try h.Nal.parse(idr);
    const sl = try n.intraSlice(&s, &p);
    const i = sl.independent.?;
    try t.expectEqual(7, i.qp_delta);
    try t.expectEqual(33, i.qp);
    try t.expect(i.sao_luma and i.sao_chroma and i.loop_filter_across_slices);
    try t.expectEqualSlices(u8, idr[5..], sl.data);
    for (2..6) |end| try t.expectError(error.Truncated, (try h.Nal.parse(idr[0..end])).intraSlice(&s, &p));
    const unaligned = try h.Nal.parse("\x28\x01\xaf\x1d\x81\xee");
    try t.expectError(error.InvalidAlignment, unaligned.intraSlice(&s, &p));
    const inter = try h.Nal.parse("\x02\x01\xd0");
    try t.expectError(error.NotIntra, inter.intraSlice(&s, &p));
    p.id = 1;
    try t.expectError(error.ParameterSetMismatch, n.intraSlice(&s, &p));
}

test "CRA picture order count and local empty reference set" {
    const s = try (try h.Nal.parse(sps)).sps();
    const p = try (try h.Nal.parse(pps)).pps();
    const n = try h.Nal.parse("\x2a\x01\xac\x0d\x8e\x10\x80");
    const sl = try n.intraSlice(&s, &p);
    try t.expectEqual(3, sl.independent.?.poc_lsb);
    try t.expectEqual(0, sl.independent.?.short_term_count);
    try t.expectEqual(26, sl.independent.?.qp);
    try t.expectEqual(2, sl.data.len);
}

test "optional chroma and deblocking overrides" {
    const s = try (try h.Nal.parse(sps)).sps();
    var p = try (try h.Nal.parse(pps)).pps();
    p.extra_slice_bits = 2;
    p.output_flag_present = true;
    p.slice_chroma_offsets = true;
    p.chroma_qp_list = true;
    p.deblocking_override = true;
    const n = try h.Nal.parse("\x28\x01\xb3\x54\xf1\x0a\x80\x10\x80");
    const i = (try n.intraSlice(&s, &p)).independent.?;
    try t.expect(!i.output and i.cu_chroma_qp_enabled and i.deblocking_override);
    try t.expectEqual(1, i.cb_qp_offset);
    try t.expectEqual(-1, i.cr_qp_offset);
    try t.expectEqual(2, i.beta_offset_div2);
    try t.expectEqual(-2, i.tc_offset_div2);
    try t.expect(!i.loop_filter_across_slices);
}

test "dependent segment with wavefront entry and extension" {
    const s = try (try h.Nal.parse(sps)).sps();
    var p = try (try h.Nal.parse(pps)).pps();
    p.dependent_slices = true;
    p.entropy_sync = true;
    p.slice_header_extension = true;
    const bytes = "\x28\x01\x32\x94\xa9\x60abcde";
    const sl = try (try h.Nal.parse(bytes)).intraSlice(&s, &p);
    try t.expect(sl.independent == null);
    try t.expectEqual(1, sl.address);
    try t.expectEqual(1, sl.extension_len);
    try t.expectEqual(0xa5, sl.extension[0]);
    var parts = sl.substreams();
    try t.expectEqualStrings("abc", (try parts.next()).?);
    try t.expectEqualStrings("de", (try parts.next()).?);
    try t.expect(try parts.next() == null);
    try t.expectError(error.InvalidEntryPoint, (try h.Nal.parse(bytes[0..9])).intraSlice(&s, &p));
}

// x265, 16x16 YUV 4:2:0 with all planes at 128, SAO off, one 16x16 CTU.
test "decode a complete flat intra CTU through end_of_slice_segment_flag" {
    const seq = try h.Nal.parse("\x42\x01\x01\x01\x60\x00\x00\x03\x00\x90\x00\x00\x03\x00\x00\x03\x00\x1e\xa0\x88\x45\x96\x56\x6a\xbc\x2f\x01\x68\x08\x00\x00\x03\x00\x08\x00\x00\x03\x00\xc8\x40");
    const pic = try h.Nal.parse("\x44\x01\xc1\x71\xa1\x12");
    const frame = try h.Nal.parse("\x28\x01\xac\xf8\xd5\xcf\x80");
    const sl = try frame.intraSlice(&try seq.sps(), &try pic.pps());
    const qp = sl.independent.?.qp;
    try t.expectEqual(23, qp);
    var ctx = h.cabac.IntraContexts.init(qp);
    var d = try h.cabac.Decoder.init(sl.data);
    try t.expect(!try d.decision(&ctx.split_cu[0]));
    try t.expect(try d.decision(&ctx.prev_luma));
    try t.expect(!try d.bypass()); // first most-probable mode
    try t.expect(!try d.decision(&ctx.chroma_mode));
    try t.expect(!try d.decision(&ctx.cbf_chroma[0])); // Cb
    try t.expect(!try d.decision(&ctx.cbf_chroma[0])); // Cr
    try t.expect(!try d.decision(&ctx.cbf_luma[1]));
    try t.expect(try d.terminate());
    try t.expectError(error.EndOfCabac, d.bypass());
}

test "CABAC state zero switches MPS and renormalizes on LPS" {
    var ctx = h.cabac.Context.init(154, -12);
    try t.expectEqual(0, ctx.state);
    try t.expect(ctx.mps);
    var d = try h.cabac.Decoder.init("\x96\x40\x00");
    try t.expect(!try d.decision(&ctx));
    try t.expect(!ctx.mps);
    try t.expectEqual(480, d.range);
    try t.expectEqual(61, d.offset);
    try t.expect(!try d.terminate());
    try t.expectEqual(1, try d.bypassBits(3));
    try t.expectEqual(10, d.offset);
}

test "CABAC bounds and emulation prevention" {
    const Decoder = h.cabac.Decoder;
    try t.expectError(error.InvalidCabacOffset, Decoder.init("\xff\x00"));
    try t.expectError(error.Truncated, Decoder.init("\xfe"));
    var d = try Decoder.init("\x00\x00\x03\x00");
    try t.expectEqual(0, try d.bypassBits(15));
    try t.expectError(error.Truncated, d.bypass());
    var invalid = try Decoder.init("\x00\x00\x01");
    try t.expectError(error.InvalidEscape, invalid.bypassBits(8));
}

// x265 open GOP, 320x192. Keep the original CRA header and replace only
// the compressed data with padding of identical length.
test "wavefront CRA substream lengths agree with FFmpeg trace_headers" {
    const seq = "\x42\x01\x01\x01\x60\x00\x00\x03\x00\x90\x00\x00\x03\x00\x00\x03\x00\x3c\xa0\x0a\x08\x0c\x16\x59\x59\xa4\x93\x2b\xc0\x5a\x02\x00\x00\x03\x00\x02\x00\x00\x03\x00\x32\x10";
    const pic = "\x44\x01\xc1\x72\xb4\x62\x40";
    const header = "\x2a\x01\xac\x08\xa9\xc7\x18\xbb\xc0\xb4\xa0";
    const s = try (try h.Nal.parse(seq)).sps();
    const p = try (try h.Nal.parse(pic)).pps();
    const n = try h.Nal.parse(header ++ "\x55" ** (2880 - header.len));
    const sl = try n.intraSlice(&s, &p);
    try t.expectEqual(2, sl.independent.?.poc_lsb);
    try t.expectEqual(7, sl.independent.?.qp_delta);
    var parts = sl.substreams();
    for ([_]usize{ 1505, 723, 641 }) |len| try t.expectEqual(len, (try parts.next()).?.len);
    try t.expect(try parts.next() == null);
}
