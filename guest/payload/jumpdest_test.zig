//! Exercise owned bytecode preparation on the real ZisK backend.
const std = @import("std");
const Bytecode = @import("evmz").code.Bytecode;
const guest_options = @import("guest_options");

comptime {
    if (guest_options.backend != .zisk) @compileError("jumpdest-test requires ZisK");
}

var heap: [8192]u8 align(8) = undefined;
var count: u32 = 0;

fn check(source: []const u8, offset: usize) !void {
    var allocator = std.heap.FixedBufferAllocator.init(heap[offset..]);
    var prepared = try Bytecode.init(allocator.allocator(), source);
    defer prepared.deinit(allocator.allocator());

    // Independent scalar oracle: only PUSH1..PUSH32 skip payload bytes.
    var expected: [256]bool = @splat(false);
    var pc: usize = 0;
    while (pc < source.len) {
        const opcode = source[pc];
        expected[pc] = opcode == 0x5b;
        pc += if (opcode >= 0x60 and opcode <= 0x7f) @as(usize, opcode) - 0x60 + 2 else 1;
    }
    for (0..source.len + 1) |i| {
        if (prepared.isValidJumpDest(i) != expected[i]) return error.WrongDestination;
    }
    if (!std.mem.eql(u8, source, prepared.bytes)) return error.WrongCopy;
    for (prepared.readBytes()[source.len..]) |byte| {
        if (byte != 0) return error.WrongPadding;
    }
    const mask_bits = @bitSizeOf(usize);
    if (source.len % mask_bits != 0) {
        const last = prepared.jumpdests.bits.masks[source.len / mask_bits];
        if (last >> @as(u6, @intCast(source.len % mask_bits)) != 0) return error.TailBits;
    }
    count += 1;
}

fn run() !void {
    var bytes: [256]u8 align(8) = undefined;
    var prng = std.Random.DefaultPrng.init(0x71756d7064657374);
    for (0..8) |offset| {
        for (0..131) |len| {
            for (0..4) |pattern| {
                switch (pattern) {
                    0 => @memset(&bytes, 0),
                    1 => @memset(&bytes, 0x5b),
                    2 => @memset(&bytes, 0x60),
                    else => prng.random().bytes(&bytes),
                }
                try check(bytes[offset..][0..len], offset);
            }
        }
    }
    for (0..32) |width| {
        for (0..67) |at| {
            @memset(&bytes, 0x5b);
            bytes[at] = @intCast(0x60 + width);
            try check(bytes[0..130], at % 8);
        }
    }
    for (0..256) |opcode| {
        for ([_]usize{ 0, 7, 8, 31, 32, 63, 64, 65, 95, 96, 127 }) |at| {
            @memset(&bytes, 0x5b);
            bytes[at] = @intCast(opcode);
            try check(bytes[0..130], at % 8);
        }
    }
}

export fn main() callconv(.c) c_int {
    const output: *volatile [8]u32 = @ptrFromInt(0xa0410000);
    run() catch |err| {
        output.* = .{ 0xbad, count, @intFromError(err), 0, 0, 0, 0, 0 };
        return 1;
    };
    output.* = .{ 0x600d, count, 0, 0, 0, 0, 0, 0 };
    return 0;
}
