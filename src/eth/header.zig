//! Canonical Ethereum execution-header representation and RLP hash.

const std = @import("std");

const Address = @import("../address.zig").Address;
const crypto = @import("../crypto.zig");
const rlp = @import("rlp");
const Revision = @import("revision.zig").Revision;

pub const empty_ommers_hash = [_]u8{
    0x1d, 0xcc, 0x4d, 0xe8, 0xde, 0xc7, 0x5d, 0x7a,
    0xab, 0x85, 0xb5, 0x67, 0xb6, 0xcc, 0xd4, 0x1a,
    0xd3, 0x12, 0x45, 0x1b, 0x94, 0x8a, 0x74, 0x13,
    0xf0, 0xa1, 0x42, 0xfd, 0x40, 0xd4, 0x93, 0x47,
};

pub const pos_nonce: [8]u8 = @splat(0);

pub const Error = std.mem.Allocator.Error || error{
    ExtraDataTooLong,
    HeaderSurfaceMismatch,
};

/// Full execution-header value in canonical RLP field order.
///
/// Fields introduced by forks are optional in the value and are required to
/// match `revision` exactly when encoding or hashing. The shape methods take
/// no revision and require only a contiguous prefix of them.
pub const ExecutionHeader = struct {
    parent_hash: [32]u8,
    ommers_hash: [32]u8 = empty_ommers_hash,
    coinbase: Address,
    state_root: [32]u8,
    transactions_root: [32]u8,
    receipts_root: [32]u8,
    logs_bloom: [256]u8,
    difficulty: u256 = 0,
    number: u64,
    gas_limit: u64,
    gas_used: u64,
    timestamp: u64,
    extra_data: []const u8,
    prev_randao: [32]u8,
    nonce: [8]u8 = pos_nonce,
    base_fee_per_gas: ?u256 = null,
    withdrawals_root: ?[32]u8 = null,
    blob_gas_used: ?u64 = null,
    excess_blob_gas: ?u64 = null,
    parent_beacon_block_root: ?[32]u8 = null,
    requests_hash: ?[32]u8 = null,
    block_access_list_hash: ?[32]u8 = null,
    slot_number: ?u64 = null,

    pub fn validate(self: ExecutionHeader, revision: Revision) Error!void {
        if (self.extra_data.len > 32) return error.ExtraDataTooLong;

        const has_base_fee = revision.isImpl(.london);
        const has_withdrawals = revision.isImpl(.shanghai);
        const has_blob = revision.isImpl(.cancun);
        const has_requests = revision.isImpl(.prague);
        const has_amsterdam = revision.isImpl(.amsterdam);

        if ((self.base_fee_per_gas != null) != has_base_fee or
            (self.withdrawals_root != null) != has_withdrawals or
            (self.blob_gas_used != null) != has_blob or
            (self.excess_blob_gas != null) != has_blob or
            (self.parent_beacon_block_root != null) != has_blob or
            (self.requests_hash != null) != has_requests or
            (self.block_access_list_hash != null) != has_amsterdam or
            (self.slot_number != null) != has_amsterdam)
        {
            return error.HeaderSurfaceMismatch;
        }
    }

    pub fn encodeAlloc(self: ExecutionHeader, allocator: std.mem.Allocator, revision: Revision) Error![]u8 {
        try self.validate(revision);
        return rlp.encodeListAlloc(emitHeader, allocator, &self) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BufferTooSmall,
            error.EncodedLengthMismatch,
            error.EncodedLengthOverflow,
            error.ListLimitExceeded,
            => unreachable,
        };
    }

    pub fn encodedLen(self: ExecutionHeader, revision: Revision) Error!usize {
        try self.validate(revision);
        return rlp.encodedListLen(emitHeader, &self) catch unreachable;
    }

    pub fn hash(self: ExecutionHeader, allocator: std.mem.Allocator, revision: Revision) Error![32]u8 {
        const encoded = try self.encodeAlloc(allocator, revision);
        defer allocator.free(encoded);
        return crypto.keccak256(encoded);
    }

    /// Checks only that the set optional fields form a contiguous prefix of
    /// their canonical order, which is what makes the encoding unambiguous.
    /// Applies no chain rule: no revision surface and no `extra_data` limit.
    /// The caller validates the header against its own chain's rules first.
    ///
    /// Experimental, like the rest of the shape-only header API.
    pub fn validateShape(self: ExecutionHeader) error{HeaderSurfaceMismatch}!void {
        const present = [_]bool{
            self.base_fee_per_gas != null,
            self.withdrawals_root != null,
            self.blob_gas_used != null,
            self.excess_blob_gas != null,
            self.parent_beacon_block_root != null,
            self.requests_hash != null,
            self.block_access_list_hash != null,
            self.slot_number != null,
        };
        var ended = false;
        for (present) |is_set| {
            if (is_set and ended) return error.HeaderSurfaceMismatch;
            ended = !is_set;
        }
    }

    /// Canonical RLP of the base fields followed by every set optional field,
    /// after `validateShape`. Byte-identical to `encodeAlloc` for any header
    /// that `validate` accepts.
    pub fn encodeShapeAlloc(self: ExecutionHeader, allocator: std.mem.Allocator) Error![]u8 {
        try self.validateShape();
        return rlp.encodeListAlloc(emitHeader, allocator, &self) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BufferTooSmall,
            error.EncodedLengthMismatch,
            error.EncodedLengthOverflow,
            error.ListLimitExceeded,
            => unreachable,
        };
    }

    pub fn encodedShapeLen(self: ExecutionHeader) Error!usize {
        try self.validateShape();
        return rlp.encodedListLen(emitHeader, &self) catch unreachable;
    }

    /// Keccak-256 of `encodeShapeAlloc`.
    pub fn shapeHash(self: ExecutionHeader, allocator: std.mem.Allocator) Error![32]u8 {
        const encoded = try self.encodeShapeAlloc(allocator);
        defer allocator.free(encoded);
        return crypto.keccak256(encoded);
    }

    /// Inverse of `encodeShapeAlloc`. `raw` is exactly one canonical RLP list
    /// of the 15 base fields followed by up to 8 optional fields, which fill
    /// the optional fields in canonical order, so the result always passes
    /// `validateShape`. Applies no chain rule: no revision surface and no
    /// `extra_data` limit. The caller validates the header next. `extra_data`
    /// borrows from `raw`.
    ///
    /// The decoder accepts only canonical RLP, so `encodeShapeAlloc` of the
    /// result reproduces `raw` byte for byte and `shapeHash` equals its
    /// Keccak-256.
    ///
    /// Experimental, like the rest of the shape-only header API.
    pub fn decodeShape(raw: []const u8) rlp.ParseError!ExecutionHeader {
        var root = rlp.Cursor.init(raw);
        var fields = try root.nextList();
        try root.expectDone();

        var header: ExecutionHeader = .{
            .parent_hash = try nextFixed(&fields, 32),
            .ommers_hash = try nextFixed(&fields, 32),
            .coinbase = .fromBytes(try nextFixed(&fields, 20)),
            .state_root = try nextFixed(&fields, 32),
            .transactions_root = try nextFixed(&fields, 32),
            .receipts_root = try nextFixed(&fields, 32),
            .logs_bloom = try nextFixed(&fields, 256),
            .difficulty = try fields.nextInt(u256),
            .number = try fields.nextInt(u64),
            .gas_limit = try fields.nextInt(u64),
            .gas_used = try fields.nextInt(u64),
            .timestamp = try fields.nextInt(u64),
            .extra_data = try fields.nextBytes(),
            .prev_randao = try nextFixed(&fields, 32),
            .nonce = try nextFixed(&fields, 8),
        };
        if (!fields.isDone()) header.base_fee_per_gas = try fields.nextInt(u256);
        if (!fields.isDone()) header.withdrawals_root = try nextFixed(&fields, 32);
        if (!fields.isDone()) header.blob_gas_used = try fields.nextInt(u64);
        if (!fields.isDone()) header.excess_blob_gas = try fields.nextInt(u64);
        if (!fields.isDone()) header.parent_beacon_block_root = try nextFixed(&fields, 32);
        if (!fields.isDone()) header.requests_hash = try nextFixed(&fields, 32);
        if (!fields.isDone()) header.block_access_list_hash = try nextFixed(&fields, 32);
        if (!fields.isDone()) header.slot_number = try fields.nextInt(u64);
        try fields.expectDone();
        return header;
    }
};

fn nextFixed(fields: *rlp.Cursor, comptime len: usize) rlp.ParseError![len]u8 {
    return (try fields.nextBytesExact(len))[0..len].*;
}

const SharedHeader = struct {
    parent_hash: [32]u8,
    ommers_hash: [32]u8,
    coinbase: Address,
    state_root: [32]u8,
    transactions_root: [32]u8,
    receipts_root: [32]u8,
    logs_bloom: [256]u8,
    difficulty: u256,
    number: u64,
    gas_limit: u64,
    gas_used: u64,
    timestamp: u64,
    extra_data: []const u8,
    prev_randao: [32]u8,
    nonce: [8]u8,
};

fn emitHeader(fields: anytype, header: *const ExecutionHeader) rlp.EncodeError!void {
    try fields.encodeFields(SharedHeader, header);

    if (header.base_fee_per_gas) |value| try fields.encode(u256, value);
    if (header.withdrawals_root) |value| try fields.encode([32]u8, value);
    if (header.blob_gas_used) |value| try fields.encode(u64, value);
    if (header.excess_blob_gas) |value| try fields.encode(u64, value);
    if (header.parent_beacon_block_root) |value| try fields.encode([32]u8, value);
    if (header.requests_hash) |value| try fields.encode([32]u8, value);
    if (header.block_access_list_hash) |value| try fields.encode([32]u8, value);
    if (header.slot_number) |value| try fields.encode(u64, value);
}

test "execution header reproduces Ethereum mainnet genesis hash" {
    const zero_hash: [32]u8 = @splat(0);
    const empty_root = testHex("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421");
    const header = ExecutionHeader{
        .parent_hash = zero_hash,
        .coinbase = .zero,
        .state_root = testHex("d7f8974fb5ac78d9ac099b9ad5018bedc2ce0a72dad1827a1709da30580f0544"),
        .transactions_root = empty_root,
        .receipts_root = empty_root,
        .logs_bloom = @as([256]u8, @splat(0)),
        .difficulty = 17_179_869_184,
        .number = 0,
        .gas_limit = 5_000,
        .gas_used = 0,
        .timestamp = 0,
        .extra_data = &testHex("11bbe8db4e347b4e8c937c1c8370e4b5ed33adb3db69cbdb7a38e1e50b1b82fa"),
        .prev_randao = zero_hash,
        .nonce = testHex("0000000000000042"),
    };

    try expectHash(
        try header.hash(std.testing.allocator, .frontier),
        "d4e56740f876aef8c010b86a40d5f56745a118d0906a34e69aec8c0db1cb8fa3",
    );
}

test "execution header reproduces Amsterdam EEST genesis hash" {
    const zero_hash: [32]u8 = @splat(0);
    const empty_root = testHex("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421");
    const header = ExecutionHeader{
        .parent_hash = zero_hash,
        .coinbase = Address.fromBytes(@as([20]u8, @splat(0))),
        .state_root = testHex("d5ef849c559173e07d44d46a906eb95cbe0f1e417bf7aef21109efc88c3cf5fc"),
        .transactions_root = empty_root,
        .receipts_root = empty_root,
        .logs_bloom = @as([256]u8, @splat(0)),
        .number = 0,
        .gas_limit = 0x210f3e20,
        .gas_used = 0,
        .timestamp = 0,
        .extra_data = &.{0},
        .prev_randao = zero_hash,
        .base_fee_per_gas = 7,
        .withdrawals_root = empty_root,
        .blob_gas_used = 0,
        .excess_blob_gas = 0,
        .parent_beacon_block_root = zero_hash,
        .requests_hash = testHex("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        .block_access_list_hash = empty_ommers_hash,
        .slot_number = 0,
    };

    try expectHash(
        try header.hash(std.testing.allocator, .amsterdam),
        "f738eac1ac9ad987804bb1859ebbedfb24074e6206f9c4324070a5b4d394344c",
    );
}

test "execution header rejects fork-inconsistent field presence" {
    const zero_hash: [32]u8 = @splat(0);
    const header = ExecutionHeader{
        .parent_hash = zero_hash,
        .coinbase = Address.fromBytes(@as([20]u8, @splat(0))),
        .state_root = zero_hash,
        .transactions_root = zero_hash,
        .receipts_root = zero_hash,
        .logs_bloom = @as([256]u8, @splat(0)),
        .number = 0,
        .gas_limit = 0,
        .gas_used = 0,
        .timestamp = 0,
        .extra_data = &.{},
        .prev_randao = zero_hash,
        .base_fee_per_gas = 0,
    };

    try std.testing.expectError(error.HeaderSurfaceMismatch, header.validate(.frontier));
    try header.validate(.london);
}

test "execution header selects the exact revision wire surface with one allocation" {
    const cases = [_]struct {
        revision: Revision,
        field_count: usize,
    }{
        .{ .revision = .frontier, .field_count = 15 },
        .{ .revision = .london, .field_count = 16 },
        .{ .revision = .shanghai, .field_count = 17 },
        .{ .revision = .cancun, .field_count = 20 },
        .{ .revision = .prague, .field_count = 21 },
        .{ .revision = .osaka, .field_count = 21 },
        .{ .revision = .amsterdam, .field_count = 23 },
    };

    for (cases) |case| {
        const header = testHeader(case.revision);
        var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const before = counted.alloc_index;
        const encoded = try header.encodeAlloc(counted.allocator(), case.revision);
        defer counted.allocator().free(encoded);
        try std.testing.expectEqual(before + 1, counted.alloc_index);

        var root = rlp.Cursor.init(encoded);
        var fields = try root.nextList();
        try root.expectDone();
        var field_count: usize = 0;
        for (0..15) |_| {
            _ = try fields.next();
            field_count += 1;
        }
        if (case.revision.isImpl(.london)) {
            try std.testing.expectEqual(@as(u256, 0x10), try fields.nextInt(u256));
            field_count += 1;
        }
        if (case.revision.isImpl(.shanghai)) {
            try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0x22))), try fields.nextBytesExact(32));
            field_count += 1;
        }
        if (case.revision.isImpl(.cancun)) {
            try std.testing.expectEqual(@as(u64, 0x31), try fields.nextInt(u64));
            try std.testing.expectEqual(@as(u64, 0x32), try fields.nextInt(u64));
            try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0x33))), try fields.nextBytesExact(32));
            field_count += 3;
        }
        if (case.revision.isImpl(.prague)) {
            try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0x44))), try fields.nextBytesExact(32));
            field_count += 1;
        }
        if (case.revision.isImpl(.amsterdam)) {
            try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0x55))), try fields.nextBytesExact(32));
            try std.testing.expectEqual(@as(u64, 0x56), try fields.nextInt(u64));
            field_count += 2;
        }
        try std.testing.expectEqual(case.field_count, field_count);
        try fields.expectDone();
    }
}

test "shape encoding carries oversized extra_data that the revision path rejects" {
    var extra_data: [280]u8 = undefined;
    for (&extra_data, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 3);
    var header = testHeader(.prague);
    header.extra_data = &extra_data;

    try std.testing.expectError(error.ExtraDataTooLong, header.validate(.prague));
    try std.testing.expectError(error.ExtraDataTooLong, header.encodeAlloc(std.testing.allocator, .prague));
    try std.testing.expectError(error.ExtraDataTooLong, header.encodedLen(.prague));
    try std.testing.expectError(error.ExtraDataTooLong, header.hash(std.testing.allocator, .prague));

    const encoded = try header.encodeShapeAlloc(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqual(@as(usize, 886), encoded.len);
    try std.testing.expectEqual(encoded.len, try header.encodedShapeLen());
    // Computed with an independent RLP encoder and Keccak-256.
    try expectHash(
        try header.shapeHash(std.testing.allocator),
        "36aa9b53ca85157e907eff8df2b442d9032a865f945cd634730ac554ab832c20",
    );

    // Decode every field back and compare against the input.
    var root = rlp.Cursor.init(encoded);
    var fields = try root.nextList();
    try root.expectDone();
    try std.testing.expectEqualSlices(u8, &header.parent_hash, try fields.nextBytesExact(32));
    try std.testing.expectEqualSlices(u8, &header.ommers_hash, try fields.nextBytesExact(32));
    try std.testing.expectEqualSlices(u8, &header.coinbase.bytes, try fields.nextBytesExact(20));
    try std.testing.expectEqualSlices(u8, &header.state_root, try fields.nextBytesExact(32));
    try std.testing.expectEqualSlices(u8, &header.transactions_root, try fields.nextBytesExact(32));
    try std.testing.expectEqualSlices(u8, &header.receipts_root, try fields.nextBytesExact(32));
    try std.testing.expectEqualSlices(u8, &header.logs_bloom, try fields.nextBytesExact(256));
    try std.testing.expectEqual(header.difficulty, try fields.nextInt(u256));
    try std.testing.expectEqual(header.number, try fields.nextInt(u64));
    try std.testing.expectEqual(header.gas_limit, try fields.nextInt(u64));
    try std.testing.expectEqual(header.gas_used, try fields.nextInt(u64));
    try std.testing.expectEqual(header.timestamp, try fields.nextInt(u64));
    try std.testing.expectEqualSlices(u8, &extra_data, try fields.nextBytes());
    try std.testing.expectEqualSlices(u8, &header.prev_randao, try fields.nextBytesExact(32));
    try std.testing.expectEqualSlices(u8, &header.nonce, try fields.nextBytesExact(8));
    try std.testing.expectEqual(header.base_fee_per_gas.?, try fields.nextInt(u256));
    try std.testing.expectEqualSlices(u8, &header.withdrawals_root.?, try fields.nextBytesExact(32));
    try std.testing.expectEqual(header.blob_gas_used.?, try fields.nextInt(u64));
    try std.testing.expectEqual(header.excess_blob_gas.?, try fields.nextInt(u64));
    try std.testing.expectEqualSlices(u8, &header.parent_beacon_block_root.?, try fields.nextBytesExact(32));
    try std.testing.expectEqualSlices(u8, &header.requests_hash.?, try fields.nextBytesExact(32));
    try fields.expectDone();

    // The 280-byte string needs a two-byte length prefix: 0xb9 0x01 0x18.
    const needle = [_]u8{ 0xb9, 0x01, 0x18 } ++ extra_data[0..4].*;
    try std.testing.expect(std.mem.indexOf(u8, encoded, &needle) != null);
}

test "shape encoding matches the revision path for every Ethereum surface" {
    const revisions = [_]Revision{ .frontier, .london, .shanghai, .cancun, .prague, .amsterdam };
    for (revisions) |revision| {
        const header = testHeader(revision);
        const by_revision = try header.encodeAlloc(std.testing.allocator, revision);
        defer std.testing.allocator.free(by_revision);
        const by_shape = try header.encodeShapeAlloc(std.testing.allocator);
        defer std.testing.allocator.free(by_shape);
        try std.testing.expectEqualSlices(u8, by_revision, by_shape);
        try std.testing.expectEqualSlices(
            u8,
            &try header.hash(std.testing.allocator, revision),
            &try header.shapeHash(std.testing.allocator),
        );
    }
}

test "shape encoding rejects a gap in the optional fields" {
    var header = testHeader(.prague);
    header.withdrawals_root = null;
    try std.testing.expectError(error.HeaderSurfaceMismatch, header.validateShape());
    try std.testing.expectError(error.HeaderSurfaceMismatch, header.encodeShapeAlloc(std.testing.allocator));
    try std.testing.expectError(error.HeaderSurfaceMismatch, header.encodedShapeLen());

    header = testHeader(.cancun);
    header.excess_blob_gas = null;
    try std.testing.expectError(error.HeaderSurfaceMismatch, header.validateShape());

    header = testHeader(.frontier);
    header.slot_number = 1;
    try std.testing.expectError(error.HeaderSurfaceMismatch, header.validateShape());
}

test "shape decoding round trips every optional-field prefix against both encoders" {
    var extra_data: [40]u8 = undefined;
    for (&extra_data, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
    const full = ExecutionHeader{
        .parent_hash = @splat(0x01),
        .ommers_hash = @splat(0x02),
        .coinbase = .fromBytes(@splat(0x03)),
        .state_root = @splat(0x04),
        .transactions_root = @splat(0x05),
        .receipts_root = @splat(0x06),
        .logs_bloom = @splat(0x07),
        .difficulty = 0x0802,
        .number = 0x0903,
        .gas_limit = 0x0a04,
        .gas_used = 0x0b05,
        .timestamp = 0x0c06,
        .extra_data = &extra_data,
        .prev_randao = @splat(0x0d),
        .nonce = @splat(0x0e),
        .base_fee_per_gas = 0x0f07,
        .withdrawals_root = @splat(0x10),
        .blob_gas_used = 0x1108,
        .excess_blob_gas = 0x1209,
        .parent_beacon_block_root = @splat(0x13),
        .requests_hash = @splat(0x14),
        .block_access_list_hash = @splat(0x15),
        .slot_number = 0x160a,
    };
    // Optional-field count of each Ethereum revision's wire surface.
    const surfaces = [_]struct { optional: usize, revision: Revision }{
        .{ .optional = 0, .revision = .frontier },
        .{ .optional = 1, .revision = .london },
        .{ .optional = 2, .revision = .shanghai },
        .{ .optional = 5, .revision = .cancun },
        .{ .optional = 6, .revision = .prague },
        .{ .optional = 8, .revision = .amsterdam },
    };

    for (0..9) |optional| {
        var header = full;
        if (optional < 8) header.slot_number = null;
        if (optional < 7) header.block_access_list_hash = null;
        if (optional < 6) header.requests_hash = null;
        if (optional < 5) header.parent_beacon_block_root = null;
        if (optional < 4) header.excess_blob_gas = null;
        if (optional < 3) header.blob_gas_used = null;
        if (optional < 2) header.withdrawals_root = null;
        if (optional < 1) header.base_fee_per_gas = null;

        const raw = try header.encodeShapeAlloc(std.testing.allocator);
        defer std.testing.allocator.free(raw);
        const decoded = try ExecutionHeader.decodeShape(raw);
        try std.testing.expectEqualDeep(header, decoded);
        try std.testing.expect(@intFromPtr(decoded.extra_data.ptr) >= @intFromPtr(raw.ptr));
        try std.testing.expect(@intFromPtr(decoded.extra_data.ptr) < @intFromPtr(raw.ptr) + raw.len);

        const again = try decoded.encodeShapeAlloc(std.testing.allocator);
        defer std.testing.allocator.free(again);
        try std.testing.expectEqualSlices(u8, raw, again);

        for (surfaces) |surface| {
            if (surface.optional != optional) continue;
            var ethereum = header;
            ethereum.extra_data = extra_data[0..32];
            const by_revision = try ethereum.encodeAlloc(std.testing.allocator, surface.revision);
            defer std.testing.allocator.free(by_revision);
            const parsed = try ExecutionHeader.decodeShape(by_revision);
            try std.testing.expectEqualDeep(ethereum, parsed);
            try parsed.validate(surface.revision);
        }
    }
}

test "shape decoding rejects malformed and non-canonical headers" {
    const amsterdam = try testHeader(.amsterdam).encodeShapeAlloc(std.testing.allocator);
    defer std.testing.allocator.free(amsterdam);
    const amsterdam_payload = (try rlp.parseExact(amsterdam)).payload();
    const frontier = try testHeader(.frontier).encodeShapeAlloc(std.testing.allocator);
    defer std.testing.allocator.free(frontier);
    const frontier_payload = (try rlp.parseExact(frontier)).payload();

    // A byte after the header list.
    const trailing = try std.mem.concat(std.testing.allocator, u8, &.{ amsterdam, &.{0x80} });
    defer std.testing.allocator.free(trailing);
    try std.testing.expectError(error.TrailingBytes, ExecutionHeader.decodeShape(trailing));

    // A 24th field after `slot_number`.
    const extra_field = try testList(&.{ amsterdam_payload, &.{0x01} });
    defer std.testing.allocator.free(extra_field);
    try std.testing.expectError(error.TrailingBytes, ExecutionHeader.decodeShape(extra_field));

    // 14 fields: the 9-byte nonce item is dropped.
    const short = try testList(&.{frontier_payload[0 .. frontier_payload.len - 9]});
    defer std.testing.allocator.free(short);
    try std.testing.expectError(error.InputTooShort, ExecutionHeader.decodeShape(short));

    // `slot_number` 0x56 with a leading zero byte.
    try std.testing.expectEqual(@as(u8, 0x56), amsterdam_payload[amsterdam_payload.len - 1]);
    const leading_zero = try testList(&.{
        amsterdam_payload[0 .. amsterdam_payload.len - 1],
        &.{ 0x82, 0x00, 0x56 },
    });
    defer std.testing.allocator.free(leading_zero);
    try std.testing.expectError(error.NonCanonicalInteger, ExecutionHeader.decodeShape(leading_zero));

    // `slot_number` 0x56 as a one-byte string instead of the byte itself.
    const long_byte = try testList(&.{
        amsterdam_payload[0 .. amsterdam_payload.len - 1],
        &.{ 0x81, 0x56 },
    });
    defer std.testing.allocator.free(long_byte);
    try std.testing.expectError(error.NonCanonicalSingleByte, ExecutionHeader.decodeShape(long_byte));
}

/// RLP list whose payload is `parts` concatenated.
fn testList(parts: []const []const u8) ![]u8 {
    const payload = try std.mem.concat(std.testing.allocator, u8, parts);
    defer std.testing.allocator.free(payload);
    var prefix_buffer: [rlp.max_length_prefix_bytes]u8 = undefined;
    const prefix = rlp.listPrefix(&prefix_buffer, payload.len);
    return std.mem.concat(std.testing.allocator, u8, &.{ prefix, payload });
}

fn testHeader(revision: Revision) ExecutionHeader {
    const zero_hash: [32]u8 = @splat(0);
    return .{
        .parent_hash = zero_hash,
        .coinbase = Address.fromBytes(@as([20]u8, @splat(0))),
        .state_root = zero_hash,
        .transactions_root = zero_hash,
        .receipts_root = zero_hash,
        .logs_bloom = @as([256]u8, @splat(0)),
        .number = 1,
        .gas_limit = 30_000_000,
        .gas_used = 21_000,
        .timestamp = 1,
        .extra_data = &.{},
        .prev_randao = zero_hash,
        .base_fee_per_gas = if (revision.isImpl(.london)) 0x10 else null,
        .withdrawals_root = if (revision.isImpl(.shanghai)) @as([32]u8, @splat(0x22)) else null,
        .blob_gas_used = if (revision.isImpl(.cancun)) 0x31 else null,
        .excess_blob_gas = if (revision.isImpl(.cancun)) 0x32 else null,
        .parent_beacon_block_root = if (revision.isImpl(.cancun)) @as([32]u8, @splat(0x33)) else null,
        .requests_hash = if (revision.isImpl(.prague)) @as([32]u8, @splat(0x44)) else null,
        .block_access_list_hash = if (revision.isImpl(.amsterdam)) @as([32]u8, @splat(0x55)) else null,
        .slot_number = if (revision.isImpl(.amsterdam)) 0x56 else null,
    };
}

fn testHex(comptime hex: []const u8) [hex.len / 2]u8 {
    var bytes: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    return bytes;
}

fn expectHash(actual: [32]u8, comptime expected_hex: []const u8) !void {
    const expected = testHex(expected_hex);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}
