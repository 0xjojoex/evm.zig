const std = @import("std");
const uint256 = @import("../uint256.zig");

const ExactSlab = @import("stdx").ExactSlab;
const rlp = @import("rlp");
const transaction = @import("types.zig");
const transaction_envelope = @import("envelope.zig");
const frames = @import("frames.zig");
const type_id = @import("type_id.zig");
const transaction_signing = @import("signing.zig");

const Address = @import("../address.zig").Address;

pub const Error = std.mem.Allocator.Error || rlp.ParseError || transaction_signing.SenderRecoveryError || error{
    InvalidTransactionEnvelope,
    InvalidTransactionFormat,
    UnsupportedTransactionType,
} || error{Overflow};

const Counts = struct {
    access_entries: usize = 0,
    storage_keys: usize = 0,
    blob_hashes: usize = 0,
    authorizations: usize = 0,
    frames: usize = 0,
    signatures: usize = 0,
    nonce_keys: usize = 0,

    fn add(self: *Counts, other: Counts) Error!void {
        self.access_entries = try std.math.add(usize, self.access_entries, other.access_entries);
        self.storage_keys = try std.math.add(usize, self.storage_keys, other.storage_keys);
        self.blob_hashes = try std.math.add(usize, self.blob_hashes, other.blob_hashes);
        self.authorizations = try std.math.add(usize, self.authorizations, other.authorizations);
        self.frames = try std.math.add(usize, self.frames, other.frames);
        self.signatures = try std.math.add(usize, self.signatures, other.signatures);
        self.nonce_keys = try std.math.add(usize, self.nonce_keys, other.nonce_keys);
    }
};

const Storage = struct {
    slab: ExactSlab,
    transactions: []transaction.DecodedTransaction,
    access_entries: []transaction.AccessListEntry,
    storage_keys: []u256,
    blob_hashes: []u256,
    authorizations: []transaction.RecoveredAuthorization,
    frames: []frames.Frame,
    signatures: []frames.Signature,
    nonce_keys: []u256,

    fn init(allocator: std.mem.Allocator, transaction_count: usize, counts: Counts) Error!Storage {
        var slab_len: usize = 0;
        slab_len = try ExactSlab.reserve(transaction.DecodedTransaction, slab_len, transaction_count);
        slab_len = try ExactSlab.reserve(transaction.AccessListEntry, slab_len, counts.access_entries);
        slab_len = try ExactSlab.reserve(u256, slab_len, counts.storage_keys);
        slab_len = try ExactSlab.reserve(u256, slab_len, counts.blob_hashes);
        slab_len = try ExactSlab.reserve(transaction.RecoveredAuthorization, slab_len, counts.authorizations);
        slab_len = try ExactSlab.reserve(frames.Frame, slab_len, counts.frames);
        slab_len = try ExactSlab.reserve(frames.Signature, slab_len, counts.signatures);
        slab_len = try ExactSlab.reserve(u256, slab_len, counts.nonce_keys);

        var slab = try ExactSlab.init(allocator, slab_len);
        return .{
            .slab = slab,
            .transactions = slab.take(transaction.DecodedTransaction, transaction_count),
            .access_entries = slab.take(transaction.AccessListEntry, counts.access_entries),
            .storage_keys = slab.take(u256, counts.storage_keys),
            .blob_hashes = slab.take(u256, counts.blob_hashes),
            .authorizations = slab.take(transaction.RecoveredAuthorization, counts.authorizations),
            .frames = slab.take(frames.Frame, counts.frames),
            .signatures = slab.take(frames.Signature, counts.signatures),
            .nonce_keys = slab.take(u256, counts.nonce_keys),
        };
    }

    fn deinit(self: *Storage, allocator: std.mem.Allocator) void {
        self.slab.deinit(allocator);
        self.* = undefined;
    }
};

/// One decoded transaction and the flat storage backing its nested slices.
/// `encoded` and `tx.input` borrow the caller's raw envelope.
pub const Decoded = struct {
    tx: transaction.Transaction,
    encoded: []const u8,
    storage: Storage,

    pub fn deinit(self: *Decoded, allocator: std.mem.Allocator) void {
        self.storage.deinit(allocator);
        self.* = undefined;
    }
};

/// Block-lifetime owner for raw transaction decoding. Every nested transaction
/// slice points into one of these exact flat buffers.
pub const DecodedBatch = struct {
    transactions: []transaction.DecodedTransaction,
    storage: Storage,

    pub fn deinit(self: *DecodedBatch, allocator: std.mem.Allocator) void {
        self.storage.deinit(allocator);
        self.* = undefined;
    }
};

pub fn decodeRaw(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    const sender = if (isFrameEnvelope(bytes))
        Address.zero
    else
        (try transaction_signing.recoverSender(allocator, bytes)).sender;
    return decodeRawAssumeSender(allocator, bytes, sender);
}

/// EIP-8141 envelopes name their sender in the payload and carry no envelope
/// signature, so decoding reads the sender instead of recovering it.
fn isFrameEnvelope(bytes: []const u8) bool {
    return bytes.len != 0 and bytes[0] == type_id.frame;
}

/// Decode an envelope whose sender was already authenticated by a trusted
/// ingress adapter. The caller must bind `sender` to this exact signed payload.
/// A frame transaction ignores `sender` and reads its own.
pub fn decodeRawAssumeSender(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    sender: Address,
) Error!Decoded {
    var storage = try Storage.init(allocator, 0, try inspectRaw(bytes));
    errdefer storage.deinit(allocator);
    var fill = Fill.init(&storage);
    const tx = try decodeRawInto(bytes, sender, &fill);
    try fill.expectDone();
    return .{ .tx = tx, .encoded = bytes, .storage = storage };
}

/// Decode a block of envelopes with ordinary signature recovery.
pub fn decodeRawBatch(
    allocator: std.mem.Allocator,
    raw_transactions: []const []const u8,
) Error!DecodedBatch {
    return decodeRawBatchWith(allocator, raw_transactions, RecoverSender{});
}

/// Decode a block with a caller-owned sender authenticator. `resolver` must
/// expose `resolve(allocator, index, encoded) !Address`.
pub fn decodeRawBatchWith(
    allocator: std.mem.Allocator,
    raw_transactions: []const []const u8,
    resolver: anytype,
) !DecodedBatch {
    var counts: Counts = .{};
    for (raw_transactions) |encoded| try counts.add(try inspectRaw(encoded));

    var storage = try Storage.init(allocator, raw_transactions.len, counts);
    errdefer storage.deinit(allocator);

    var fill = Fill.init(&storage);
    for (storage.transactions, raw_transactions, 0..) |*target, encoded, index| {
        const sender = if (isFrameEnvelope(encoded))
            Address.zero
        else
            try resolver.resolve(allocator, index, encoded);
        target.* = .initAssumeDecoded(try decodeRawInto(encoded, sender, &fill), encoded);
    }
    try fill.expectDone();
    return .{ .transactions = storage.transactions, .storage = storage };
}

const RecoverSender = struct {
    fn resolve(
        _: RecoverSender,
        allocator: std.mem.Allocator,
        _: usize,
        encoded: []const u8,
    ) Error!Address {
        return (try transaction_signing.recoverSender(allocator, encoded)).sender;
    }
};

fn decodeRawInto(bytes: []const u8, sender: Address, fill: *Fill) Error!transaction.Transaction {
    const envelope = try transaction_envelope.decodeEnvelope(bytes);
    return switch (envelope) {
        .legacy => |legacy| decodeLegacy(legacy, sender),
        .typed => |typed| decodeTyped(typed, sender, fill),
    };
}

fn decodeLegacy(bytes: []const u8, sender: Address) Error!transaction.Transaction {
    var cursor = rlp.Cursor.init(bytes);
    var fields = try cursor.nextList();
    try cursor.expectDone();

    const nonce = try fields.nextInt(u256);
    const gas_price = try fields.nextInt(u256);
    const gas_limit = try fields.nextInt(u64);
    const to = try nextTo(&fields);
    const value = try fields.nextInt(u256);
    const input = try fields.nextBytes();
    const v = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    try fields.expectDone();

    return .{
        .kind = .legacy,
        .sender = sender,
        .chain_id = if (v >= 35) (v - 35) / 2 else null,
        .nonce = nonce,
        .gas_limit = gas_limit,
        .to = to,
        .value = value,
        .input = input,
        .gas_price = gas_price,
    };
}

fn decodeTyped(typed: transaction_envelope.TypedEnvelope, sender: Address, fill: *Fill) Error!transaction.Transaction {
    var cursor = rlp.Cursor.init(typed.payload);
    var fields = try cursor.nextList();
    try cursor.expectDone();

    return switch (typed.type_id) {
        0x01 => decodeAccessList(&fields, sender, fill),
        0x02 => decodeDynamicFee(&fields, sender, fill),
        0x03 => decodeBlob(&fields, sender, fill),
        transaction_envelope.set_code_transaction_type => decodeSetCode(&fields, sender, fill),
        type_id.frame => decodeFrame(&fields, fill),
        else => error.UnsupportedTransactionType,
    };
}

fn decodeAccessList(fields: *rlp.Cursor, sender: Address, fill: *Fill) Error!transaction.Transaction {
    const chain_id = try fields.nextInt(u256);
    const nonce = try fields.nextInt(u256);
    const gas_price = try fields.nextInt(u256);
    const gas_limit = try fields.nextInt(u64);
    const to = try nextTo(fields);
    const value = try fields.nextInt(u256);
    const input = try fields.nextBytes();
    const access_list = try fill.nextAccessList(fields);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    try fields.expectDone();

    return .{
        .kind = .access_list,
        .sender = sender,
        .chain_id = chain_id,
        .nonce = nonce,
        .gas_limit = gas_limit,
        .to = to,
        .value = value,
        .input = input,
        .gas_price = gas_price,
        .access_list = access_list,
    };
}

fn decodeDynamicFee(fields: *rlp.Cursor, sender: Address, fill: *Fill) Error!transaction.Transaction {
    const chain_id = try fields.nextInt(u256);
    const nonce = try fields.nextInt(u256);
    const max_priority_fee_per_gas = try fields.nextInt(u256);
    const max_fee_per_gas = try fields.nextInt(u256);
    const gas_limit = try fields.nextInt(u64);
    const to = try nextTo(fields);
    const value = try fields.nextInt(u256);
    const input = try fields.nextBytes();
    const access_list = try fill.nextAccessList(fields);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    try fields.expectDone();

    return .{
        .kind = .dynamic_fee,
        .sender = sender,
        .chain_id = chain_id,
        .nonce = nonce,
        .gas_limit = gas_limit,
        .to = to,
        .value = value,
        .input = input,
        .max_fee_per_gas = max_fee_per_gas,
        .max_priority_fee_per_gas = max_priority_fee_per_gas,
        .access_list = access_list,
    };
}

fn decodeBlob(fields: *rlp.Cursor, sender: Address, fill: *Fill) Error!transaction.Transaction {
    const chain_id = try fields.nextInt(u256);
    const nonce = try fields.nextInt(u256);
    const max_priority_fee_per_gas = try fields.nextInt(u256);
    const max_fee_per_gas = try fields.nextInt(u256);
    const gas_limit = try fields.nextInt(u64);
    const to = try nextTo(fields);
    const value = try fields.nextInt(u256);
    const input = try fields.nextBytes();
    const access_list = try fill.nextAccessList(fields);
    const max_fee_per_blob_gas = try fields.nextInt(u256);
    const blob_hashes = try fill.nextHashList(fields);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    try fields.expectDone();

    return .{
        .kind = .blob,
        .sender = sender,
        .chain_id = chain_id,
        .nonce = nonce,
        .gas_limit = gas_limit,
        .to = to,
        .value = value,
        .input = input,
        .max_fee_per_gas = max_fee_per_gas,
        .max_priority_fee_per_gas = max_priority_fee_per_gas,
        .max_fee_per_blob_gas = max_fee_per_blob_gas,
        .blob_hashes = blob_hashes,
        .access_list = access_list,
    };
}

fn decodeSetCode(fields: *rlp.Cursor, sender: Address, fill: *Fill) Error!transaction.Transaction {
    const chain_id = try fields.nextInt(u256);
    const nonce = try fields.nextInt(u256);
    const max_priority_fee_per_gas = try fields.nextInt(u256);
    const max_fee_per_gas = try fields.nextInt(u256);
    const gas_limit = try fields.nextInt(u64);
    const to = try nextTo(fields);
    const value = try fields.nextInt(u256);
    const input = try fields.nextBytes();
    const access_list = try fill.nextAccessList(fields);
    const authorization_list = try fill.nextAuthorizationList(fields);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    _ = try fields.nextInt(u256);
    try fields.expectDone();

    return .{
        .kind = .set_code,
        .sender = sender,
        .chain_id = chain_id,
        .nonce = nonce,
        .gas_limit = gas_limit,
        .to = to,
        .value = value,
        .input = input,
        .max_fee_per_gas = max_fee_per_gas,
        .max_priority_fee_per_gas = max_priority_fee_per_gas,
        .access_list = access_list,
        .authorization_list = authorization_list.entries,
        .authorization_count = authorization_list.count,
    };
}

fn decodeFrame(fields: *rlp.Cursor, fill: *Fill) Error!transaction.Transaction {
    const chain_id = try fields.nextInt(u256);
    // EIP-8250 replaces `nonce` with the `nonce_keys` list and a `u64`
    // `nonce_seq`; the spec decides which layout it accepts.
    const nonce_keys = if ((try fields.peek()).kind() == .list) try fill.nextNonceKeys(fields) else null;
    const nonce = if (nonce_keys != null) try fields.nextInt(u64) else try fields.nextInt(u256);
    const sender = Address.fromBytes((try fields.nextBytesExact(20))[0..20].*);
    const frame_list = try fill.nextFrames(fields);
    const signatures = try fill.nextSignatures(fields);
    var fees = try fields.nextList();
    const max_fee = try fees.nextInt(u256);
    const max_priority_fee_per_gas = try fees.nextInt(u256);
    try fees.expectDone();
    const blob_hashes = try fill.nextHashList(fields);
    try fields.expectDone();

    return .{
        .kind = .frame,
        .sender = sender,
        .chain_id = chain_id,
        .nonce = nonce,
        .gas_limit = 0,
        .max_priority_fee_per_gas = max_priority_fee_per_gas,
        .blob_hashes = blob_hashes,
        .frames = frame_list,
        .signatures = signatures,
        .max_fee = max_fee,
        .nonce_keys = nonce_keys,
    };
}

fn nextTo(fields: *rlp.Cursor) Error!?Address {
    const bytes = try fields.nextBytes();
    return switch (bytes.len) {
        0 => null,
        20 => Address.fromBytes(bytes[0..20].*),
        else => error.InvalidTransactionFormat,
    };
}

fn nextOptionalBytes(fields: *rlp.Cursor, comptime len: usize) Error!?[len]u8 {
    const bytes = try fields.nextBytes();
    return switch (bytes.len) {
        0 => null,
        len => bytes[0..len].*,
        else => error.InvalidTransactionFormat,
    };
}

const ParsedAuthorizationList = struct {
    entries: []const transaction.RecoveredAuthorization,
    count: usize,
};

const Fill = struct {
    storage: *Storage,
    access_entries: usize = 0,
    storage_keys: usize = 0,
    blob_hashes: usize = 0,
    authorizations: usize = 0,
    frames: usize = 0,
    signatures: usize = 0,
    nonce_keys: usize = 0,

    fn init(storage: *Storage) Fill {
        return .{ .storage = storage };
    }

    fn expectDone(self: Fill) Error!void {
        if (self.access_entries != self.storage.access_entries.len or
            self.storage_keys != self.storage.storage_keys.len or
            self.blob_hashes != self.storage.blob_hashes.len or
            self.frames != self.storage.frames.len or
            self.signatures != self.storage.signatures.len or
            self.nonce_keys != self.storage.nonce_keys.len)
            return error.InvalidTransactionFormat;
        if (self.authorizations > self.storage.authorizations.len)
            return error.InvalidTransactionFormat;
    }

    fn nextAccessList(self: *Fill, fields: *rlp.Cursor) Error![]const transaction.AccessListEntry {
        var list = try fields.nextList();
        const entries_start = self.access_entries;
        while (!list.isDone()) {
            if (self.access_entries >= self.storage.access_entries.len)
                return error.InvalidTransactionFormat;
            var entry = try list.nextList();
            const entry_address = Address.fromBytes((try entry.nextBytesExact(20))[0..20].*);
            var keys_cursor = try entry.nextList();
            const keys_start = self.storage_keys;
            while (!keys_cursor.isDone()) {
                if (self.storage_keys >= self.storage.storage_keys.len)
                    return error.InvalidTransactionFormat;
                self.storage.storage_keys[self.storage_keys] = readWord(try keys_cursor.nextBytesExact(32));
                self.storage_keys += 1;
            }
            try keys_cursor.expectDone();
            try entry.expectDone();
            self.storage.access_entries[self.access_entries] = .{
                .address = entry_address,
                .storage_keys = self.storage.storage_keys[keys_start..self.storage_keys],
            };
            self.access_entries += 1;
        }
        try list.expectDone();
        return self.storage.access_entries[entries_start..self.access_entries];
    }

    fn nextHashList(self: *Fill, fields: *rlp.Cursor) Error![]const u256 {
        var list = try fields.nextList();
        const start = self.blob_hashes;
        while (!list.isDone()) {
            if (self.blob_hashes >= self.storage.blob_hashes.len)
                return error.InvalidTransactionFormat;
            self.storage.blob_hashes[self.blob_hashes] = readWord(try list.nextBytesExact(32));
            self.blob_hashes += 1;
        }
        try list.expectDone();
        return self.storage.blob_hashes[start..self.blob_hashes];
    }

    fn nextNonceKeys(self: *Fill, fields: *rlp.Cursor) Error![]const u256 {
        var list = try fields.nextList();
        const start = self.nonce_keys;
        while (!list.isDone()) {
            if (self.nonce_keys >= self.storage.nonce_keys.len) return error.InvalidTransactionFormat;
            self.storage.nonce_keys[self.nonce_keys] = try list.nextInt(u256);
            self.nonce_keys += 1;
        }
        try list.expectDone();
        return self.storage.nonce_keys[start..self.nonce_keys];
    }

    fn nextFrames(self: *Fill, fields: *rlp.Cursor) Error![]const frames.Frame {
        var list = try fields.nextList();
        const start = self.frames;
        while (!list.isDone()) {
            if (self.frames >= self.storage.frames.len) return error.InvalidTransactionFormat;
            var item = try list.nextList();
            const mode = try item.nextInt(u8);
            const flags = try item.nextInt(u8);
            const target = try nextOptionalBytes(&item, Address.len);
            var limits = try item.nextList();
            const execution = try limits.nextInt(u64);
            const state = try limits.nextInt(u64);
            try limits.expectDone();
            const value = try item.nextInt(u256);
            const data = try item.nextBytes();
            try item.expectDone();
            self.storage.frames[self.frames] = .{
                .mode = @fromBackingInt(@intCast(mode)),
                .flags = @bitCast(flags),
                .target = if (target) |bytes| Address.fromBytes(bytes) else null,
                .limits = .{ .execution = execution, .state = state },
                .value = value,
                .data = data,
            };
            self.frames += 1;
        }
        try list.expectDone();
        return self.storage.frames[start..self.frames];
    }

    fn nextSignatures(self: *Fill, fields: *rlp.Cursor) Error![]const frames.Signature {
        var list = try fields.nextList();
        const start = self.signatures;
        while (!list.isDone()) {
            if (self.signatures >= self.storage.signatures.len) return error.InvalidTransactionFormat;
            var item = try list.nextList();
            const scheme = try item.nextInt(u8);
            const signer = try nextOptionalBytes(&item, Address.len);
            const msg = try nextOptionalBytes(&item, 32);
            const signature = try item.nextBytes();
            try item.expectDone();
            self.storage.signatures[self.signatures] = .{
                .scheme = @fromBackingInt(@intCast(scheme)),
                .signer = if (signer) |bytes| Address.fromBytes(bytes) else null,
                .msg = msg,
                .signature = signature,
            };
            self.signatures += 1;
        }
        try list.expectDone();
        return self.storage.signatures[start..self.signatures];
    }

    // The guest pays a full secp recovery for tuples it will discard. Count raw
    // tuples in the first pass, but recover only once while filling.
    fn nextAuthorizationList(self: *Fill, fields: *rlp.Cursor) Error!ParsedAuthorizationList {
        var list = try fields.nextList();
        const start = self.authorizations;
        var count: usize = 0;
        while (!list.isDone()) {
            count = try std.math.add(usize, count, 1);
            var tuple = try list.nextList();
            const chain_id = try tuple.nextInt(u256);
            const target = Address.fromBytes((try tuple.nextBytesExact(20))[0..20].*);
            const nonce = try tuple.nextInt(u64);
            const y_parity = try tuple.nextInt(u8);
            const r = try tuple.nextInt(u256);
            const s = try tuple.nextInt(u256);
            try tuple.expectDone();
            const signer = transaction_signing.recoverAuthorizationSigner(
                chain_id,
                target,
                nonce,
                y_parity,
                r,
                s,
            ) catch |err| switch (err) {
                error.InvalidSignature => continue,
                else => return err,
            };
            if (self.authorizations >= self.storage.authorizations.len)
                return error.InvalidTransactionFormat;
            self.storage.authorizations[self.authorizations] = .{
                .chain_id = chain_id,
                .target = target,
                .signer = signer,
                .nonce = nonce,
            };
            self.authorizations += 1;
        }
        try list.expectDone();
        return .{
            .entries = self.storage.authorizations[start..self.authorizations],
            .count = count,
        };
    }
};

fn inspectRaw(bytes: []const u8) Error!Counts {
    const envelope = try transaction_envelope.decodeEnvelope(bytes);
    return switch (envelope) {
        .legacy => .{},
        .typed => |typed| inspectTyped(typed),
    };
}

fn inspectTyped(typed: transaction_envelope.TypedEnvelope) Error!Counts {
    if (typed.type_id == type_id.frame) return inspectFrame(typed.payload);
    const field_count: usize = switch (typed.type_id) {
        0x01 => 11,
        0x02 => 12,
        0x03 => 14,
        transaction_envelope.set_code_transaction_type => 13,
        else => return error.UnsupportedTransactionType,
    };
    var cursor = rlp.Cursor.init(typed.payload);
    var fields = try cursor.nextList();
    try cursor.expectDone();
    var counts: Counts = .{};
    for (0..field_count) |index| {
        const item = try fields.next();
        if (index == 7 and typed.type_id == 0x01 or
            index == 8 and typed.type_id != 0x01)
        {
            const access = try inspectAccessList(item);
            counts.access_entries = access.access_entries;
            counts.storage_keys = access.storage_keys;
        } else if (typed.type_id == 0x03 and index == 10) {
            counts.blob_hashes = try inspectFixedList(item, 32);
        } else if (typed.type_id == transaction_envelope.set_code_transaction_type and index == 9) {
            counts.authorizations = try inspectLists(item);
        }
    }
    try fields.expectDone();
    return counts;
}

const max_frame_items = std.math.maxInt(u8);

fn inspectFrame(payload: []const u8) Error!Counts {
    var cursor = rlp.Cursor.init(payload);
    var fields = try cursor.nextList();
    try cursor.expectDone();
    var counts: Counts = .{};
    _ = try fields.next(); // chain_id
    const nonce = try fields.next();
    if (nonce.kind() == .list) {
        var keys = try nonce.listCursor();
        while (!keys.isDone()) {
            _ = try keys.next();
            counts.nonce_keys = try std.math.add(usize, counts.nonce_keys, 1);
        }
        _ = try fields.next(); // nonce_seq
    }
    _ = try fields.next(); // sender
    // The decoder sizes its storage from these counts before any fork check,
    // so each item must have its full field list: an empty item would reserve
    // a decoded frame or signature for one input byte. No frame spec admits
    // more than `maxInt(u8)` frames or keys (`Params.max_frames`,
    // `KeyedNonces.max_keys`), so larger counts are rejected here too.
    counts.frames = try inspectShapedLists(try fields.next(), 6, 3);
    counts.signatures = try inspectShapedLists(try fields.next(), 4, null);
    if (counts.frames > max_frame_items or counts.nonce_keys > max_frame_items)
        return error.InvalidTransactionFormat;
    _ = try fields.next(); // fees
    counts.blob_hashes = try inspectFixedList(try fields.next(), 32);
    try fields.expectDone();
    return counts;
}

fn inspectAccessList(item: rlp.Item) Error!Counts {
    var list = try item.listCursor();
    var counts: Counts = .{};
    while (!list.isDone()) {
        var entry = try list.nextList();
        _ = try entry.nextBytesExact(20);
        var keys = try entry.nextList();
        while (!keys.isDone()) {
            _ = try keys.nextBytesExact(32);
            counts.storage_keys = try std.math.add(usize, counts.storage_keys, 1);
        }
        try keys.expectDone();
        try entry.expectDone();
        counts.access_entries = try std.math.add(usize, counts.access_entries, 1);
    }
    try list.expectDone();
    return counts;
}

fn inspectFixedList(item: rlp.Item, len: usize) Error!usize {
    var list = try item.listCursor();
    var count: usize = 0;
    while (!list.isDone()) {
        _ = try list.nextBytesExact(len);
        count = try std.math.add(usize, count, 1);
    }
    try list.expectDone();
    return count;
}

fn inspectLists(item: rlp.Item) Error!usize {
    var list = try item.listCursor();
    var count: usize = 0;
    while (!list.isDone()) {
        _ = try list.nextList();
        count = try std.math.add(usize, count, 1);
    }
    try list.expectDone();
    return count;
}

/// Count a list of lists that each hold exactly `field_count` items, the one
/// at `pair_index` (if any) itself a two-item list.
fn inspectShapedLists(item: rlp.Item, field_count: usize, pair_index: ?usize) Error!usize {
    var list = try item.listCursor();
    var count: usize = 0;
    while (!list.isDone()) {
        var entry = try list.nextList();
        for (0..field_count) |index| {
            const field = try entry.next();
            if (pair_index == index) {
                var pair = try field.listCursor();
                for (0..2) |_| _ = try pair.next();
                try pair.expectDone();
            }
        }
        try entry.expectDone();
        count = try std.math.add(usize, count, 1);
    }
    try list.expectDone();
    return count;
}

fn readWord(bytes: []const u8) u256 {
    return uint256.fromBytes32(bytes[0..32]);
}

test "raw stateless tx decoder parses EIP-155 legacy transaction" {
    const hex = "f86c098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a76400008025a028ef61340bd939bc2195fe537567866003e1a15d3c71ff63e1590620aa636276a067cbe9d8997f761aecb703304b3800ccf555c9f3dc64214b297fb1966a3b6d83";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);

    var decoded = try decodeRaw(std.testing.allocator, &bytes);
    defer decoded.deinit(std.testing.allocator);
    const tx = decoded.tx;
    try std.testing.expectEqual(transaction.TxKind.legacy, tx.kind);
    try std.testing.expectEqual(@as(u256, 9), tx.nonce.?);
    try std.testing.expectEqual(@as(u64, 21_000), tx.gas_limit);
    try std.testing.expectEqual(@as(u256, 20_000_000_000), tx.gas_price);
    try std.testing.expectEqual(@as(u256, 1_000_000_000_000_000_000), tx.value);
}

test "raw stateless tx decoder preserves oversized nonce for validation" {
    const hex = "f86a890100000000000000000a840100000094c0f6dc9e5836f54caadbf59cc69346c508e1992b80801ba0cd04d88708bbad530786430987e9667cba97f605f4819110969e251ef1eeb93aa040f1a49cc61090cefdfdea2f53a8db89c229fad178f469a86dcebefe63e56fbc";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);

    var decoded = try decodeRaw(std.testing.allocator, &bytes);
    defer decoded.deinit(std.testing.allocator);
    const tx = decoded.tx;
    try std.testing.expectEqual(@as(u256, 1) << 64, tx.nonce.?);
}

test "raw authorization decoding bounds parity before skipping invalid signatures" {
    const allocator = std.testing.allocator;
    for ([_]u256{ 0, 1, 2, 255, 256, @as(u256, 1) << 255 }) |parity| {
        var tuple_fields = rlp.Writer.alloc(allocator);
        defer tuple_fields.deinit();
        var tuple = rlp.Writer.alloc(allocator);
        defer tuple.deinit();
        var list = rlp.Writer.alloc(allocator);
        defer list.deinit();

        try tuple_fields.int(u8, 1);
        try tuple_fields.bytes(&(@as([20]u8, @splat(0x11))));
        try tuple_fields.int(u64, 0);
        try tuple_fields.int(u256, parity);
        try tuple_fields.int(u8, 0);
        try tuple_fields.int(u8, 1);
        try tuple.listPayload(tuple_fields.written());
        try list.listPayload(tuple.written());

        var storage = try Storage.init(allocator, 0, .{ .authorizations = 1 });
        defer storage.deinit(allocator);
        var fill = Fill.init(&storage);
        var cursor = rlp.Cursor.init(list.written());
        if (parity > std.math.maxInt(u8)) {
            try std.testing.expectError(error.IntTooLarge, fill.nextAuthorizationList(&cursor));
            continue;
        }
        const parsed = try fill.nextAuthorizationList(&cursor);
        try cursor.expectDone();

        try std.testing.expectEqual(@as(usize, 1), parsed.count);
        try std.testing.expectEqual(@as(usize, 0), parsed.entries.len);
    }
}

test "raw stateless tx decoder releases flat nested storage" {
    const encoded = try dynamicFeeTransactionForTest(std.testing.allocator, false);
    defer std.testing.allocator.free(encoded);

    var backing: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    const prefix = try fixed.allocator().alloc(u8, 1);
    var decoded = try decodeRawAssumeSender(fixed.allocator(), encoded, Address.zero);

    try std.testing.expectEqual(@as(usize, 1), decoded.tx.access_list.len);
    try std.testing.expectEqual(@as(usize, 1), decoded.tx.access_list[0].storage_keys.len);
    try std.testing.expect(fixed.end_index > prefix.len);
    decoded.deinit(fixed.allocator());
    try std.testing.expectEqual(prefix.len, fixed.end_index);
    fixed.allocator().free(prefix);
    try std.testing.expectEqual(@as(usize, 0), fixed.end_index);
}

test "raw stateless tx decoder rolls back nested storage after fill error" {
    const encoded = try dynamicFeeTransactionForTest(std.testing.allocator, true);
    defer std.testing.allocator.free(encoded);

    var backing: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    const prefix = try fixed.allocator().alloc(u8, 1);
    try std.testing.expectError(
        error.NonCanonicalInteger,
        decodeRawAssumeSender(fixed.allocator(), encoded, Address.zero),
    );
    try std.testing.expectEqual(prefix.len, fixed.end_index);
    fixed.allocator().free(prefix);
    try std.testing.expectEqual(@as(usize, 0), fixed.end_index);
}

test "raw stateless tx batch rolls back after a later transaction fails" {
    const valid = try dynamicFeeTransactionForTest(std.testing.allocator, false);
    defer std.testing.allocator.free(valid);
    const malformed = try dynamicFeeTransactionForTest(std.testing.allocator, true);
    defer std.testing.allocator.free(malformed);
    const raw_transactions = [_][]const u8{ valid, malformed };

    var backing: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    const prefix = try fixed.allocator().alloc(u8, 1);
    try std.testing.expectError(
        error.NonCanonicalInteger,
        decodeRawBatchWith(fixed.allocator(), &raw_transactions, AssumeSender{}),
    );
    try std.testing.expectEqual(prefix.len, fixed.end_index);
    fixed.allocator().free(prefix);
    try std.testing.expectEqual(@as(usize, 0), fixed.end_index);
}

test "raw stateless tx batch cleans every allocation failure" {
    const encoded = try dynamicFeeTransactionForTest(std.testing.allocator, false);
    defer std.testing.allocator.free(encoded);
    const raw_transactions = [_][]const u8{encoded};

    const Harness = struct {
        fn run(allocator: std.mem.Allocator, raws: []const []const u8) !void {
            var decoded = try decodeRawBatchWith(allocator, raws, AssumeSender{});
            defer decoded.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 1), decoded.transactions[0].tx.access_list.len);
        }
    };
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        Harness.run,
        .{&raw_transactions},
    );
}

const AssumeSender = struct {
    pub fn resolve(
        _: AssumeSender,
        _: std.mem.Allocator,
        _: usize,
        _: []const u8,
    ) Error!Address {
        return Address.zero;
    }
};

fn dynamicFeeTransactionForTest(allocator: std.mem.Allocator, malformed_y_parity: bool) ![]u8 {
    var storage_keys = rlp.Writer.alloc(allocator);
    defer storage_keys.deinit();
    try storage_keys.bytes(&(@as([32]u8, @splat(0x22))));

    var access_entry = rlp.Writer.alloc(allocator);
    defer access_entry.deinit();
    try access_entry.bytes(&(@as([20]u8, @splat(0x11))));
    try access_entry.listPayload(storage_keys.written());

    var access_list = rlp.Writer.alloc(allocator);
    defer access_list.deinit();
    try access_list.listPayload(access_entry.written());

    var fields = rlp.Writer.alloc(allocator);
    defer fields.deinit();
    try fields.int(u8, 1); // chain id
    try fields.int(u8, 0); // nonce
    try fields.int(u8, 1); // max priority fee
    try fields.int(u8, 2); // max fee
    try fields.int(u64, 21_000);
    try fields.bytes(&(@as([20]u8, @splat(0x33))));
    try fields.int(u8, 0); // value
    try fields.bytes(&.{}); // input
    try fields.listPayload(access_list.written());
    if (malformed_y_parity)
        try fields.bytes(&.{0})
    else
        try fields.int(u8, 0);
    try fields.int(u8, 1);
    try fields.int(u8, 1);

    var payload = rlp.Writer.alloc(allocator);
    defer payload.deinit();
    try payload.listPayload(fields.written());

    const out = try allocator.alloc(u8, payload.written().len + 1);
    out[0] = 0x02;
    @memcpy(out[1..], payload.written());
    return out;
}

test "raw decoder bounds frame envelope counts before sizing storage" {
    const envelope = struct {
        /// A type-6 envelope whose nonce key list holds `key_count` zero keys and
        /// whose frame and signature lists are empty.
        fn frameEnvelopeWithKeys(allocator: std.mem.Allocator, key_count: usize) ![]u8 {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(allocator);
            try body.append(allocator, 0x01); // chain_id
            try appendListPrefix(allocator, &body, key_count);
            try body.appendNTimes(allocator, 0x80, key_count); // nonce_keys
            try body.append(allocator, 0x80); // nonce_seq
            try body.append(allocator, 0x94);
            try body.appendNTimes(allocator, 0, Address.len); // sender
            try body.appendSlice(allocator, &.{ 0xc0, 0xc0, 0xc2, 0x80, 0x80, 0xc0 }); // frames, signatures, fees, blobs

            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.append(allocator, type_id.frame);
            try appendListPrefix(allocator, &out, body.items.len);
            try out.appendSlice(allocator, body.items);
            return out.toOwnedSlice(allocator);
        }

        fn appendListPrefix(allocator: std.mem.Allocator, out: *std.ArrayList(u8), len: usize) !void {
            if (len < 56) return out.append(allocator, @intCast(0xc0 + len));
            const len_bytes: u8 = if (len <= 0xff) 1 else 2;
            try out.append(allocator, 0xf7 + len_bytes);
            if (len_bytes == 2) try out.append(allocator, @intCast(len >> 8));
            try out.append(allocator, @truncate(len));
        }
    };
    const allocator = std.testing.allocator;
    const at_limit = try envelope.frameEnvelopeWithKeys(allocator, std.math.maxInt(u8));
    defer allocator.free(at_limit);
    var decoded = try decodeRaw(allocator, at_limit);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(u8)), decoded.tx.nonce_keys.?.len);

    const above_limit = try envelope.frameEnvelopeWithKeys(allocator, std.math.maxInt(u8) + 1);
    defer allocator.free(above_limit);
    try std.testing.expectError(error.InvalidTransactionFormat, decodeRaw(allocator, above_limit));

    // rlp([chain_id, [], seq, sender, frames, signatures, fees, []]) with one
    // empty item in the frame or signature list. Filling rejects it too, so
    // the sizing pass is checked directly: it must not count it.
    var empty_item: [32]u8 = undefined;
    @memcpy(empty_item[0..4], &[_]u8{ 0xdf, 0x01, 0xc0, 0x80 });
    empty_item[4] = 0x94;
    @memset(empty_item[5..25], 0);
    for ([_][4]u8{ .{ 0xc1, 0xc0, 0xc0, 0xc2 }, .{ 0xc0, 0xc1, 0xc0, 0xc2 } }) |lists| {
        @memcpy(empty_item[25..29], &lists);
        @memcpy(empty_item[29..32], &[_]u8{ 0x80, 0x80, 0xc0 });
        try std.testing.expect(std.meta.isError(inspectFrame(&empty_item)));
    }
    // The same envelope with empty frame and signature lists is well formed.
    empty_item[0] = 0xde;
    @memcpy(empty_item[25..31], &[_]u8{ 0xc0, 0xc0, 0xc2, 0x80, 0x80, 0xc0 });
    try std.testing.expectEqual(@as(usize, 0), (try inspectFrame(empty_item[0..31])).frames);
}
