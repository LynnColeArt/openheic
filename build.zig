const std = @import("std");

pub fn build(b: *std.Build) void {
    const module = b.addModule("openheic", .{
        .root_source_file = b.path("src/root.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    const check = b.step("test", "Run library tests");
    check.dependOn(&tests.step);
    b.default_step = check;
}
