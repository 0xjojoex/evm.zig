//! Read-only canonical state provider supplied by an Ethereum client.
//!
//! Implementations should read from the client's database/trie/cache.
//! Speculative writes belong to the execution state (`WorldState`).

const std = @import("std");

const Address = @import("../address.zig").Address;
const crypto = @import("../crypto.zig");
const Account = @import("./Account.zig");

const Reader = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const VTable = struct {
    loadAccount: *const fn (ptr: *anyopaque, address: Address) anyerror!?Account,
    /// Returns bytes whose hash is `code_hash`. The reader owns the slice.
    loadCode: *const fn (ptr: *anyopaque, code_hash: [32]u8) anyerror![]const u8,
    /// Whether `loadCode` already guarantees that its bytes hash to
    /// `code_hash`. When set, `Reader.loadCode` skips its own hash check, and
    /// the bytes flow into `state.CodeView`s that prepared-code backends trust
    /// without hashing: safe builds assert the hash, unsafe builds assume it.
    loadCodeValidatesHash: bool = false,
    getStorage: *const fn (ptr: *anyopaque, address: Address, key: u256) anyerror!u256,
};

pub fn loadAccount(self: Reader, address: Address) !?Account {
    return self.vtable.loadAccount(self.ptr, address);
}

pub fn loadCode(self: Reader, code_hash: [32]u8) ![]const u8 {
    const code = try self.vtable.loadCode(self.ptr, code_hash);
    if (!self.vtable.loadCodeValidatesHash) {
        if (!crypto.digestEql(crypto.keccak256(code), code_hash)) return error.CodeHashMismatch;
    } else if (std.debug.runtime_safety) {
        std.debug.assert(crypto.digestEql(crypto.keccak256(code), code_hash));
    }
    return code;
}

pub fn getStorage(self: Reader, address: Address, key: u256) !u256 {
    return self.vtable.getStorage(self.ptr, address, key);
}

pub fn empty() Reader {
    return .{ .ptr = &empty_context, .vtable = &empty_vtable };
}

var empty_context: u8 = 0;

const empty_vtable = VTable{
    .loadAccount = emptyLoadAccount,
    .loadCode = emptyLoadCode,
    .getStorage = emptyGetStorage,
};

fn emptyLoadAccount(ptr: *anyopaque, address: Address) !?Account {
    _ = ptr;
    _ = address;
    return null;
}

fn emptyLoadCode(ptr: *anyopaque, code_hash: [32]u8) ![]const u8 {
    _ = ptr;
    if (std.mem.eql(u8, &code_hash, &crypto.keccak256_empty)) return &.{};
    return error.CodeUnavailable;
}

fn emptyGetStorage(ptr: *anyopaque, address: Address, key: u256) !u256 {
    _ = ptr;
    _ = address;
    _ = key;
    return 0;
}

test "empty state reader returns empty state" {
    const reader = Reader.empty();
    try std.testing.expectEqual(@as(?Account, null), try reader.loadAccount(.addr(1)));
    try std.testing.expectEqualSlices(u8, &.{}, try reader.loadCode(crypto.keccak256_empty));
    try std.testing.expectEqual(@as(u256, 0), try reader.getStorage(.addr(1), 1));
}
