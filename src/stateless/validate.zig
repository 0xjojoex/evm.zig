//! Stateless Ethereum validation over normalized input.

const std = @import("std");

const address = @import("../address.zig");
const Revision = @import("../eth/revision.zig").Revision;
const Spec = @import("../spec.zig").Spec;
const Withdrawal = @import("../eth/Withdrawal.zig");
const Vm = @import("../vm.zig");
const bal = @import("../eth/bal/model.zig");
const block_stf = @import("../eth/block_stf.zig");
const execution = @import("../execution.zig");
const crypto = @import("../crypto.zig");
const eth_header = @import("../eth/header.zig");
const eth_spec = @import("../eth/spec.zig");
const input_mod = @import("./input.zig");
const trie = @import("../eth/trie.zig");
const rlp = @import("rlp");
const state = @import("../state.zig");
const stateless_tx = @import("./tx.zig");
const transaction = @import("../transaction.zig");
const uint256 = @import("../uint256.zig");
const Backend = @import("../backend.zig").Backend;

const max_rlp_block_size = 8 * 1024 * 1024;

/// Longest node path a 32-byte trie key can need, plus the one sibling a
/// deletion re-encodes: 64 nibble-consuming nodes and one neighbour.
const max_witness_nodes_per_key = 65;
/// Keys a block touches without paying gas for them: coinbase, withdrawals,
/// and the system contracts with their storage. Generous on purpose.
const gas_free_witness_keys = 64;

/// Upper bound on state witness nodes a block of `gas_limit` can need. Every
/// touched key is a BAL item, and BAL admission already caps items at
/// `gas_limit / item_cost`; each key is proven by one path. A witness above
/// this bound cannot be minimal, and indexing it is work the payload never
/// paid for, so it is refused before any node is hashed. Coarse: a real
/// witness sits far below it. This bounds admitted node count, not hash-table
/// probe length.
fn maxWitnessStateNodes(gas_limit: u64) usize {
    const paid_keys = gas_limit / bal.item_cost;
    const keys = paid_keys +| gas_free_witness_keys;
    const nodes = keys *| max_witness_nodes_per_key;
    return std.math.lossyCast(usize, nodes);
}

pub const Error = std.mem.Allocator.Error || rlp.ParseError || trie.Error || stateless_tx.Error || error{
    MissingParentHeader,
    InvalidHeaderWitness,
    InvalidRequest,
    BlockTransitionFailed,
};

pub const CommitOutput = @import("../eth/block_stf.zig").CommitOutput;

/// Per-call options of a validator whose spec has no native contracts.
pub const Options = OptionsFor(execution.NoNativeContracts);

/// Per-call validation options for a spec whose `native_contract` is
/// `NativeContract`. Each validator names its own as `ValidationOptions`.
/// For a spec with native contracts, `native_contract` is a required field.
pub fn OptionsFor(comptime NativeContract: type) type {
    if (NativeContract != execution.NoNativeContracts) return struct {
        precheck_block_access_list_state: bool = false,
        bal_differential: ?*block_stf.BalDifferentialReport = null,
        commit_output: ?*CommitOutput = null,
        /// The engine's native-contract instance, borrowed for the call.
        native_contract: *NativeContract,
    };
    return struct {
        /// Prove every BAL-declared account/storage path before execution. Disabled
        /// by default because witness-backed readers would otherwise traverse the
        /// same proofs again during execution.
        precheck_block_access_list_state: bool = false,
        /// Optional expected-vs-observed BAL diagnostics.
        bal_differential: ?*block_stf.BalDifferentialReport = null,
        /// Optional accepted block-final delta and commitment node updates.
        /// Validation clears it on entry and populates it only after every claim
        /// matches.
        commit_output: ?*CommitOutput = null,
        /// Always null: the spec has no native contracts.
        native_contract: ?*NativeContract = null,
    };
}

/// Comptime configuration of a stateless validator, distinct from the
/// per-call `stateless.ValidationOptions`. A struct rather than bare
/// `executor.CompileOptions` so that validator-level choices, such as the state
/// commitment, can be added without changing the signature.
pub const CompileOptions = struct {
    /// Compile options of the VM the validator binds.
    vm: Vm.CompileOptions = .{},
};

/// Compile the production stateless validator from one complete specification.
/// The current normalized-input/header adapter is Amsterdam-specific; revision
/// naming remains internal to that Ethereum adapter and never enters the VM.
pub fn Validator(comptime spec: Spec) type {
    return ValidatorWithOptions(spec, .{});
}

pub fn ValidatorWithOptions(
    comptime spec: Spec,
    comptime options: CompileOptions,
) type {
    requireAmsterdamSpec(spec);
    const ExactVm = Vm.BalVmWithOptions(spec, options.vm);
    return ValidatorType(block_stf.Bind(.amsterdam, ExactVm));
}

/// Explicit tracked-state oracle for capture and differential diagnostics.
pub fn TrackedValidator(comptime spec: Spec) type {
    requireAmsterdamSpec(spec);
    return ValidatorType(block_stf.Bind(
        .amsterdam,
        Vm.VmWithOptions(spec, .{ .step_capture = true }),
    ));
}

/// Stateless validator for a canonical revision before Amsterdam. The revision
/// selects both the header lineage and its matching tracked-state VM. Opcode
/// capture is excluded; diagnostic callers opt in through
/// `RevisionValidatorWithOptions`.
pub fn RevisionValidator(comptime revision: Revision) type {
    return RevisionValidatorWithOptions(revision, .{});
}

pub fn RevisionValidatorWithOptions(
    comptime revision: Revision,
    comptime options: CompileOptions,
) type {
    return RevisionValidatorFor(revision, eth_spec.specAt(revision), Vm.ethereum_chain, options);
}

/// Stateless validator for a custom `spec` and `Chain` on `revision`'s header
/// lineage, such as a chain that extends a mainnet fork (`eth.osaka.extend(...)`)
/// and routes its fees through its own transition (`Vm.VmWithChain`). Header
/// and body rules follow `revision`; execution follows `spec` and `Chain`. The
/// normalized input carries Ethereum transactions, so `Chain` keeps
/// Ethereum's transaction and output types. A spec with native contracts takes
/// its instance through the required `ValidationOptions.native_contract`, and
/// its validator has only the `...WithOptions` entry points. Experimental.
pub fn RevisionValidatorFor(
    comptime revision: Revision,
    comptime spec: Spec,
    comptime Chain: type,
    comptime options: CompileOptions,
) type {
    switch (revision) {
        .prague, .osaka => {},
        else => @compileError("revision stateless validation supports Prague and Osaka"),
    }
    const ChainVm = Vm.VmWithChain(spec, options.vm, Chain);
    if (ChainVm.Transaction != transaction.Transaction or ChainVm.Output != Vm.TxExecutionResult)
        @compileError("stateless input carries Ethereum transactions; " ++
            "a chain with its own Transaction or Output type calls eth.block_stf directly");
    return ValidatorType(block_stf.Bind(revision, ChainVm));
}

fn requireAmsterdamSpec(comptime spec: Spec) void {
    if (!spec.block.block_access_list) {
        @compileError("the current stateless validator requires an Amsterdam BAL-enabled spec");
    }
}

fn ValidatorType(comptime ExactBlockStf: type) type {
    return struct {
        pub const fork = ExactBlockStf.fork;
        /// The bound VM's options (`CompileOptions.vm`), as `block_stf.Bind`
        /// reads them back.
        pub const compile_options = ExactBlockStf.compile_options;
        pub const BlockStf = ExactBlockStf;
        /// Per-call options; carries the native-contract instance when the
        /// spec defines native contracts.
        pub const ValidationOptions = OptionsFor(ExactBlockStf.spec.native_contract);
        const options_required = ExactBlockStf.spec.native_contract != execution.NoNativeContracts;

        /// Uses the caller-owned invocation lifetime for all validation memory.
        /// Absent for a spec with native contracts, whose options are required.
        pub const validate = if (options_required) struct {} else Defaults.validate;

        /// Absent for a spec with native contracts, like `validate`.
        pub const validateWithCapture = if (options_required)
            struct {}
        else
            Defaults.validateWithCapture;

        const Defaults = struct {
            fn validate(
                allocator: std.mem.Allocator,
                input: input_mod.Input,
            ) Error!block_stf.Result {
                return validateWithScratchExact(ExactBlockStf, allocator, &input, null, .{});
            }

            fn validateWithCapture(
                allocator: std.mem.Allocator,
                input: input_mod.Input,
                capture: ?block_stf.ExecutionCapture,
            ) Error!block_stf.Result {
                return validateWithScratchExact(ExactBlockStf, allocator, &input, capture, .{});
            }
        };

        pub fn validateWithOptions(
            allocator: std.mem.Allocator,
            input: input_mod.Input,
            validation_options: ValidationOptions,
        ) Error!block_stf.Result {
            return validateWithScratchExact(ExactBlockStf, allocator, &input, null, validation_options);
        }

        pub fn validateWithCaptureOptions(
            allocator: std.mem.Allocator,
            input: input_mod.Input,
            capture: ?block_stf.ExecutionCapture,
            validation_options: ValidationOptions,
        ) Error!block_stf.Result {
            return validateWithScratchExact(
                ExactBlockStf,
                allocator,
                &input,
                capture,
                validation_options,
            );
        }
    };
}

fn validateWithScratchExact(
    comptime ExactBlockStf: type,
    allocator: std.mem.Allocator,
    input: *const input_mod.Input,
    capture: ?block_stf.ExecutionCapture,
    options: OptionsFor(ExactBlockStf.spec.native_contract),
) Error!block_stf.Result {
    if (options.commit_output) |output| output.deinit();
    const block = &input.block;
    if (!blockShapeValid(ExactBlockStf.fork, block)) return .{ .status = .invalid_block_body };
    if (ExactBlockStf.fork.isImpl(.osaka) and !blockRlpSizeValid(ExactBlockStf.fork, block, max_rlp_block_size)) {
        return .{ .status = .invalid_block_body };
    }
    if (input.witness.state.len > maxWitnessStateNodes(block.gas_limit)) {
        return .{ .status = .invalid_witness };
    }
    var header_chain = try HeaderChain.init(
        allocator,
        input.witness.headers,
        block.parent_hash,
        block.number,
    );
    defer header_chain.deinit(allocator);
    const parent_header = header_chain.parent();

    return validateExact(
        ExactBlockStf,
        allocator,
        input,
        capture,
        options,
        &header_chain,
        parent_header,
    );
}

fn validateExact(
    comptime ExactBlockStf: type,
    allocator: std.mem.Allocator,
    input: *const input_mod.Input,
    capture: ?block_stf.ExecutionCapture,
    options: OptionsFor(ExactBlockStf.spec.native_contract),
    header_chain: *HeaderChain,
    parent_header: ParsedHeader,
) Error!block_stf.Result {
    const revision = ExactBlockStf.fork;
    const block = &input.block;
    return ExactBlockStf.applyAssumeDecoded(allocator, .{
        .env = .{
            .chain_id = input.chain_id,
            .coinbase = block.fee_recipient,
            .number = block.number,
            .slot_number = block.slot_number,
            .timestamp = block.timestamp,
            .gas_limit = block.gas_limit,
            .prev_randao = block.prev_randao,
            .base_fee = block.base_fee_per_gas,
            .blob_base_fee = try currentBlobBaseFeeExact(
                revision,
                ExactBlockStf.spec,
                input.blob_params,
                block,
            ),
            .blob_params = input.blob_params,
        },
        .block_hash_source = header_chain.source(),
        .block_header = .{
            .number = block.number,
            .timestamp = block.timestamp,
            .parent_hash = block.parent_hash,
            .parent_beacon_block_root = block.parent_beacon_block_root,
        },
        .state_backend = try Backend.fromWitness(
            allocator,
            parent_header.state_root,
            input.witness.state,
            input.witness.codes,
        ),
        .transactions = block.transactions,
        .withdrawals = block.withdrawals,
        .parent_header = .{
            .hash = parent_header.hash,
            .number = parent_header.number,
            .timestamp = parent_header.timestamp,
            .gas_limit = parent_header.gas_limit,
            .gas_used = parent_header.gas_used,
            .base_fee_per_gas = parent_header.base_fee_per_gas orelse 0,
            .blob_gas_used = parent_header.blob_gas_used orelse 0,
            .excess_blob_gas = parent_header.excess_blob_gas orelse 0,
        },
        .block_access_list = if (revision.isImpl(.amsterdam)) block.block_access_list else null,
        .root_checks = .{
            .payload_header = .{
                .state = block.state_root,
                .receipts = block.receipts_root,
            },
        },
        .header_claims = .{
            .gas_used = if (revision.isImpl(.amsterdam)) null else block.gas_used,
            .block_gas_used = if (revision.isImpl(.amsterdam)) block.gas_used else null,
            .logs_bloom = block.logs_bloom,
            .blob_gas_used = block.blob_gas_used,
            .excess_blob_gas = try expectedExcessBlobGas(revision, block),
            .requests_hash = block.requests_hash,
        },
        .header_hash_claim = .{
            .block_hash = block.block_hash,
            .parent_hash = block.parent_hash,
            .parent_beacon_block_root = block.parent_beacon_block_root,
            .extra_data = block.extra_data,
        },
        .capture = capture,
        .bal_differential = options.bal_differential,
        .commit_output = options.commit_output,
        .native_contract = options.native_contract,
        // Future optimization: verified values can seed the execution overlay
        // or reader cache, after which this can become the default without
        // repeating proof traversal. It never changes EVM warmth semantics.
        .precheck_block_access_list_state = shouldPrecheckBlockAccessListState(
            revision,
            options.precheck_block_access_list_state,
        ),
    }) catch |err| return mapBlockError(err);
}

fn shouldPrecheckBlockAccessListState(revision: Revision, requested: bool) bool {
    return revision.isImpl(.amsterdam) and requested;
}

fn mapBlockError(err: anyerror) Error!block_stf.Result {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidWitness => .{ .status = .invalid_witness },
        error.BlobGasOverflow,
        error.BlockAccessIndexOverflow,
        error.WithdrawalBalanceOverflow,
        => .{ .status = .invalid_block_body },
        else => error.BlockTransitionFailed,
    };
}

fn blockShapeValid(revision: Revision, block: *const input_mod.Block) bool {
    if (!revision.isImpl(.shanghai) and block.withdrawals.len != 0) return false;

    const has_cancun = revision.isImpl(.cancun);
    if ((block.blob_gas_used != null) != has_cancun or
        (block.excess_blob_gas != null) != has_cancun or
        (block.parent_beacon_block_root != null) != has_cancun)
    {
        return false;
    }
    if (has_cancun) {
        if (!versionedHashesMatch(block.transactions, block.versioned_hashes)) return false;
    } else if (block.versioned_hashes.len != 0) return false;
    if ((block.requests_hash != null) != revision.isImpl(.prague)) return false;

    if (revision.isImpl(.amsterdam)) {
        if (block.block_access_list == null) return false;
    } else if (block.block_access_list != null or block.slot_number != 0) {
        return false;
    }
    return true;
}

fn versionedHashesMatch(
    transactions: []const block_stf.TransactionInput,
    expected: []const [32]u8,
) bool {
    var expected_index: usize = 0;
    for (transactions) |entry| {
        for (entry.tx.blob_hashes) |actual| {
            if (expected_index == expected.len or
                actual != uint256.fromBytes32(&expected[expected_index]))
            {
                return false;
            }
            expected_index += 1;
        }
    }
    return expected_index == expected.len;
}

fn blockRlpSizeValid(revision: Revision, block: *const input_mod.Block, limit: usize) bool {
    return (blockRlpEncodedLen(revision, block) catch return false) <= limit;
}

fn blockRlpEncodedLen(
    revision: Revision,
    block: *const input_mod.Block,
) (rlp.EncodeError || eth_header.Error)!usize {
    const zero_hash: [32]u8 = @splat(0);
    const header = eth_header.ExecutionHeader{
        .parent_hash = block.parent_hash,
        .coinbase = block.fee_recipient,
        .state_root = block.state_root,
        .transactions_root = zero_hash,
        .receipts_root = block.receipts_root,
        .logs_bloom = block.logs_bloom,
        .number = block.number,
        .gas_limit = block.gas_limit,
        .gas_used = block.gas_used,
        .timestamp = block.timestamp,
        .extra_data = block.extra_data,
        .prev_randao = uint256.toBytes32(block.prev_randao),
        .base_fee_per_gas = if (revision.isImpl(.london)) block.base_fee_per_gas else null,
        .withdrawals_root = if (revision.isImpl(.shanghai)) zero_hash else null,
        .blob_gas_used = if (revision.isImpl(.cancun)) block.blob_gas_used else null,
        .excess_blob_gas = if (revision.isImpl(.cancun)) block.excess_blob_gas else null,
        .parent_beacon_block_root = if (revision.isImpl(.cancun)) block.parent_beacon_block_root else null,
        .requests_hash = if (revision.isImpl(.prague)) zero_hash else null,
        .block_access_list_hash = if (revision.isImpl(.amsterdam)) zero_hash else null,
        .slot_number = if (revision.isImpl(.amsterdam)) block.slot_number else null,
    };

    var transaction_payload_len: usize = 0;
    for (block.transactions) |entry| {
        const encoded_len = if (entry.encoded.len != 0 and entry.encoded[0] >= 0xc0)
            entry.encoded.len
        else
            try rlp.encodedLen([]const u8, entry.encoded);
        transaction_payload_len = std.math.add(usize, transaction_payload_len, encoded_len) catch
            return error.EncodedLengthOverflow;
    }

    var payload_len = try header.encodedLen(revision);
    payload_len = std.math.add(usize, payload_len, try rlp.listEncodedLen(transaction_payload_len)) catch
        return error.EncodedLengthOverflow;
    payload_len = std.math.add(usize, payload_len, 1) catch return error.EncodedLengthOverflow;
    payload_len = std.math.add(
        usize,
        payload_len,
        try rlp.encodedLen([]const Withdrawal, block.withdrawals),
    ) catch return error.EncodedLengthOverflow;
    return rlp.listEncodedLen(payload_len);
}

fn currentBlobBaseFeeExact(
    comptime revision: Revision,
    comptime spec: Spec,
    blob_params: ?transaction.BlobParams,
    block: *const input_mod.Block,
) Error!u256 {
    if (!revision.isImpl(.cancun)) return 0;
    const excess_blob_gas = block.excess_blob_gas orelse return error.InvalidHeaderWitness;
    const spec_schedule = spec.transaction.blob_schedule orelse return 0;
    const schedule = if (blob_params) |params| spec_schedule.withParams(params) else spec_schedule;
    return schedule.blobBaseFeeForSchedule(excess_blob_gas) orelse error.InvalidHeaderWitness;
}

fn expectedExcessBlobGas(revision: Revision, block: *const input_mod.Block) Error!?u256 {
    if (!revision.isImpl(.cancun)) return null;
    return block.excess_blob_gas orelse error.InvalidHeaderWitness;
}

const ParsedHeader = struct {
    hash: [32]u8,
    parent_hash: [32]u8,
    state_root: [32]u8,
    number: u64,
    gas_limit: u64,
    gas_used: u64,
    timestamp: u64,
    base_fee_per_gas: ?u256 = null,
    blob_gas_used: ?u64 = null,
    excess_blob_gas: ?u64 = null,
};

const HeaderChain = struct {
    headers: []const ParsedHeader,
    current_number: u64,

    fn init(
        allocator: std.mem.Allocator,
        encoded_headers: []const []const u8,
        parent_hash: [32]u8,
        current_number: u64,
    ) Error!HeaderChain {
        if (encoded_headers.len == 0) return error.MissingParentHeader;

        // Headers ascend to the parent. Pinning the last hash and every
        // parent link authenticates the whole ancestry against the payload.
        const headers = try allocator.alloc(ParsedHeader, encoded_headers.len);
        errdefer allocator.free(headers);
        for (headers, encoded_headers) |*target, encoded| target.* = try parseHeader(encoded);
        if (!std.mem.eql(u8, &headers[headers.len - 1].hash, &parent_hash)) {
            return error.MissingParentHeader;
        }
        for (headers[1..], headers[0 .. headers.len - 1]) |child, previous| {
            if (!std.mem.eql(u8, &child.parent_hash, &previous.hash)) {
                return error.InvalidHeaderWitness;
            }
        }

        return .{ .headers = headers, .current_number = current_number };
    }

    fn deinit(self: HeaderChain, allocator: std.mem.Allocator) void {
        allocator.free(self.headers);
    }

    fn parent(self: HeaderChain) ParsedHeader {
        return self.headers[self.headers.len - 1];
    }

    fn source(self: *@This()) Vm.BlockHashSource {
        return .{ .ptr = self, .vtable = &.{
            .getBlockHash = getBlockHash,
        } };
    }

    /// Constant time: the chain is hash-linked to the payload's parent, so
    /// real ancestors have consecutive numbers and the position is an offset.
    /// BLOCKHASH is cheap enough that a scan would let one block force
    /// millions of full passes over the ancestry.
    fn getBlockHash(ptr: *anyopaque, number: u64) !?u256 {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (number >= self.current_number or self.current_number - number > 256) return null;
        if (self.headers.len == 0) return error.InvalidWitness;
        const first_number = self.headers[0].number;
        if (number < first_number) return error.InvalidWitness;
        const offset = number - first_number;
        if (offset >= self.headers.len) return error.InvalidWitness;
        const header = self.headers[@intCast(offset)];
        if (header.number != number) return error.InvalidWitness;
        return uint256.fromBytes32(&header.hash);
    }
};

fn parseHeader(encoded_header: []const u8) Error!ParsedHeader {
    var cursor = rlp.Cursor.init(encoded_header);
    var fields = try cursor.nextList();
    try cursor.expectDone();

    const parent_hash = (try fields.nextBytesExact(32))[0..32].*;
    _ = try fields.nextBytesExact(32);
    _ = try fields.nextBytesExact(20);
    const state_root = (try fields.nextBytesExact(32))[0..32].*;
    _ = try fields.nextBytesExact(32);
    _ = try fields.nextBytesExact(32);
    _ = try fields.nextBytesExact(256);
    _ = try fields.nextInt(u256);
    const number = try fields.nextInt(u64);
    const gas_limit = try fields.nextInt(u64);
    const gas_used = try fields.nextInt(u64);
    const timestamp = try fields.nextInt(u64);
    _ = try fields.nextBytes();
    _ = try fields.nextBytesExact(32);
    _ = try fields.nextBytesExact(8);

    var base_fee_per_gas: ?u256 = null;
    var blob_gas_used: ?u64 = null;
    var excess_blob_gas: ?u64 = null;
    if (!fields.isDone()) base_fee_per_gas = try fields.nextInt(u256);
    if (!fields.isDone()) _ = try fields.nextBytesExact(32);
    if (!fields.isDone()) blob_gas_used = try fields.nextInt(u64);
    if (!fields.isDone()) excess_blob_gas = try fields.nextInt(u64);

    return .{
        .hash = crypto.keccak256(encoded_header),
        .parent_hash = parent_hash,
        .state_root = state_root,
        .number = number,
        .gas_limit = gas_limit,
        .gas_used = gas_used,
        .timestamp = timestamp,
        .base_fee_per_gas = base_fee_per_gas,
        .blob_gas_used = blob_gas_used,
        .excess_blob_gas = excess_blob_gas,
    };
}

test "normalized stateless block shape uses actual fields" {
    const base = input_mod.Block{
        .parent_hash = @as([32]u8, @splat(0)),
        .fee_recipient = address.Address.fromBytes(@as([20]u8, @splat(0))),
        .state_root = @as([32]u8, @splat(0)),
        .receipts_root = @as([32]u8, @splat(0)),
        .logs_bloom = @as([256]u8, @splat(0)),
        .prev_randao = 0,
        .number = 1,
        .gas_limit = 30_000_000,
        .gas_used = 0,
        .timestamp = 1,
        .extra_data = &.{},
        .base_fee_per_gas = 1,
        .block_hash = @as([32]u8, @splat(0)),
    };

    try std.testing.expect(blockShapeValid(.merge, &base));

    var inactive_withdrawals = base;
    inactive_withdrawals.withdrawals = &.{.{
        .index = 0,
        .validator_index = 0,
        .address = address.Address.fromBytes(@as([20]u8, @splat(0))),
        .amount = 0,
    }};
    try std.testing.expect(!blockShapeValid(.merge, &inactive_withdrawals));

    var premature_blob_field = base;
    premature_blob_field.blob_gas_used = 0;
    try std.testing.expect(!blockShapeValid(.shanghai, &premature_blob_field));

    var cancun = base;
    cancun.blob_gas_used = 0;
    cancun.excess_blob_gas = 0;
    cancun.parent_beacon_block_root = @as([32]u8, @splat(0));
    try std.testing.expect(blockShapeValid(.cancun, &cancun));

    var incomplete_cancun = cancun;
    incomplete_cancun.excess_blob_gas = null;
    try std.testing.expect(!blockShapeValid(.cancun, &incomplete_cancun));

    const first_hash = (@as(u256, 1) << 248) | 1;
    const second_hash = (@as(u256, 1) << 248) | 2;
    const blob_hashes = [_]u256{ first_hash, second_hash };
    const transactions = [_]block_stf.TransactionInput{.{
        .tx = .{
            .kind = .blob,
            .sender = address.Address.fromBytes(@as([20]u8, @splat(0))),
            .gas_limit = 21_000,
            .blob_hashes = &blob_hashes,
        },
        .encoded = &.{0x03},
    }};
    const expected_hashes = [_][32]u8{
        uint256.toBytes32(first_hash),
        uint256.toBytes32(second_hash),
    };
    cancun.transactions = &transactions;
    cancun.versioned_hashes = &expected_hashes;
    try std.testing.expect(blockShapeValid(.cancun, &cancun));

    var wrong_order = cancun;
    wrong_order.versioned_hashes = &.{ expected_hashes[1], expected_hashes[0] };
    try std.testing.expect(!blockShapeValid(.cancun, &wrong_order));

    var missing_hash = cancun;
    missing_hash.versioned_hashes = expected_hashes[0..1];
    try std.testing.expect(!blockShapeValid(.cancun, &missing_hash));

    var extra_hash = cancun;
    extra_hash.versioned_hashes = &.{ expected_hashes[0], expected_hashes[1], expected_hashes[0] };
    try std.testing.expect(!blockShapeValid(.cancun, &extra_hash));

    var premature_requests_hash = cancun;
    premature_requests_hash.requests_hash = block_stf.empty_requests_hash;
    try std.testing.expect(!blockShapeValid(.cancun, &premature_requests_hash));

    var prague = cancun;
    prague.requests_hash = block_stf.empty_requests_hash;
    try std.testing.expect(blockShapeValid(.prague, &prague));

    var missing_requests_hash = prague;
    missing_requests_hash.requests_hash = null;
    try std.testing.expect(!blockShapeValid(.prague, &missing_requests_hash));

    var amsterdam = prague;
    amsterdam.block_access_list = &.{};
    try std.testing.expect(blockShapeValid(.amsterdam, &amsterdam));

    const exact_rlp_size = try blockRlpEncodedLen(.amsterdam, &amsterdam);
    try std.testing.expect(blockRlpSizeValid(.amsterdam, &amsterdam, exact_rlp_size));
    amsterdam.extra_data = &.{0x80};
    try std.testing.expect(!blockRlpSizeValid(.amsterdam, &amsterdam, exact_rlp_size));
}

test "stateless validator is specialized by the complete spec" {
    const custom = @import("../eth/spec.zig").amsterdam.extend(.{
        .call = .{ .base_gas = @import("../eth/spec.zig").amsterdam.call.base_gas + 1 },
    });
    const ExactValidator = Validator(custom);
    const Oracle = TrackedValidator(custom);

    comptime {
        std.debug.assert(ExactValidator.BlockStf.spec.call.base_gas == custom.call.base_gas);
        std.debug.assert(ExactValidator.BlockStf.Vm.spec.call.base_gas == custom.call.base_gas);
        std.debug.assert(ExactValidator.BlockStf.Vm.Executor.State == @import("../eth/bal.zig").ClosedState);
        std.debug.assert(Oracle.BlockStf.Vm.Executor.State == state.OpenState);
    }
}

test "stateless block errors preserve witness and body taxonomy" {
    try std.testing.expectEqual(
        block_stf.Status.invalid_witness,
        (try mapBlockError(error.InvalidWitness)).status,
    );
    try std.testing.expectEqual(
        block_stf.Status.invalid_block_body,
        (try mapBlockError(error.WithdrawalBalanceOverflow)).status,
    );
    try std.testing.expectError(error.BlockTransitionFailed, mapBlockError(error.CodeUnavailable));
}

test "revision stateless validator binds matching tracked specs" {
    const Prague = RevisionValidator(.prague);
    const Osaka = RevisionValidator(.osaka);
    const CapturingPrague = RevisionValidatorWithOptions(.prague, .{
        .vm = .{ .step_capture = true },
    });

    comptime {
        std.debug.assert(Prague.fork == .prague);
        std.debug.assert(Prague.BlockStf.spec.transaction.regular_gas_cap == null);
        std.debug.assert(Prague.BlockStf.Vm.Executor.State == state.OpenState);
        std.debug.assert(!Prague.compile_options.step_capture);
        std.debug.assert(CapturingPrague.compile_options.step_capture);
        std.debug.assert(Osaka.fork == .osaka);
        std.debug.assert(Osaka.BlockStf.spec.transaction.regular_gas_cap != null);
        std.debug.assert(Osaka.BlockStf.Vm.Executor.State == state.OpenState);
    }
}

test "custom-spec validator binds its chain and requires native options" {
    const Native = struct {
        pub fn active(_: address.Address) bool {
            return false;
        }
        pub fn execute(
            _: *@This(),
            _: anytype,
            _: execution.NativeContractCall,
        ) !execution.NativeContractStep {
            return .{ .done = .{} };
        }
    };
    const FeeChain = struct {
        pub fn Transition(comptime Engine: type, comptime Ethereum: type) type {
            _ = Engine;
            return Ethereum;
        }
    };
    const native_spec = eth_spec.osaka.extend(.{ .native_contract = Native });
    const Custom = RevisionValidatorFor(.osaka, native_spec, FeeChain, .{});
    const Default = RevisionValidatorFor(.osaka, eth_spec.osaka, Vm.ethereum_chain, .{});

    comptime {
        std.debug.assert(Custom.BlockStf.Vm.Chain == FeeChain);
        std.debug.assert(Custom.BlockStf.spec.native_contract == Native);
        // No option-less entry points, and the instance is not optional.
        std.debug.assert(@TypeOf(Custom.validate) == type);
        std.debug.assert(@TypeOf(Custom.validateWithCapture) == type);
        std.debug.assert(@FieldType(Custom.ValidationOptions, "native_contract") == *Native);
        // The Ethereum path is the same type as before.
        std.debug.assert(Default == RevisionValidator(.osaka));
        std.debug.assert(Default.ValidationOptions == Options);
    }

    var native: Native = .{};
    const result = try Custom.validateWithOptions(std.testing.allocator, .{
        .chain_id = 1,
        .block = .{
            .parent_hash = @as([32]u8, @splat(0)),
            .fee_recipient = address.Address.fromBytes(@as([20]u8, @splat(0))),
            .state_root = @as([32]u8, @splat(0)),
            .receipts_root = @as([32]u8, @splat(0)),
            .logs_bloom = @as([256]u8, @splat(0)),
            .prev_randao = 0,
            .number = 1,
            .gas_limit = 30_000_000,
            .gas_used = 0,
            .timestamp = 1,
            .extra_data = &.{},
            .base_fee_per_gas = 1,
            .block_hash = @as([32]u8, @splat(0)),
        },
        .witness = .{},
    }, .{ .native_contract = &native });
    // An Osaka block without blob fields fails its shape before execution.
    try std.testing.expectEqual(block_stf.Status.invalid_block_body, result.status);
}

test "shape rejection clears reused commit output" {
    const Amsterdam = Validator(@import("../eth/spec.zig").amsterdam);
    const invalid_block = input_mod.Block{
        .parent_hash = @as([32]u8, @splat(0)),
        .fee_recipient = address.Address.fromBytes(@as([20]u8, @splat(0))),
        .state_root = @as([32]u8, @splat(0)),
        .receipts_root = @as([32]u8, @splat(0)),
        .logs_bloom = @as([256]u8, @splat(0)),
        .prev_randao = 0,
        .number = 1,
        .gas_limit = 30_000_000,
        .gas_used = 0,
        .timestamp = 1,
        .extra_data = &.{},
        .base_fee_per_gas = 1,
        .block_hash = @as([32]u8, @splat(0)),
    };
    var output: CommitOutput = .{
        .nodes = trie.NodeUpdates.init(std.testing.allocator),
    };
    defer output.deinit();

    const result = try Amsterdam.validateWithOptions(std.testing.allocator, .{
        .chain_id = 1,
        .block = invalid_block,
        .witness = .{},
    }, .{ .commit_output = &output });

    try std.testing.expectEqual(block_stf.Status.invalid_block_body, result.status);
    try std.testing.expect(output.delta == null);
    try std.testing.expect(output.nodes == null);
}

test "stateless BAL witness precheck is an explicit Amsterdam option" {
    try std.testing.expect(!shouldPrecheckBlockAccessListState(.amsterdam, false));
    try std.testing.expect(shouldPrecheckBlockAccessListState(.amsterdam, true));
    try std.testing.expect(!shouldPrecheckBlockAccessListState(.prague, true));
}

test "recent block hash lookup rejects a missing authenticated ancestor" {
    var chain = HeaderChain{
        .headers = &.{},
        .current_number = 300,
    };
    try std.testing.expectError(error.InvalidWitness, HeaderChain.getBlockHash(&chain, 299));
    try std.testing.expectEqual(@as(?u256, null), try HeaderChain.getBlockHash(&chain, 300));
    try std.testing.expectEqual(@as(?u256, null), try HeaderChain.getBlockHash(&chain, 43));
}

test "witness node bound scales with gas and keeps a gas-free floor" {
    const floor = gas_free_witness_keys * max_witness_nodes_per_key;
    try std.testing.expectEqual(@as(usize, floor), maxWitnessStateNodes(0));
    try std.testing.expectEqual(@as(usize, floor), maxWitnessStateNodes(bal.item_cost - 1));
    try std.testing.expectEqual(
        @as(usize, floor + max_witness_nodes_per_key),
        maxWitnessStateNodes(bal.item_cost),
    );
    try std.testing.expectEqual(
        @as(usize, (60_000_000 / bal.item_cost + gas_free_witness_keys) * max_witness_nodes_per_key),
        maxWitnessStateNodes(60_000_000),
    );
    try std.testing.expectEqual(
        std.math.lossyCast(usize, (std.math.maxInt(u64) / bal.item_cost + gas_free_witness_keys) * max_witness_nodes_per_key),
        maxWitnessStateNodes(std.math.maxInt(u64)),
    );
}

test "oversized state witness is refused before any node is hashed" {
    const Amsterdam = Validator(@import("../eth/spec.zig").amsterdam);
    const block = input_mod.Block{
        .parent_hash = @as([32]u8, @splat(0)),
        .fee_recipient = address.Address.fromBytes(@as([20]u8, @splat(0))),
        .state_root = @as([32]u8, @splat(0)),
        .receipts_root = @as([32]u8, @splat(0)),
        .logs_bloom = @as([256]u8, @splat(0)),
        .prev_randao = 0,
        .number = 1,
        .gas_limit = 0,
        .gas_used = 0,
        .timestamp = 1,
        .extra_data = &.{},
        .base_fee_per_gas = 1,
        .block_hash = @as([32]u8, @splat(0)),
        .blob_gas_used = 0,
        .excess_blob_gas = 0,
        .parent_beacon_block_root = @as([32]u8, @splat(0)),
        .requests_hash = block_stf.empty_requests_hash,
        .block_access_list = &.{},
    };
    const bound = maxWitnessStateNodes(block.gas_limit);
    const nodes = try std.testing.allocator.alloc([]const u8, bound + 1);
    defer std.testing.allocator.free(nodes);
    @memset(nodes, &.{});

    // No headers either: the bound must fire before the ancestry is parsed.
    const oversized = try Amsterdam.validate(std.testing.allocator, .{
        .chain_id = 1,
        .block = block,
        .witness = .{ .state = nodes },
    });
    try std.testing.expectEqual(block_stf.Status.invalid_witness, oversized.status);

    try std.testing.expectError(error.MissingParentHeader, Amsterdam.validate(std.testing.allocator, .{
        .chain_id = 1,
        .block = block,
        .witness = .{ .state = nodes[0..bound] },
    }));
}

test "recent block hash lookup is positional over the authenticated ancestry" {
    var headers: [4]ParsedHeader = undefined;
    for (&headers, 0..) |*header, index| {
        header.* = .{
            .hash = @as([32]u8, @splat(@intCast(index + 1))),
            .parent_hash = @as([32]u8, @splat(0)),
            .state_root = @as([32]u8, @splat(0)),
            .number = 100 + index,
            .gas_limit = 0,
            .gas_used = 0,
            .timestamp = 0,
        };
    }
    var chain = HeaderChain{ .headers = &headers, .current_number = 104 };
    for (headers) |header| {
        try std.testing.expectEqual(
            @as(?u256, uint256.fromBytes32(&header.hash)),
            try HeaderChain.getBlockHash(&chain, header.number),
        );
    }
    try std.testing.expectError(error.InvalidWitness, HeaderChain.getBlockHash(&chain, 99));
    try std.testing.expectEqual(@as(?u256, null), try HeaderChain.getBlockHash(&chain, 104));

    var short = HeaderChain{ .headers = headers[0..2], .current_number = 104 };
    try std.testing.expectError(error.InvalidWitness, HeaderChain.getBlockHash(&short, 103));

    headers[2].number = 250;
    var skewed = HeaderChain{ .headers = &headers, .current_number = 104 };
    try std.testing.expectError(error.InvalidWitness, HeaderChain.getBlockHash(&skewed, 102));
}
