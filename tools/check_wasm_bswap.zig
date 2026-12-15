//! Fail when LLVM IR for wasm contains a byte swap LLVM 22 can miscompile.
//!
//! wasm has no byte-swap instruction, so LLVM expands `llvm.bswap`. For an
//! integer wider than 64 bits that is not a whole number of 64-bit words, such
//! as `i160`, the expansion can OR an unrelated value into the result. evmz
//! avoids forming such swaps (see `uint256.fromBytes`); this check keeps it so.
// tidy:root

const std = @import("std");

const usage = "usage: check-wasm-bswap <file.ll>\n";
const pattern = "@llvm.bswap.i";

/// Bit widths LLVM 22 may miscompile when it expands a byte swap on wasm.
fn isRiskyWidth(bits: u32) bool {
    return bits > 64 and bits % 64 != 0;
}

/// Records every risky width in `text`. A match whose digits run to the end of
/// `text` is skipped unless `at_end`, because the next chunk holds its rest.
fn scan(
    allocator: std.mem.Allocator,
    text: []const u8,
    at_end: bool,
    risky: *std.ArrayList(u32),
) !void {
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, text, index, pattern)) |start| {
        const digits_start = start + pattern.len;
        var end = digits_start;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        index = end;
        if (end == text.len and !at_end) break;
        const bits = std.fmt.parseInt(u32, text[digits_start..end], 10) catch continue;
        if (isRiskyWidth(bits) and std.mem.indexOfScalar(u32, risky.items, bits) == null)
            try risky.append(allocator, bits);
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    _ = args.skip();
    const path = args.next() orelse {
        std.debug.print(usage, .{});
        std.process.exit(2);
    };

    const file = std.Io.Dir.cwd().openFile(init.io, path, .{}) catch |err| {
        std.debug.print("check-wasm-bswap: {s}: {s}\n", .{ path, @errorName(err) });
        std.process.exit(1);
    };
    defer file.close(init.io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(init.io, &read_buffer);

    // Each chunk starts with the previous chunk's tail, so a match split
    // across two reads is seen whole in the second.
    const overlap = 64;
    const chunk = try allocator.alloc(u8, 4 * 1024 * 1024);
    var risky: std.ArrayList(u32) = .empty;
    var carried: usize = 0;
    while (true) {
        const read = try reader.interface.readSliceShort(chunk[carried..]);
        const len = carried + read;
        const at_end = len < chunk.len;
        try scan(allocator, chunk[0..len], at_end, &risky);
        if (at_end) break;
        std.mem.copyForwards(u8, chunk[0..overlap], chunk[len - overlap .. len]);
        carried = overlap;
    }

    if (risky.items.len == 0) {
        std.debug.print(
            "check-wasm-bswap: {s}: no byte swap wider than 64 bits outside whole 64-bit words\n",
            .{path},
        );
        return;
    }
    std.debug.print("check-wasm-bswap: {s}: byte swaps LLVM can miscompile on wasm:", .{path});
    std.mem.sort(u32, risky.items, {}, std.sort.asc(u32));
    for (risky.items) |bits| std.debug.print(" i{d}", .{bits});
    std.debug.print("\n", .{});
    std.process.exit(1);
}

fn expectRisky(text: []const u8, at_end: bool, expected: []const u32) !void {
    var risky: std.ArrayList(u32) = .empty;
    defer risky.deinit(std.testing.allocator);
    try scan(std.testing.allocator, text, at_end, &risky);
    try std.testing.expectEqualSlices(u32, expected, risky.items);
}

test "flags only widths above 64 bits that are not whole 64-bit words" {
    try expectRisky(
        \\  %a = call i64 @llvm.bswap.i64(i64 %x)
        \\  %b = call i48 @llvm.bswap.i48(i48 %x)
        \\  %c = call i256 @llvm.bswap.i256(i256 %x)
        \\  %d = call i128 @llvm.bswap.i128(i128 %x)
        \\  %e = call i160 @llvm.bswap.i160(i160 %x)
        \\  %f = call <4 x i32> @llvm.bswap.v4i32(<4 x i32> %v)
        \\declare i80 @llvm.bswap.i80(i80)
    , true, &.{ 160, 80 });
}

test "a width cut off at the chunk end waits for the next chunk" {
    // "i1600" cut to "i160" must not be reported from the first chunk.
    try expectRisky("call i1600 @llvm.bswap.i160", false, &.{});
    try expectRisky("call i1600 @llvm.bswap.i160", true, &.{160});
}
