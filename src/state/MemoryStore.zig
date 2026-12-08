//! In-memory state store for tests, demos, fixtures, and lightweight embeds.
//!
//! `reader()` exposes the read-only `StateReader` adapter. `committer()` applies
//! a detached `StateDelta` back into this canonical memory store, and
//! `rootProvider()` derives its post-state root without applying it.
//!
//! It is not the execution state: speculative writes, checkpoints, reverts,
//! logs, warmth, and the journal live in `OpenState`.

const std = @import("std");

const evmz = @import("../evm.zig");
const Account = @import("./Account.zig");
const MemoryAccount = @import("./MemoryAccount.zig");
const Committer = @import("./Committer.zig");
const RootProvider = @import("./RootProvider.zig");
const StateDelta = @import("./StateDelta.zig");
const OpenState = @import("../state.zig").OpenState;
const StateReader = @import("./Reader.zig");
const ConcurrentReader = @import("./ConcurrentReader.zig");
const trie = @import("../eth/trie.zig");
const sparse_hash_map = @import("./sparse_hash_map.zig");

const Address = evmz.Address;
const ChangesView = StateDelta.View;

/// Whether a stored account holding no state at all reaches the state root.
///
/// This is the encoding half of the same fork boundary as
/// `Spec.retains_empty_accounts`, which is the execution half: this decides
/// what a root commits to, that decides what a read can see. Both are needed,
/// because a store keeps whatever was seeded into it whether or not execution
/// can observe it.
///
/// The predicate is `trie.Account.hasNoState`, not EIP-161 emptiness, so a
/// storage-only account is committed under either policy.
pub const EmptyAccountPolicy = enum {
    /// Spurious Dragon onward. EIP-161 removed the empty account and EIP-7523
    /// retires the concept, so it owns no leaf.
    omit,
    /// Pre-Spurious-Dragon, where an empty account is a real state entry.
    include,
};

pub const StateRootOptions = struct {
    empty_accounts: EmptyAccountPolicy = .omit,
};
const addr = evmz.addr;

const MemoryStore = @This();

allocator: std.mem.Allocator,
accounts: sparse_hash_map.WithContext(Address, MemoryAccount, Address.HashContext),
/// Code by hash. Every key is the keccak of its value: only `putCode` inserts,
/// after its callers check the hash, and `reader()` relies on it.
codes: sparse_hash_map.Auto([32]u8, []u8),

pub fn init(allocator: std.mem.Allocator) MemoryStore {
    return .{
        .allocator = allocator,
        .accounts = sparse_hash_map.WithContext(Address, MemoryAccount, Address.HashContext).init(allocator),
        .codes = sparse_hash_map.Auto([32]u8, []u8).init(allocator),
    };
}

pub fn deinit(self: *MemoryStore) void {
    self.clearAccounts();
    self.accounts.deinit();
    self.codes.deinit();
}

pub fn reader(self: *MemoryStore) StateReader {
    return .{
        .ptr = self,
        .vtable = &.{
            .loadAccount = loadAccount,
            .loadCode = loadCode,
            // Every code-table entry is hash-checked on insertion, and the
            // account-scan fallback checks the bytes it returns.
            .loadCodeValidatesHash = true,
            .getStorage = getStorage,
        },
    };
}

/// Borrow a read-concurrent view of this store.
///
/// The caller must not mutate or deinitialize the store until every copied
/// reader handle has finished. Reader methods themselves do not populate
/// caches, so overlapping calls only inspect stable map and account storage.
pub fn concurrentReader(self: *MemoryStore) ConcurrentReader {
    return .initAssumeSafe(self.reader());
}

pub fn committer(self: *MemoryStore) Committer {
    return .{ .ptr = self, .vtable = &.{
        .commit = commit,
    } };
}

pub fn rootProvider(self: *MemoryStore) RootProvider {
    return .{ .ptr = self, .vtable = &.{
        .afterChanges = rootAfterChanges,
    } };
}

pub fn getAccount(self: *MemoryStore, address: Address) ?*MemoryAccount {
    return self.accounts.getPtr(address);
}

pub fn getOrCreateAccount(self: *MemoryStore, address: Address) !*MemoryAccount {
    if (!self.accounts.contains(address)) {
        try self.accounts.put(address, MemoryAccount.init(self.allocator));
    }
    return self.accounts.getPtr(address).?;
}

/// Remove one materialized account and release its owned storage and code bytes.
pub fn removeAccount(self: *MemoryStore, address: Address) bool {
    const removed = self.accounts.fetchRemove(address) orelse return false;
    var account = removed.value;
    account.deinit();
    return true;
}

/// Copy an account into the in-memory pre-state using the store allocator.
pub fn putAccount(self: *MemoryStore, address: Address, account: *const MemoryAccount) !void {
    // `code` and `account.code_hash` are both public, so a caller can hand over
    // a pair that disagrees. Re-derive rather than trust it.
    const code_hash = account.account.code_hash;
    if (!std.mem.eql(u8, &evmz.crypto.keccak256(account.code), &code_hash)) return error.CodeHashMismatch;

    var owned = try account.clone(self.allocator);
    errdefer owned.deinit();

    if (!self.accounts.contains(address)) try self.accounts.ensureUnusedCapacity(1);
    if (owned.code.len != 0) try self.putCode(code_hash, owned.code);

    if (self.accounts.getPtr(address)) |existing| {
        var old = existing.*;
        existing.* = owned;
        owned = MemoryAccount.init(self.allocator);
        old.deinit();
        return;
    }
    self.accounts.putAssumeCapacity(address, owned);
    owned = MemoryAccount.init(self.allocator);
}

fn clearCodes(self: *MemoryStore) void {
    var code_it = self.codes.valueIterator();
    while (code_it.next()) |code| self.allocator.free(code.*);
    self.codes.clearRetainingCapacity();
}

fn putCode(self: *MemoryStore, hash: [32]u8, code: []const u8) !void {
    if (self.codes.contains(hash)) return;
    const owned = try self.allocator.dupe(u8, code);
    errdefer self.allocator.free(owned);
    try self.codes.put(hash, owned);
}

pub fn clearAccounts(self: *MemoryStore) void {
    var account_it = self.accounts.valueIterator();
    while (account_it.next()) |account| {
        account.deinit();
    }
    self.accounts.clearRetainingCapacity();
    self.clearCodes();
}

pub fn clone(self: *MemoryStore, allocator: std.mem.Allocator) !MemoryStore {
    var result = MemoryStore.init(allocator);
    errdefer result.deinit();

    var account_it = self.accounts.iterator();
    while (account_it.next()) |entry| {
        try result.putAccount(entry.key_ptr.*, entry.value_ptr);
    }

    var code_it = self.codes.iterator();
    while (code_it.next()) |entry| try result.putCode(entry.key_ptr.*, entry.value_ptr.*);

    return result;
}

pub fn stateRoot(self: *MemoryStore, allocator: std.mem.Allocator) ![32]u8 {
    return self.stateRootWithOptions(allocator, .{});
}

pub fn stateRootWithOptions(self: *MemoryStore, allocator: std.mem.Allocator, options: StateRootOptions) ![32]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var pairs: std.ArrayList(trie.Pair) = .empty;
    defer pairs.deinit(scratch);

    var account_it = self.accounts.iterator();
    while (account_it.next()) |entry| {
        const storage_root = try accountStorageRoot(scratch, entry.value_ptr);
        const account = trie.Account{
            .nonce = entry.value_ptr.account.nonce,
            .balance = entry.value_ptr.account.balance,
            .storage_root = storage_root,
            .code_hash = entry.value_ptr.account.code_hash,
        };
        if (options.empty_accounts == .omit and account.hasNoState()) continue;

        const key = try scratch.alloc(u8, 32);
        const hashed_key = trie.hashedAddressKey(entry.key_ptr.*);
        @memcpy(key, &hashed_key);

        try pairs.append(scratch, .{
            .key = key,
            .value = try trie.accountValueFrom(scratch, account),
        });
    }

    return try trie.root(allocator, pairs.items);
}

pub fn stateRootAfterChanges(self: *MemoryStore, allocator: std.mem.Allocator, changes: ChangesView) ![32]u8 {
    return self.stateRootAfterChangesWithOptions(allocator, changes, .{});
}

pub fn stateRootAfterChangesWithOptions(
    self: *MemoryStore,
    allocator: std.mem.Allocator,
    changes: ChangesView,
    options: StateRootOptions,
) ![32]u8 {
    var next = try self.clone(allocator);
    defer next.deinit();

    try next.applyChangesInPlace(changes);
    return try next.stateRootWithOptions(allocator, options);
}

pub fn applyChanges(self: *MemoryStore, changes: ChangesView) !void {
    var next = try self.clone(self.allocator);
    errdefer next.deinit();
    try next.applyChangesInPlace(changes);

    std.mem.swap(MemoryStore, self, &next);
    next.deinit();
}

fn applyChangesInPlace(self: *MemoryStore, changes: ChangesView) !void {
    var account_index: u32 = 0;
    while (account_index < changes.accounts.len()) : (account_index += 1) {
        const change = changes.accounts.at(account_index);
        const account_value = change.account orelse continue;
        if (changes.introducedCode(account_value.code_hash)) |code| {
            if (!std.mem.eql(u8, &evmz.crypto.keccak256(code.bytes), &code.code_hash)) {
                return error.CodeHashMismatch;
            }
            try self.putCode(code.code_hash, code.bytes);
        }
    }

    account_index = 0;
    while (account_index < changes.accounts.len()) : (account_index += 1) {
        const change = changes.accounts.at(account_index);
        if (change.account != null) continue;
        if (self.accounts.fetchRemove(change.address)) |removed| {
            var account = removed.value;
            account.deinit();
        }
    }

    account_index = 0;
    while (account_index < changes.accounts.len()) : (account_index += 1) {
        const change = changes.accounts.at(account_index);
        const update = change.account orelse continue;
        const account = try self.getOrCreateAccount(change.address);
        const previous_code_hash = account.account.code_hash;
        account.account.nonce = update.nonce;
        account.account.balance = update.balance;
        if (!std.mem.eql(u8, &previous_code_hash, &update.code_hash)) {
            const code = if (std.mem.eql(u8, &update.code_hash, &evmz.crypto.keccak256_empty))
                &.{}
            else
                try self.codeForHash(update.code_hash);
            // `setCode` re-derives the hash, which must land on `update`'s.
            try account.setCode(code);
            std.debug.assert(std.mem.eql(u8, &account.account.code_hash, &update.code_hash));
        }
    }

    var wipe_index: u32 = 0;
    while (wipe_index < changes.storage_wipes.len()) : (wipe_index += 1) {
        if (self.accounts.getPtr(changes.storage_wipes.at(wipe_index))) |account| {
            account.storage.clearRetainingCapacity();
        }
    }

    var storage_index: u32 = 0;
    while (storage_index < changes.storage_writes.len()) : (storage_index += 1) {
        const write = changes.storage_writes.at(storage_index);
        if (write.value == 0) {
            if (self.accounts.getPtr(write.address)) |account| {
                _ = account.storage.remove(write.key);
            }
        } else {
            const account = try self.getOrCreateAccount(write.address);
            try account.storage.put(write.key, write.value);
        }
    }
}

fn commit(ptr: *anyopaque, changes: ChangesView) !void {
    const self: *MemoryStore = @ptrCast(@alignCast(ptr));
    try self.applyChanges(changes);
}

fn rootAfterChanges(ptr: *anyopaque, allocator: std.mem.Allocator, changes: ChangesView) ![32]u8 {
    const self: *MemoryStore = @ptrCast(@alignCast(ptr));
    return self.stateRootAfterChanges(allocator, changes);
}

fn loadAccount(ptr: *anyopaque, address: Address) !?Account {
    const self: *MemoryStore = @ptrCast(@alignCast(ptr));
    const account = self.accounts.getPtr(address) orelse return null;
    return account.account;
}

fn loadCode(ptr: *anyopaque, hash: [32]u8) ![]const u8 {
    const self: *MemoryStore = @ptrCast(@alignCast(ptr));
    return self.codeForHash(hash);
}

fn codeForHash(self: *MemoryStore, hash: [32]u8) ![]const u8 {
    if (std.mem.eql(u8, &hash, &evmz.crypto.keccak256_empty)) return &.{};
    if (self.codes.get(hash)) |code| return code;

    var account_it = self.accounts.valueIterator();
    while (account_it.next()) |account| {
        if (!std.mem.eql(u8, &account.account.code_hash, &hash)) continue;
        if (!std.mem.eql(u8, &evmz.crypto.keccak256(account.code), &hash)) return error.CodeHashMismatch;
        return account.code;
    }
    return error.MissingCode;
}

fn getStorage(ptr: *anyopaque, address: Address, key: u256) !u256 {
    const self: *MemoryStore = @ptrCast(@alignCast(ptr));
    const account = self.accounts.getPtr(address) orelse return 0;
    return account.getStorage(key);
}

fn accountStorageRoot(allocator: std.mem.Allocator, account: *const MemoryAccount) ![32]u8 {
    var pairs: std.ArrayList(trie.Pair) = .empty;
    defer pairs.deinit(allocator);

    var storage = account.storage;
    var storage_it = storage.iterator();
    while (storage_it.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;

        const key = try allocator.alloc(u8, 32);
        const hashed_key = trie.hashedStorageKey(entry.key_ptr.*);
        @memcpy(key, &hashed_key);

        try pairs.append(allocator, .{
            .key = key,
            .value = try trie.storageValue(allocator, entry.value_ptr.*),
        });
    }

    return try trie.root(allocator, pairs.items);
}

test "memory store exposes state reader" {
    const address = addr(0xabc);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();

    var account = try memory.getOrCreateAccount(address);
    account.account.balance = 99;
    try account.setCode(&.{0x5f});
    try account.storage.put(7, 0xaa);

    const state_reader = memory.reader();
    try std.testing.expectEqual(@as(u256, 0xaa), try state_reader.getStorage(address, 7));

    const loaded = (try state_reader.loadAccount(address)).?;
    try std.testing.expectEqual(@as(u256, 99), loaded.balance);
    try std.testing.expectEqualSlices(u8, &.{0x5f}, try state_reader.loadCode(loaded.code_hash));
}

test "memory store computes full state root" {
    const address = addr(0x1234);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();

    var account = try memory.getOrCreateAccount(address);
    account.account.nonce = 7;
    account.account.balance = 99;
    try account.setCode(&.{ 0x60, 0x00 });
    try account.storage.put(1, 42);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const storage_key = trie.hashedStorageKey(1);
    const storage_value = try trie.storageValue(scratch, 42);
    const storage_root = try trie.root(scratch, &.{.{ .key = &storage_key, .value = storage_value }});
    const account_key = trie.hashedAddressKey(address);
    const account_value = try trie.accountValueFrom(scratch, .{
        .nonce = 7,
        .balance = 99,
        .storage_root = storage_root,
        .code_hash = evmz.crypto.keccak256(&.{ 0x60, 0x00 }),
    });
    const expected = try trie.root(scratch, &.{.{ .key = &account_key, .value = account_value }});
    const actual = try memory.stateRoot(std.testing.allocator);

    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "memory store state root retains an explicit empty account" {
    const address = addr(0x2345);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();

    _ = try memory.getOrCreateAccount(address);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const account_key = trie.hashedAddressKey(address);
    const account_value = try trie.accountValueFrom(scratch, .{});
    const expected = try trie.root(scratch, &.{.{ .key = &account_key, .value = account_value }});
    const default_root = try memory.stateRoot(std.testing.allocator);
    const actual = try memory.stateRootWithOptions(std.testing.allocator, .{ .empty_accounts = .include });

    try std.testing.expectEqualSlices(u8, &trie.empty_root_hash, &default_root);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "memory store copies a borrowed account" {
    const address = addr(0xdef);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const source = arena.allocator();
    var account = MemoryAccount.init(source);
    account.account.balance = 11;
    try account.setCode(&.{0x5f});
    try account.storage.put(1, 2);
    try memory.putAccount(address, &account);
    account.deinit();
    arena.deinit();

    const state_reader = memory.reader();
    const loaded = (try state_reader.loadAccount(address)).?;
    try std.testing.expectEqual(evmz.crypto.keccak256(&.{0x5f}), loaded.code_hash);
    try std.testing.expectEqualSlices(u8, &.{0x5f}, try state_reader.loadCode(loaded.code_hash));
    try std.testing.expectEqual(@as(u256, 2), try state_reader.getStorage(address, 1));
}

test "memory store rejects empty code with non-empty explicit hash" {
    const address = addr(0xbad);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();

    var account = MemoryAccount.init(std.testing.allocator);
    defer account.deinit();
    account.account.code_hash = @as([32]u8, @splat(0xaa));

    try std.testing.expectError(error.CodeHashMismatch, memory.putAccount(address, &account));
    try std.testing.expect(memory.getAccount(address) == null);
}

test "memory store reader rejects code under a stale account code hash" {
    const address = addr(0xbad);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();

    var account = try memory.getOrCreateAccount(address);
    try account.setCode(&.{0x5f});
    const stale_hash = evmz.crypto.keccak256(&.{0x00});
    account.account.code_hash = stale_hash;

    try std.testing.expectError(error.CodeHashMismatch, memory.reader().loadCode(stale_hash));
}

test "memory store exposes committer adapter" {
    const address = addr(0xc0de);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();

    var state = OpenState.init(std.testing.allocator, .init(std.testing.allocator, memory.reader()));
    defer state.deinit();
    defer if (state.transaction_active) {
        if (state.sessionActive()) state.closeSession();
        state.discardAttempt(state.lifetime.transaction);
    };
    const attempt = state.beginAttempt();
    state.openSession();
    _ = try state.setStorage(.fromAddress(address), 7, 99);
    state.closeSession();
    state.sealAttempt(attempt);

    var delta = try StateDelta.init(std.testing.allocator, state.pendingView().changes());
    defer delta.deinit();
    try memory.committer().commit(delta.view());

    try std.testing.expectEqual(@as(u256, 99), memory.getAccount(address).?.getStorage(7));
}

test "memory store consumes cumulative wipe then write from a detached delta" {
    const address = addr(0xc1ea);
    var memory = MemoryStore.init(std.testing.allocator);
    defer memory.deinit();
    const base = try memory.getOrCreateAccount(address);
    base.account.balance = 1;
    try base.storage.put(1, 11);
    try base.storage.put(2, 22);

    var state = OpenState.init(std.testing.allocator, .init(std.testing.allocator, memory.reader()));
    defer state.deinit();
    defer if (state.transaction_active) {
        if (state.sessionActive()) state.closeSession();
        state.discardAttempt(state.lifetime.transaction);
    };

    const wiped = state.beginAttempt();
    state.openSession();
    {
        const destruction = state.checkpoint();
        errdefer state.revertToCheckpoint(destruction);
        _ = try state.applySelfDestruct(.fromAddress(address), .fromAddress(address), .{
            .clear_balance = false,
            .mark_selfdestructed = true,
        }, false);
        state.commitCheckpoint(destruction);
    }
    try state.finalizeLifecycle(.{ .existing_account = .{
        .reset_account = true,
        .clear_storage = true,
    } });
    state.closeSession();
    state.sealAttempt(wiped);
    state.acceptAttempt(wiped);

    const rewritten = state.beginAttempt();
    state.openSession();
    _ = try state.setStorage(.fromAddress(address), 2, 33);
    state.closeSession();
    state.sealAttempt(rewritten);
    state.acceptAttempt(rewritten);

    var delta = try StateDelta.init(std.testing.allocator, state.acceptedView().changes());
    defer delta.deinit();
    const changes = delta.view();
    try std.testing.expectEqual(@as(u32, 1), changes.storage_wipes.len());
    try std.testing.expectEqual(@as(u32, 1), changes.storage_writes.len());
    try memory.applyChanges(changes);

    const committed = memory.getAccount(address).?;
    try std.testing.expectEqual(@as(u256, 0), committed.getStorage(1));
    try std.testing.expectEqual(@as(u256, 33), committed.getStorage(2));
}
