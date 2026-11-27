const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const evmz = b.dependency("evmz", .{
        .target = target,
        .optimize = optimize,
        .core = false,
    });
    const module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "rlp", .module = evmz.module("rlp") },
            .{ .name = "mpt", .module = evmz.module("mpt") },
            .{ .name = "ssz", .module = evmz.module("ssz") },
        },
    });
    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Analyze every module a core-less consumer imports")
        .dependOn(&b.addRunArtifact(tests).step);
}
