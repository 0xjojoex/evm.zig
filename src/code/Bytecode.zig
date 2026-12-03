//! Immutable, execution-ready bytecode artifact.
//!
//! Construction owns and pads the source bytes and eagerly completes
//! jumpdest analysis. Execution receives a borrowed `View`; mutation is
//! limited to owner-side construction/teardown.

const std = @import("std");
const build_options = @import("build_options");
const JumpDestMap = @import("JumpDestMap.zig");
const Opcode = @import("../opcode.zig").Opcode;
const t = @import("../t.zig");

const Bytecode = @This();
const zisk = build_options.guest_backend == .zisk;
const byte_alignment: std.mem.Alignment = if (zisk) .@"8" else .@"1";

pub const zero_padding_len = 33;
const empty_read_bytes: [zero_padding_len]u8 align(byte_alignment.toByteUnits()) = @splat(0);

/// Non-owning execution view. `bytes` is the semantic code and is backed by
/// `zero_padding_len` readable zero bytes. The prepared-code owner must keep
/// both code and jumpdest storage alive through every use.
pub const View = struct {
    bytes: []const u8,
    jumpdest_masks: [*]const usize,

    pub const empty = View{
        .bytes = empty_read_bytes[0..0],
        .jumpdest_masks = JumpDestMap.prepared_empty.bits.masks,
    };
};

/// The semantic code. Always backed by `zero_padding_len` readable zero bytes
/// in the same allocation; see `readBytes`.
bytes: []align(byte_alignment.toByteUnits()) const u8,
jumpdests: JumpDestMap,

/// The borrowed zero-length artifact, for callers that resolve code-less
/// accounts without preparing. Never pass this to `deinit`.
pub const empty = Bytecode{
    .bytes = empty_read_bytes[0..0],
    .jumpdests = .prepared_empty,
};

pub fn init(allocator: std.mem.Allocator, bytes: []const u8) !Bytecode {
    const read_len = std.math.add(usize, bytes.len, zero_padding_len) catch return error.OutOfMemory;
    const read_bytes = try allocator.alignedAlloc(u8, byte_alignment, read_len);
    @memcpy(read_bytes[0..bytes.len], bytes);
    @memset(read_bytes[bytes.len..], 0);

    var self = Bytecode{
        .bytes = read_bytes[0..bytes.len],
        .jumpdests = .empty,
    };
    errdefer self.deinit(allocator);
    if (zisk and bytes.len != 0) {
        // The ZisK bitmap precompile reads whole aligned words, including the
        // last partial word. The owned copy provides both alignment and padding;
        // arbitrary borrowed code still uses JumpDestMap.analyze's software scan.
        self.jumpdests.bits = try std.DynamicBitSetUnmanaged.initEmpty(allocator, bytes.len);
        asm volatile (
            \\csrs 0x81c, %[code]
            \\add x0, %[bitmap], %[size]
            :
            : [code] "r" (read_bytes.ptr),
              [bitmap] "r" (self.jumpdests.bits.masks),
              [size] "r" (bytes.len),
            : .{ .memory = true });
        self.jumpdests.analyzed = true;
    } else {
        try self.jumpdests.analyze(allocator, self.bytes);
    }

    return self;
}

/// `bytes` extended by `zero_padding_len` zero bytes, letting opcode readers
/// over-read past the end of the code without a bounds check. This is exactly
/// the backing allocation, so `deinit` frees through it.
pub fn readBytes(self: *const Bytecode) []align(byte_alignment.toByteUnits()) const u8 {
    return self.bytes.ptr[0 .. self.bytes.len + zero_padding_len];
}

pub fn view(self: *const Bytecode) View {
    return .{
        .bytes = self.bytes,
        .jumpdest_masks = self.jumpdests.bits.masks,
    };
}

pub fn deinit(self: *Bytecode, allocator: std.mem.Allocator) void {
    allocator.free(self.readBytes());
    self.jumpdests.deinit(allocator);
    self.* = undefined;
}

pub fn isValidJumpDest(self: *const Bytecode, target: usize) bool {
    return self.jumpdests.isValidPrepared(self.bytes, target);
}

test "empty bytecode keeps a readable STOP tail" {
    try std.testing.expectEqual(@as(usize, 0), empty.bytes.len);
    try std.testing.expectEqual(zero_padding_len, empty.readBytes().len);
    try std.testing.expectEqual(@as(u8, @backingInt(Opcode.STOP)), empty.readBytes()[0]);
    try std.testing.expect(!empty.isValidJumpDest(0));
}

test "preparing zero-length code owns a padding-only allocation" {
    var bytecode = try Bytecode.init(std.testing.allocator, &.{});
    defer bytecode.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), bytecode.bytes.len);
    try std.testing.expectEqualSlices(u8, &empty_read_bytes, bytecode.readBytes());
    try std.testing.expect(bytecode.bytes.ptr != empty.bytes.ptr);
    try std.testing.expect(bytecode.jumpdests.analyzed);
}

test "bytecode can precompute jumpdest map" {
    const raw = t.bytecode(.{ .PUSH1, .JUMPDEST, .JUMPDEST });
    var bytecode = try Bytecode.init(std.testing.allocator, &raw);
    defer bytecode.deinit(std.testing.allocator);

    try std.testing.expect(bytecode.jumpdests.analyzed);
    try std.testing.expect(!bytecode.isValidJumpDest(1));
    try std.testing.expect(bytecode.isValidJumpDest(2));
}

test "bytecode preparation handles unaligned input and partial bitmap words" {
    var storage: [138]u8 align(8) = undefined;
    for (0..8) |offset| {
        const raw = storage[offset..][0..131];
        @memset(raw, Opcode.JUMPDEST.toByte());
        raw[6] = Opcode.PUSH32.toByte(); // Payload crosses a source-word boundary.
        raw[40] = Opcode.DUPN.toByte(); // Its immediate remains a scan boundary.
        raw[63] = Opcode.PUSH2.toByte(); // Payload crosses a bitmap-word boundary.
        raw[95] = Opcode.PUSH32.toByte();
        raw[129] = Opcode.PUSH32.toByte(); // Truncated final PUSH.
        for (0..raw.len + 1) |len| {
            var bytecode = try Bytecode.init(std.testing.allocator, raw[0..len]);
            defer bytecode.deinit(std.testing.allocator);
            for (0..len) |i| {
                const expected = !(i >= 6 and i <= 38) and i != 40 and
                    !(i >= 63 and i <= 65) and !(i >= 95 and i <= 127) and i < 129;
                try std.testing.expectEqual(expected, bytecode.isValidJumpDest(i));
            }
            try std.testing.expect(!bytecode.isValidJumpDest(len));
            try std.testing.expectEqualSlices(u8, raw[0..len], bytecode.bytes);
            try std.testing.expectEqualSlices(u8, &empty_read_bytes, bytecode.readBytes()[len..]);
        }
    }
}

test "bytecode owns a copy of the code behind a zero-padded tail" {
    const raw = t.bytecode(.{ .PUSH32, 0x01 });
    var bytecode = try Bytecode.init(std.testing.allocator, &raw);
    defer bytecode.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(u8, &raw, bytecode.bytes);
    try std.testing.expect(bytecode.bytes.ptr != raw[0..].ptr);
    try std.testing.expectEqualSlices(
        u8,
        &(@as([Bytecode.zero_padding_len]u8, @splat(0))),
        bytecode.readBytes()[raw.len..],
    );

    const borrowed = bytecode.view();
    try std.testing.expectEqual(raw.len, borrowed.bytes.len);
    try std.testing.expectEqual(bytecode.bytes.ptr, borrowed.bytes.ptr);
}
