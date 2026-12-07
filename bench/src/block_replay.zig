//! Real mainnet block replay from a block plus its execution witness.
//!
//! A fixture (`scripts/fetch_block_fixture.py`) holds one block's consensus RLP
//! and the `debug_executionWitness` Reth returns for it. Decoding the block and
//! recovering senders happen once, outside timing. Two lanes then time one
//! block per repeat:
//!
//! - `witness`: `stateless.RevisionValidator(.osaka).validate`. Authenticating
//!   the witness nodes against the parent state root, executing every
//!   transaction, and checking the state root, receipts root, bloom, gas used,
//!   requests hash and block hash against the header are all timed.
//! - `prestate`: the same block transition over a `MemoryStore` seeded, outside
//!   timing, with every account, slot, and code the block reads from the
//!   witness. No trie is read or hashed, and the state root claim and the link
//!   to the parent header are taken on trust (the `witness` lane checks both);
//!   everything else is checked as above. This is the shape of
//!   EVM2's `blockchain_replay` bench, which runs on an in-memory pre-state.
//!
//! Each repeat starts from the parent state and a reset arena, so caches that
//! live in the block (the witness catalog, the state overlay) start cold every
//! time. The `prestate` store is shared across repeats: with no committer, the
//! block's writes stay in its overlay and the store is never mutated.
//!
//! `--code cold` (the default) prepares every contract (jumpdest analysis)
//! inside each timed block, as for code the client has never seen.
//! `--code warm` gives the `prestate` lane one prepared-code pool that outlives
//! the repeats, as a client's code cache would; it is what EVM2's replay bench
//! measures, since its pre-state clones share analyzed bytecode. The `witness`
//! lane is always cold: the validator owns its prepared code.
const std = @import("std");
const evmz = @import("evmz");
const common = @import("common.zig");

const rlp = evmz.rlp;
const block_stf = evmz.eth.block_stf;
const ExecutionHeader = evmz.eth.header.ExecutionHeader;
const MemoryStore = evmz.state.MemoryStore;
const Withdrawal = evmz.eth.Withdrawal;

/// Mainnet blocks run Osaka rules; BPO forks change only the blob parameters.
const Validator = evmz.stateless.RevisionValidator(.osaka);
const BlockStf = Validator.BlockStf;

const usage =
    \\usage: evmz-block-replay [--lane witness|prestate|both] [--code cold|warm] [--repeats N] [--warmups N]
    \\       <fixture.json>...
    \\
;

const Lane = enum { witness, prestate, both };
const CodeCache = enum { cold, warm };

const Options = struct {
    lane: Lane = .both,
    code: CodeCache = .cold,
    repeats: usize = 10,
    warmups: usize = 2,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(allocator);
    _ = args.next();
    var options: Options = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--lane")) {
            const value = args.next() orelse return error.MissingLane;
            options.lane = std.meta.stringToEnum(Lane, value) orelse return error.InvalidLane;
        } else if (std.mem.eql(u8, arg, "--code")) {
            const value = args.next() orelse return error.MissingCode;
            options.code = std.meta.stringToEnum(CodeCache, value) orelse return error.InvalidCode;
        } else if (std.mem.eql(u8, arg, "--repeats")) {
            options.repeats = try common.parseNonZeroUsize(args.next() orelse return error.MissingRepeats);
        } else if (std.mem.eql(u8, arg, "--warmups")) {
            options.warmups = try std.fmt.parseInt(usize, args.next() orelse return error.MissingWarmups, 10);
        } else try paths.append(allocator, arg);
    }
    if (paths.items.len == 0) {
        std.debug.print(usage, .{});
        return error.InvalidArguments;
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("lane,code,block,txs,gas_used,repeats,min_us,median_us,max_us,mgas_per_s\n", .{});
    // Per-lane sums over every block, so a range compares with EVM2's one
    // number for a multi-block capture.
    var witness_total: Row = .{};
    var prestate_total: Row = .{};
    for (paths.items) |path| {
        var fixture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer fixture_arena.deinit();
        const fixture = try Fixture.load(init.io, fixture_arena.allocator(), path);
        if (options.lane != .prestate) witness_total.add(try runLane(.witness, &fixture, options, stdout));
        if (options.lane != .witness) prestate_total.add(try runLane(.prestate, &fixture, options, stdout));
        try stdout.flush();
    }
    if (paths.items.len > 1) {
        if (options.lane != .prestate) try witness_total.print(stdout, .witness, .cold, "total", options.repeats);
        if (options.lane != .witness) try prestate_total.print(stdout, .prestate, options.code, "total", options.repeats);
        try stdout.flush();
    }
}

/// One block's timing, or a sum of blocks' timings.
const Row = struct {
    txs: usize = 0,
    gas: u64 = 0,
    min_ns: u64 = 0,
    median_ns: u64 = 0,
    max_ns: u64 = 0,

    fn add(self: *Row, other: Row) void {
        self.txs += other.txs;
        self.gas += other.gas;
        self.min_ns += other.min_ns;
        self.median_ns += other.median_ns;
        self.max_ns += other.max_ns;
    }

    fn print(self: Row, stdout: *std.Io.Writer, lane: Lane, code: CodeCache, block: []const u8, repeats: usize) !void {
        try stdout.print("{s},{s},{s},{d},{d},{d},{d:.1},{d:.1},{d:.1},{d:.1}\n", .{
            @tagName(lane),
            @tagName(code),
            block,
            self.txs,
            self.gas,
            repeats,
            micros(self.min_ns),
            micros(self.median_ns),
            micros(self.max_ns),
            @as(f64, @floatFromInt(self.gas)) * 1000.0 / @as(f64, @floatFromInt(self.median_ns)),
        });
    }
};

fn runLane(lane: Lane, fixture: *const Fixture, options: Options, stdout: *std.Io.Writer) !Row {
    const samples = try std.heap.page_allocator.alloc(u64, options.repeats);
    defer std.heap.page_allocator.free(samples);

    var run_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer run_arena.deinit();
    var prestate: ?MemoryStore = if (lane == .prestate) try fixture.prestate(std.heap.page_allocator) else null;
    defer if (prestate) |*store| store.deinit();
    var code_pool = evmz.InMemoryPreparedPool.init(std.heap.page_allocator);
    defer code_pool.deinit();
    const code: CodeCache = if (lane == .witness) .cold else options.code;

    for (0..options.warmups + options.repeats) |iteration| {
        _ = run_arena.reset(.retain_capacity);
        const scratch = run_arena.allocator();

        const start_ns = try common.monotonicNowNs();
        const result = switch (lane) {
            .witness => try Validator.validate(scratch, fixture.input),
            .prestate => try fixture.applyPrestate(
                scratch,
                prestate.?.reader(),
                if (code == .warm) code_pool.backend() else null,
            ),
            .both => unreachable,
        };
        const end_ns = try common.monotonicNowNs();

        if (result.status != .valid) {
            std.debug.print("block {d} lane {s}: status {s} tx_index {?d}\n", .{
                fixture.input.block.number, @tagName(lane), @tagName(result.status), result.tx_index,
            });
            return error.BlockInvalid;
        }
        if (iteration >= options.warmups) samples[iteration - options.warmups] = end_ns - start_ns;
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const row: Row = .{
        .txs = fixture.input.block.transactions.len,
        .gas = fixture.input.block.gas_used,
        .min_ns = samples[0],
        .median_ns = samples[samples.len / 2],
        .max_ns = samples[samples.len - 1],
    };
    var number_buffer: [20]u8 = undefined;
    const number = try std.fmt.bufPrint(&number_buffer, "{d}", .{fixture.input.block.number});
    try row.print(stdout, lane, code, number, samples.len);
    return row;
}

fn micros(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1000.0;
}

const Fixture = struct {
    input: evmz.stateless.Input,
    parent: ExecutionHeader,
    headers: []const HeaderHash,

    const HeaderHash = struct { number: u64, hash: u256 };

    const Json = struct {
        chain_id: u64,
        number: u64,
        /// The block hash the node reported; older fixtures lack it.
        hash: ?[]const u8 = null,
        block_rlp: []const u8,
        witness: struct {
            state: []const []const u8,
            codes: []const []const u8,
            headers: []const []const u8,
        },
    };

    fn load(io: std.Io, arena: std.mem.Allocator, path: []const u8) !Fixture {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(512 * 1024 * 1024));
        const json = try std.json.parseFromSliceLeaky(Json, arena, bytes, .{ .ignore_unknown_fields = true });

        const state = try decodeAll(arena, json.witness.state);
        const codes = try decodeAll(arena, json.witness.codes);
        const encoded_headers = try decodeAll(arena, json.witness.headers);
        if (encoded_headers.len == 0) return error.MissingHeaders;
        const headers = try arena.alloc(HeaderHash, encoded_headers.len);
        for (headers, encoded_headers) |*entry, encoded| {
            const header = try ExecutionHeader.decodeShape(encoded);
            entry.* = .{ .number = header.number, .hash = evmz.uint256.fromBytes32(&evmz.crypto.keccak256(encoded)) };
        }
        const parent = try ExecutionHeader.decodeShape(encoded_headers[encoded_headers.len - 1]);

        const block_bytes = try common.decodeHexAlloc(arena, json.block_rlp);
        var root = rlp.Cursor.init(block_bytes);
        var body = try root.nextList();
        try root.expectDone();
        const header_item = try body.next();
        const header = try ExecutionHeader.decodeShape(header_item.encoded());
        const block_hash = evmz.crypto.keccak256(header_item.encoded());
        if (json.hash) |hex| {
            const expected = try common.decodeHexAlloc(arena, hex);
            if (!std.mem.eql(u8, expected, &block_hash)) return error.BlockHashMismatch;
        }
        if (header.number != json.number) return error.BlockNumberMismatch;

        var raw_transactions: std.ArrayList([]const u8) = .empty;
        var tx_list = try body.nextList();
        while (!tx_list.isDone()) {
            const item = try tx_list.next();
            // A typed envelope is an RLP string around `type || payload`; a legacy
            // transaction is the RLP list itself.
            try raw_transactions.append(arena, if (item.kind() == .list) item.encoded() else try item.asBytes());
        }
        var ommers = try body.nextList();
        if (!ommers.isDone()) return error.UnexpectedOmmers;
        var withdrawals: std.ArrayList(Withdrawal) = .empty;
        var withdrawal_list = try body.nextList();
        while (!withdrawal_list.isDone()) {
            var fields = try withdrawal_list.nextList();
            try withdrawals.append(arena, .{
                .index = try fields.nextInt(u64),
                .validator_index = try fields.nextInt(u64),
                .address = .fromBytes((try fields.nextBytesExact(20))[0..20].*),
                .amount = try fields.nextInt(u64),
            });
            try fields.expectDone();
        }
        try body.expectDone();

        // Sender recovery is block ingress, outside the timed region in both lanes
        // (EVM2's replay bench likewise trusts the fixture's senders).
        const decoded = try evmz.transaction.raw.decodeRawBatch(arena, raw_transactions.items);
        var versioned_hashes: std.ArrayList([32]u8) = .empty;
        for (decoded.transactions) |entry| {
            for (entry.tx.blob_hashes) |blob_hash| try versioned_hashes.append(arena, evmz.uint256.toBytes32(blob_hash));
        }

        return .{
            .input = .{
                .chain_id = json.chain_id,
                .blob_params = blobParams(header.timestamp),
                .block = .{
                    .parent_hash = header.parent_hash,
                    .fee_recipient = header.coinbase,
                    .state_root = header.state_root,
                    .receipts_root = header.receipts_root,
                    .logs_bloom = header.logs_bloom,
                    .prev_randao = evmz.uint256.fromBytes32(&header.prev_randao),
                    .number = header.number,
                    .gas_limit = header.gas_limit,
                    .gas_used = header.gas_used,
                    .timestamp = header.timestamp,
                    .extra_data = header.extra_data,
                    .base_fee_per_gas = header.base_fee_per_gas orelse return error.MissingBaseFee,
                    .block_hash = block_hash,
                    .transactions = decoded.transactions,
                    .withdrawals = withdrawals.items,
                    .blob_gas_used = header.blob_gas_used,
                    .excess_blob_gas = header.excess_blob_gas,
                    .versioned_hashes = versioned_hashes.items,
                    .parent_beacon_block_root = header.parent_beacon_block_root,
                    .requests_hash = header.requests_hash,
                },
                .witness = .{ .state = state, .codes = codes, .headers = encoded_headers },
            },
            .parent = parent,
            .headers = headers,
        };
    }

    /// The parent state the block reads, copied out of the witness: one untimed
    /// run of the block over a reader that records every account, slot, and code
    /// it serves, like EVM2's prestate tracer. The witness's `keys` preimages are
    /// not used: Reth's list can omit an address the block reads.
    fn prestate(self: *const Fixture, allocator: std.mem.Allocator) !MemoryStore {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var backend = try evmz.Backend.fromWitness(
            arena.allocator(),
            self.parent.state_root,
            self.input.witness.state,
            self.input.witness.codes,
        );
        defer backend.deinit();

        var recorder: Recorder = .{ .witness = backend.reader(), .store = .init(allocator) };
        errdefer recorder.store.deinit();
        const result = try self.applyPrestate(arena.allocator(), recorder.reader(), null);
        if (result.status != .valid) return error.BlockInvalid;
        return recorder.store;
    }

    /// `stateless.validate`'s transition with a `MemoryStore` behind it instead
    /// of the witness. Mirrors `validateExact` in `src/stateless/validate.zig`.
    fn applyPrestate(
        self: *const Fixture,
        allocator: std.mem.Allocator,
        reader: evmz.state.Reader,
        prepared_code: ?evmz.PreparedCodeBackend,
    ) !block_stf.Result {
        const block = &self.input.block;
        var headers = HeaderSource{ .headers = self.headers, .current = block.number };
        var trusted_root = TrustedRoot{ .root = block.state_root };
        const schedule = BlockStf.spec.transaction.blob_schedule.?.withParams(self.input.blob_params.?);
        return BlockStf.applyAssumeDecoded(allocator, .{
            .env = .{
                .chain_id = self.input.chain_id,
                .coinbase = block.fee_recipient,
                .number = block.number,
                .timestamp = block.timestamp,
                .gas_limit = block.gas_limit,
                .prev_randao = block.prev_randao,
                .base_fee = block.base_fee_per_gas,
                .blob_base_fee = schedule.blobBaseFeeForSchedule(block.excess_blob_gas.?).?,
                .blob_params = self.input.blob_params,
            },
            .block_hash_source = headers.source(),
            .block_header = .{
                .number = block.number,
                .timestamp = block.timestamp,
                .parent_hash = block.parent_hash,
                .parent_beacon_block_root = block.parent_beacon_block_root,
            },
            .state_backend = .fromExternal(reader, trusted_root.provider(), null),
            .prepared_code_backend = prepared_code,
            .transactions = block.transactions,
            .withdrawals = block.withdrawals,
            .parent_header = .{
                .hash = block.parent_hash,
                .number = self.parent.number,
                .timestamp = self.parent.timestamp,
                .gas_limit = self.parent.gas_limit,
                .gas_used = self.parent.gas_used,
                .base_fee_per_gas = self.parent.base_fee_per_gas orelse 0,
                .blob_gas_used = self.parent.blob_gas_used orelse 0,
                .excess_blob_gas = self.parent.excess_blob_gas orelse 0,
            },
            .root_checks = .{ .payload_header = .{
                .state = block.state_root,
                .receipts = block.receipts_root,
            } },
            .header_claims = .{
                .gas_used = block.gas_used,
                .logs_bloom = block.logs_bloom,
                .blob_gas_used = block.blob_gas_used,
                .excess_blob_gas = if (block.excess_blob_gas) |value| value else null,
                .requests_hash = block.requests_hash,
            },
            .header_hash_claim = .{
                .block_hash = block.block_hash,
                .parent_hash = block.parent_hash,
                .parent_beacon_block_root = block.parent_beacon_block_root,
                .extra_data = block.extra_data,
            },
        });
    }
};

/// Mainnet blob parameters by timestamp (EIP-7892 BPO forks after Osaka).
fn blobParams(timestamp: u64) evmz.transaction.BlobParams {
    const bpo2 = 1_767_747_671;
    const bpo1 = 1_765_290_071;
    if (timestamp >= bpo2) return .{ .target = 14, .max = 21, .base_fee_update_fraction = 11_684_671 };
    if (timestamp >= bpo1) return .{ .target = 10, .max = 15, .base_fee_update_fraction = 8_346_193 };
    return .{ .target = 6, .max = 9, .base_fee_update_fraction = 5_007_716 };
}

/// Ancestor hashes from the witness headers, for BLOCKHASH.
const HeaderSource = struct {
    headers: []const Fixture.HeaderHash,
    current: u64,

    fn source(self: *HeaderSource) evmz.BlockHashSource {
        return .{ .ptr = self, .vtable = &.{ .getBlockHash = getBlockHash } };
    }

    fn getBlockHash(ptr: *anyopaque, number: u64) !?u256 {
        const self: *HeaderSource = @ptrCast(@alignCast(ptr));
        if (number >= self.current or self.current - number > 256) return null;
        for (self.headers) |header| {
            if (header.number == number) return header.hash;
        }
        return error.MissingBlockHash;
    }
};

/// Serves the witness and copies everything it serves into `store`.
const Recorder = struct {
    witness: evmz.state.Reader,
    store: MemoryStore,

    fn reader(self: *Recorder) evmz.state.Reader {
        return .{ .ptr = self, .vtable = &.{
            .loadAccount = loadAccount,
            .loadCode = loadCode,
            .loadCodeValidatesHash = true,
            .getStorage = getStorage,
        } };
    }

    fn loadAccount(ptr: *anyopaque, address: evmz.Address) !?evmz.state.Account {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        const account = try self.witness.loadAccount(address) orelse return null;
        if (self.store.getAccount(address) != null) return account;
        // `putAccount` also files the code under its hash. The witness carries
        // code only for accounts whose code the block reads; the others keep
        // their hash alone, as in the witness.
        var seed = evmz.state.MemoryAccount.init(self.store.allocator);
        defer seed.deinit();
        seed.account = account;
        if (self.witness.loadCode(account.code_hash)) |code| {
            try seed.setCode(code);
            try self.store.putAccount(address, &seed);
        } else |err| switch (err) {
            error.InvalidWitness => (try self.store.getOrCreateAccount(address)).account = account,
            else => return err,
        }
        return account;
    }

    fn loadCode(ptr: *anyopaque, code_hash: [32]u8) ![]const u8 {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        return self.witness.loadCode(code_hash);
    }

    fn getStorage(ptr: *anyopaque, address: evmz.Address, key: u256) !u256 {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        const value = try self.witness.getStorage(address, key);
        if (value == 0) return value;
        // A nonzero slot implies its account exists; record it first if the
        // executor has not loaded it yet.
        if (self.store.getAccount(address) == null) _ = try loadAccount(ptr, address);
        try self.store.getAccount(address).?.storage.put(key, value);
        return value;
    }
};

/// Answers every state-root question with the header's claim.
const TrustedRoot = struct {
    root: [32]u8,

    fn provider(self: *TrustedRoot) evmz.state.RootProvider {
        return .{ .ptr = self, .vtable = &.{ .afterChanges = afterChanges } };
    }

    fn afterChanges(ptr: *anyopaque, _: std.mem.Allocator, _: evmz.state.StateDelta.View) ![32]u8 {
        const self: *TrustedRoot = @ptrCast(@alignCast(ptr));
        return self.root;
    }
};

fn decodeAll(arena: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (out, items) |*target, item| target.* = try common.decodeHexAlloc(arena, item);
    return out;
}
