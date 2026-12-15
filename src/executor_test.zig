//! Executor unit tests, split from `executor.zig` to keep the engine file
//! focused. Tests exercise the module-public surface plus executor-internal
//! namespaces imported directly.

const std = @import("std");

const evmz = @import("./evm.zig");
const executor_module = @import("./executor.zig");
const execution_values = @import("./execution.zig");
const trace = @import("./trace.zig");
const transaction_runtime = @import("./transaction/runtime.zig");
const uint256 = @import("./uint256.zig");
const ExactSpec = @import("./spec.zig").Spec;
const OpenWorld = @import("./state/OpenWorld.zig");

const CaptureContext = executor_module.CaptureContext;
const TransactionExecutionStage = executor_module.TransactionExecutionStage;
const Address = evmz.Address;
const Host = evmz.Host;
const Interpreter = evmz.interpreter;
const Opcode = evmz.Opcode;
const OpenState = evmz.state.OpenState;
const prepared_code = evmz.prepared_code;
const eip7702 = executor_module.eip7702;
const ClaimPlan = @import("./eth/bal/ClaimPlan.zig").ClaimPlan;
const ParentState = @import("./eth/bal/ParentState.zig");

/// Standalone-message conveniences mirroring the executor's private
/// `runStandalone*` forms: explicit (context, message, gas) with default scope.
fn runStandalone(
    executor: anytype,
    context: execution_values.ExecutionContext,
    message: execution_values.Message,
    gas: execution_values.ExecutionGas,
) !Host.Result {
    return executor.executeStandalone(
        .{ .context = context, .message = message, .gas = gas },
        .{},
    );
}

fn runStandaloneObserved(
    executor: anytype,
    context: execution_values.ExecutionContext,
    message: execution_values.Message,
    gas: execution_values.ExecutionGas,
    observer: anytype,
) !Host.Result {
    return executor.observe(observer).executeStandalone(
        .{ .context = context, .message = message, .gas = gas },
        .{},
    );
}

fn beginCreateScope(
    executor: anytype,
    context: execution_values.ExecutionContext,
    create: execution_values.Create,
    gas: execution_values.ExecutionGas,
) !execution_values.ExecutionRequest {
    const request = execution_values.ExecutionRequest{
        .context = context,
        .message = .{ .create = create },
        .gas = gas,
    };
    try executor.beginMessageScope(request, .{});
    return request;
}

const testExecutionContext = evmz.t.defaultExecutionContext;

const DenseTransitionSummary = struct {
    account_changes: u32,
    storage_changes: u32,
    storage_wipes: u32,
    account_observations: u32,
    storage_observations: u32,
    introduced_code: bool,
    logs: usize,
    log_topic: u256,
    log_byte: u8,
};

const DenseTransitionObserver = struct {
    code_hash: [32]u8,
    summary: ?DenseTransitionSummary = null,

    pub fn observe(self: *@This(), observation: anytype) !void {
        const changes = observation.changes();
        const observations = observation.observations();
        const logs = observation.logs();
        self.summary = .{
            .account_changes = changes.accounts.len(),
            .storage_changes = changes.storage_writes.len(),
            .storage_wipes = changes.storage_wipes.len(),
            .account_observations = observations.accounts.len(),
            .storage_observations = observations.storage.len(),
            .introduced_code = changes.introducedCode(self.code_hash) != null,
            .logs = logs.len(),
            .log_topic = logs.get(0).topics[0],
            .log_byte = logs.get(0).data[0],
        };
    }
};

test "public executor binds world types and requires admitted closed state" {
    const Latest = evmz.t.Vm(.latest).?;
    const Open = evmz.Executor(Latest.spec, OpenWorld, .{});
    const Closed = evmz.Executor(Latest.spec, evmz.eth.bal.ClosedWorld, .{});
    try std.testing.expect(Open == Latest.Executor);
    try std.testing.expect(Open.State == OpenState);
    try std.testing.expect(Closed.State == evmz.eth.bal.ClosedWorld.State);
    try std.testing.expect(@typeInfo(Open.Init).@"struct".field_attrs[std.meta.fieldIndex(Open.Init, "state").?].default_value_ptr != null);
    try std.testing.expect(@typeInfo(Closed.Init).@"struct".field_attrs[std.meta.fieldIndex(Closed.Init, "state").?].default_value_ptr == null);
    var empty = Open.init(std.testing.allocator, .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(u256, 0), try empty.getBalance(evmz.addr(1)));
}

test "closed world executor matches open world checkpoint discard" {
    const Latest = evmz.t.Vm(.latest).?;
    const bal = @import("./eth/bal/model.zig");
    const target = evmz.addr(1);
    const storage_changes = [_]bal.StorageChange{.{ .block_access_index = 1, .new_value = 9 }};
    const slots = [_]bal.SlotChanges{.{ .slot = 7, .changes = &storage_changes }};
    const claims = [_]bal.AccountChanges{.{ .address = target, .storage_changes = &slots }};
    try bal.validate(&claims, .{ .transaction_count = 1 });
    const plan = try ClaimPlan.initAssumeValidated(std.testing.allocator, &claims);
    const account_records = [_]ParentState.AccountRecord{.{
        .parent = .{ .present = .{ .nonce = 1, .balance = 10 } },
    }};
    const storage_records = [_]ParentState.StorageRecord{.{
        .value = 3,
    }};

    var backing = evmz.state.MemoryStore.init(std.testing.allocator);
    defer backing.deinit();
    const backing_account = try backing.getOrCreateAccount(target);
    backing_account.account.nonce = 1;
    backing_account.account.balance = 10;
    try backing_account.storage.put(7, 3);

    var tracked = Latest.Executor.init(std.testing.allocator, .{
        .state = .{ .reader = backing.reader() },
    });
    defer tracked.deinit();
    const parent_state = try ParentState.initCopy(
        std.testing.allocator,
        &account_records,
        &storage_records,
    );
    const claim_state = try evmz.eth.bal.ClosedWorld.initState(
        std.testing.allocator,
        plan,
        parent_state,
        &.{},
    );
    const Closed = evmz.Executor(Latest.spec, evmz.eth.bal.ClosedWorld, .{});
    var claim = Closed.init(std.testing.allocator, .{ .state = claim_state });
    defer claim.deinit();

    const context = testExecutionContext(target, 100_000);
    var tracked_observer = DenseTransitionObserver{ .code_hash = @as([32]u8, @splat(0)) };
    var claim_observer = DenseTransitionObserver{ .code_hash = @as([32]u8, @splat(0)) };
    const observed_tracked = tracked.observe(&tracked_observer);
    const observed_claim = claim.observe(&claim_observer);
    try observed_tracked.beginStateTransition(context);
    defer tracked.discardStateTransition();
    try observed_claim.beginStateTransition(context);
    defer claim.discardStateTransition();

    const undeclared = evmz.addr(2);
    try claim.warmAccount(undeclared);
    try claim.warmStorage(target, 8);
    try std.testing.expect(!claim.state.isAccountWarm(.fromAddress(undeclared)));
    try std.testing.expect(!claim.state.isStorageWarm(.fromAddress(target), 8));
    try std.testing.expectError(error.UndeclaredAccount, claim.getBalance(undeclared));
    try std.testing.expectError(error.UndeclaredStorage, claim.getStorage(target, 8));
    try std.testing.expectError(error.UndeclaredAccount, claim.observeAccountAccess(undeclared));

    try std.testing.expectEqual(try tracked.getBalance(target), try claim.getBalance(target));
    try std.testing.expectEqual(try tracked.getStorage(target, 7), try claim.getStorage(target, 7));
    try tracked.addBalance(target, 5);
    try claim.addBalance(target, 5);
    try std.testing.expectEqual(try tracked.getBalance(target), try claim.getBalance(target));

    var tracked_checkpoint = tracked.checkpoint();
    defer tracked_checkpoint.deinit();
    var claim_checkpoint = claim.checkpoint();
    defer claim_checkpoint.deinit();

    const tracked_load = try tracked.state.loadStorage(.fromAddress(target), 7);
    const claim_load = try claim.state.loadStorage(.fromAddress(target), 7);
    try std.testing.expectEqual(tracked_load, claim_load);
    try std.testing.expectEqual(.cold, claim_load.access_status);
    try std.testing.expect(claim.state.isStorageWarm(.fromAddress(target), 7));
    const tracked_store = try tracked.state.storeStorage(.fromAddress(target), 7, 9);
    const claim_store = try claim.state.storeStorage(.fromAddress(target), 7, 9);
    try std.testing.expectEqual(tracked_store, claim_store);
    try std.testing.expectEqual(.warm, claim_store.access_status);
    try std.testing.expectEqual(.modified, claim_store.storage_status);
    try std.testing.expectEqual(@as(u256, 9), try claim.getStorage(target, 7));

    try tracked.addBalance(target, 7);
    try claim.addBalance(target, 7);
    try std.testing.expectEqual(try tracked.getBalance(target), try claim.getBalance(target));
    tracked_checkpoint.restore();
    claim_checkpoint.restore();
    try std.testing.expectEqual(@as(u256, 15), try tracked.getBalance(target));
    try std.testing.expectEqual(try tracked.getBalance(target), try claim.getBalance(target));
    try std.testing.expectEqual(@as(u256, 3), try claim.getStorage(target, 7));
    try std.testing.expect(!claim.state.isStorageWarm(.fromAddress(target), 7));
    try std.testing.expectEqual(.cold, (try claim.state.loadStorage(.fromAddress(target), 7)).access_status);

    tracked.discardStateTransition();
    claim.discardStateTransition();
    try observed_tracked.beginStateTransition(context);
    try observed_claim.beginStateTransition(context);
    try std.testing.expectEqual(@as(u256, 10), try tracked.getBalance(target));
    try std.testing.expectEqual(try tracked.getBalance(target), try claim.getBalance(target));
    try std.testing.expectEqual(@as(u256, 3), try tracked.getStorage(target, 7));
    try std.testing.expectEqual(try tracked.getStorage(target, 7), try claim.getStorage(target, 7));

    const replacement_code = [_]u8{0x5f};
    const replacement_hash = evmz.crypto.keccak256(&replacement_code);
    try tracked.setCode(target, &replacement_code);
    try claim.setCode(target, &replacement_code);
    try tracked.state.setTransientStorage(.fromAddress(target), 8, 12);
    try claim.state.setTransientStorage(.fromAddress(target), 8, 12);
    const topics = [_]u256{7};
    const data = [_]u8{8};
    try tracked.state.emitLog(.{ .address = target, .topics = &topics, .data = &data });
    try claim.state.emitLog(.{ .address = target, .topics = &topics, .data = &data });
    _ = try tracked.state.setStorage(.fromAddress(target), 7, 11);
    _ = try claim.state.setStorage(.fromAddress(target), 7, 11);

    tracked_observer.code_hash = replacement_hash;
    claim_observer.code_hash = replacement_hash;
    try observed_tracked.acceptStateTransition();
    try observed_claim.acceptStateTransition();
    try std.testing.expectEqualDeep(tracked_observer.summary, claim_observer.summary);
    try std.testing.expectEqual(@as(usize, 1), claim.logView().len());
    const tracked_account_change = tracked.acceptedChanges().accounts.at(0);
    const claim_account_change = claim.acceptedChanges().accounts.at(0);
    try std.testing.expectEqual(tracked_account_change.address, claim_account_change.address);
    try std.testing.expectEqualDeep(tracked_account_change.account, claim_account_change.account);
    const tracked_storage_change = tracked.acceptedChanges().storage_writes.at(0);
    const claim_storage_change = claim.acceptedChanges().storage_writes.at(0);
    try std.testing.expectEqual(tracked_storage_change.address, claim_storage_change.address);
    try std.testing.expectEqual(tracked_storage_change.key, claim_storage_change.key);
    try std.testing.expectEqual(tracked_storage_change.value, claim_storage_change.value);
}

test "executor prepareBytecode eagerly analyzes jumpdests" {
    const Latest = evmz.t.Vm(.latest).?;
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    const code = evmz.t.bytecode(.{ .PUSH1, .JUMPDEST, .JUMPDEST });
    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try std.testing.expect(bytecode.jumpdests.analyzed);
    try std.testing.expect(bytecode.isValidJumpDest(2));
    try std.testing.expect(!bytecode.isValidJumpDest(1));
}

test "executor executes prepared bytecode call transaction" {
    const Osaka = evmz.t.Vm(.osaka) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Osaka.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    const code = evmz.t.bytecode(.{ .PUSH1, 0x2a, .PUSH0, .SSTORE, .STOP });
    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 100_000,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expect(bytecode.jumpdests.analyzed);
    try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(contract, 0));
}

test "parent prepared view survives child admission" {
    const Osaka = evmz.t.Vm(.osaka) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const target = evmz.addr(0xbeef);
    const execution_context = testExecutionContext(sender, 100_000);
    const contract_code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0,  .PUSH0, .PUSH0, .PUSH0,
        .PUSH2, 0xbe,    0xef,   .GAS,   .CALL,
        .PUSH0, .SSTORE, .STOP,
    });
    const target_code = evmz.t.bytecode(.{
        .PUSH1, 0x2a,
        .PUSH0, .SSTORE,
        .STOP,
    });

    var pool = evmz.prepared_code.InMemoryPreparedPool.init(std.testing.allocator);
    defer pool.deinit();
    var executor = Osaka.Executor.init(std.testing.allocator, .{
        .prepared_code_backend = pool.backend(),
    });
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &contract_code });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &target_code });

    try executor.beginTransaction(execution_context, sender, contract);
    const first = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(100_000), 0);
    try executor.commitTransaction();

    try std.testing.expectEqual(Interpreter.Status.success, first.status());
    try std.testing.expectEqual(@as(usize, 2), pool.count());
    try std.testing.expectEqual(@as(u256, 1), try executor.getStorage(contract, 0));
    try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(target, 0));

    try executor.beginTransaction(execution_context, sender, contract);
    const second = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(100_000), 0);
    try executor.commitTransaction();

    try std.testing.expectEqual(Interpreter.Status.success, second.status());
    try std.testing.expectEqual(@as(usize, 2), pool.count());
}

test "CREATE initcode preparation remains execution-local" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);

    var pool = evmz.prepared_code.InMemoryPreparedPool.init(std.testing.allocator);
    defer pool.deinit();
    var executor = Latest.Executor.init(std.testing.allocator, .{
        .prepared_code_backend = pool.backend(),
    });
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    const request = try beginCreateScope(&executor, execution_context, .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &.{@backingInt(evmz.Opcode.STOP)},
    }, .legacy(100_000));
    const result = (try executor.executeMessage(request.message, request.gas));
    try executor.commitTransaction();

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 0), pool.count());
}

/// MSTORE8 sizes memory to 4 KiB of zero initcode; each of `creates` CREATEs
/// deploys from it. STOP pads the code to `slots` CREATEs, so contracts with
/// different counts prepare the same number of bytes.
fn createLoopCode(comptime creates: usize, comptime slots: usize) [5 + slots * 7 + 1]u8 {
    const Op = evmz.Opcode;
    var code: [5 + slots * 7 + 1]u8 = @splat(Op.STOP.toByte());
    code[0..5].* = .{ Op.PUSH0.toByte(), Op.PUSH2.toByte(), 0x0f, 0xff, Op.MSTORE8.toByte() };
    for (0..creates) |index| code[5 + index * 7 ..][0..7].* = .{
        Op.PUSH2.toByte(), 0x10,              0x00,
        Op.PUSH0.toByte(), Op.PUSH0.toByte(), Op.CREATE.toByte(),
        Op.POP.toByte(),
    };
    return code;
}

test "CREATE initcode scratch does not grow with the number of creates" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const once = evmz.addr(0xbbbb);
    const many = evmz.addr(0xcccc);
    const execution_context = testExecutionContext(sender, 10_000_000);
    // Equal code lengths keep the prepared outer code's scratch identical, so
    // the comparison sees only what the CREATEs add.
    const once_code = createLoopCode(1, 8);
    const many_code = createLoopCode(8, 8);

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });
    try evmz.t.seedExecutorAccount(&executor, once, .{ .code = &once_code });
    try evmz.t.seedExecutorAccount(&executor, many, .{ .code = &many_code });

    var capacities: [2]usize = undefined;
    for ([_]evmz.Address{ once, many }, &capacities, 0..) |contract, *capacity, nonce| {
        try executor.beginTransaction(execution_context, sender, contract);
        const result = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(10_000_000), @intCast(nonce));
        try executor.commitTransaction();
        try std.testing.expectEqual(Interpreter.Status.success, result.status());

        capacity.* = executor.prepared_code_scratch.capacity();
        for (executor.call_scratch_slots.items) |slot| capacity.* += slot.capacity();
    }
    try std.testing.expectEqual(@as(u64, 8), (try executor.getAccount(many)).?.nonce);
    try std.testing.expectEqual(capacities[0], capacities[1]);
}

const CacheInvalidatingTrace = struct {
    pool: *evmz.prepared_code.InMemoryPreparedPool,
    replay_cleared: bool = false,

    fn replay(self: *@This(), span: trace.TraceSpan) !void {
        var cursor = trace.TraceCursor.init(span);
        while (try cursor.next()) |event| switch (event) {
            .step_start => {
                if (self.replay_cleared) continue;
                try self.pool.clearRetainingCapacity();
                self.replay_cleared = true;
            },
            .frame_enter, .step_end, .frame_leave => {},
        };
    }
};

test "trace replay runs after prepared code leaves the live frame" {
    const Osaka = evmz.t.CaptureVm(.osaka) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const code = evmz.t.bytecode(.{.STOP});

    var pool = evmz.prepared_code.InMemoryPreparedPool.init(std.testing.allocator);
    defer pool.deinit();
    var executor = Osaka.Executor.init(std.testing.allocator, .{
        .prepared_code_backend = pool.backend(),
    });
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    const code_view = try executor.state.getCodeView(.fromAddress(contract));
    _ = try pool.getOrPrepare(code_view.code_hash, code_view.bytes);

    var recorder = CacheInvalidatingTrace{ .pool = &pool };
    var tape = trace.TraceTape.initGrowable(std.testing.allocator);
    defer tape.deinit();
    var capture = CaptureContext.init(std.testing.allocator, .{ .tape = &tape });
    defer capture.deinit();
    try capture.begin();
    var capture_open = true;
    defer {
        if (capture_open) capture.abort() catch {};
    }

    try executor.capture(&capture).beginTransaction(
        testExecutionContext(sender, 100_000),
        sender,
        contract,
    );
    const result = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(100_000), 0);
    try executor.commitTransaction();

    const span = (try capture.finish()).?;
    capture_open = false;
    try recorder.replay(span);
    try tape.resolve(span);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expect(recorder.replay_cleared);
    try std.testing.expectEqual(@as(usize, 0), pool.count());
}

test "executor uses caller-owned prepared artifacts through the supplied backend" {
    const Latest = evmz.t.Vm(.latest).?;
    const contract = evmz.addr(0xc0de);
    const code = evmz.t.bytecode(.{.STOP});
    const code_hash = evmz.crypto.keccak256(&code);

    var pool = evmz.prepared_code.InMemoryPreparedPool.init(std.testing.allocator);
    defer pool.deinit();
    const prepared = try pool.getOrPrepare(code_hash, &code);
    var executor = Latest.Executor.init(std.testing.allocator, .{
        .prepared_code_backend = pool.backend(),
    });
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });
    try executor.beginStateTransition(testExecutionContext(contract, 100_000));
    defer executor.discardStateTransition();

    executor.beginPreparedCodeExecution();
    defer executor.endPreparedCodeExecution();
    const resolved = try Latest.Executor.resolveExecutionCode(&executor, contract);

    try std.testing.expectEqual(prepared.bytes.ptr, resolved.bytes.ptr);
    try std.testing.expectEqual(@as(usize, 1), pool.count());
}

test "prepared execution follows current code hash without owning public code reads" {
    const Latest = evmz.t.Vm(.latest).?;
    const contract = evmz.addr(0xc0de);
    const original_code = evmz.t.bytecode(.{ .PUSH0, .STOP });
    const replacement_code = evmz.t.bytecode(.{ .PUSH1, 0x2a, .STOP });

    var pool = evmz.prepared_code.InMemoryPreparedPool.init(std.testing.allocator);
    defer pool.deinit();
    var executor = Latest.Executor.init(std.testing.allocator, .{
        .prepared_code_backend = pool.backend(),
    });
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &original_code });
    try executor.beginStateTransition(testExecutionContext(contract, 100_000));
    defer executor.discardStateTransition();

    executor.beginPreparedCodeExecution();
    var prepared_execution_open = true;
    errdefer if (prepared_execution_open) executor.endPreparedCodeExecution();
    const original_execution = try Latest.Executor.resolveExecutionCode(&executor, contract);
    const original_prepared = original_execution;
    const public_original = try executor.getCode(contract);
    try std.testing.expect(original_prepared.bytes.ptr != public_original.ptr);
    try std.testing.expectEqualSlices(u8, &original_code, public_original);

    try executor.state.setCode(.fromAddress(contract), &replacement_code);
    const replacement_execution = try Latest.Executor.resolveExecutionCode(&executor, contract);
    try std.testing.expect(replacement_execution.bytes.ptr != original_prepared.bytes.ptr);
    try std.testing.expectEqualSlices(u8, &replacement_code, replacement_execution.bytes);
    const public_replacement = try executor.getCode(contract);
    try std.testing.expectEqualSlices(u8, &replacement_code, public_replacement);

    executor.endPreparedCodeExecution();
    prepared_execution_open = false;
    executor.acceptStateTransition();
    try pool.clearRetainingCapacity();
    try std.testing.expectEqualSlices(u8, &replacement_code, public_replacement);
    try std.testing.expectEqualSlices(u8, &replacement_code, try executor.getCode(contract));
}

test "prepared caches cannot satisfy code omitted from the active witness" {
    const Latest = evmz.t.Vm(.latest).?;
    const TestTrie = struct {
        fn leafNode(allocator: std.mem.Allocator, key: []const u8, value: []const u8) ![]u8 {
            const path = try allocator.alloc(u8, key.len + 1);
            path[0] = 0x20;
            @memcpy(path[1..], key);

            var payload = evmz.rlp.Writer.alloc(allocator);
            defer payload.deinit();
            try payload.bytes(path);
            try payload.bytes(value);

            var out = evmz.rlp.Writer.alloc(allocator);
            errdefer out.deinit();
            try out.listPayload(payload.written());
            return try out.toOwnedSlice();
        }
    };
    const target = evmz.addr(0x3000);
    const account_key = evmz.eth.trie.hashedAddressKey(target);

    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const code = [_]u8{@backingInt(evmz.Opcode.STOP)};
        const code_hash = evmz.crypto.keccak256(&code);
        const account_value = try evmz.eth.trie.accountValueFrom(scratch, .{ .code_hash = code_hash });
        const state_node = try TestTrie.leafNode(scratch, &account_key, account_value);
        const nodes = [_][]const u8{state_node};
        const indexed = try evmz.eth.trie.indexWitness(scratch, &nodes);
        var witness = try evmz.stateless.WitnessReader.init(
            scratch,
            evmz.crypto.keccak256(state_node),
            indexed,
            &.{},
        );
        defer witness.deinit();

        var pool = evmz.prepared_code.InMemoryPreparedPool.init(std.testing.allocator);
        defer pool.deinit();
        var executor = Latest.Executor.init(std.testing.allocator, .{
            .state = .{ .reader = witness.reader() },
            .prepared_code_backend = pool.backend(),
        });
        defer executor.deinit();

        _ = try pool.getOrPrepare(code_hash, &code);
        try std.testing.expectError(
            error.InvalidWitness,
            Latest.Executor.resolveExecutionCode(&executor, target),
        );
    }

    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const system_prepared_code = @import("./eth/system_prepared_code.zig");
        const code_hash = evmz.crypto.keccak256(&system_prepared_code.beacon_roots_code);
        const account_value = try evmz.eth.trie.accountValueFrom(scratch, .{ .code_hash = code_hash });
        const state_node = try TestTrie.leafNode(scratch, &account_key, account_value);
        const nodes = [_][]const u8{state_node};
        const indexed = try evmz.eth.trie.indexWitness(scratch, &nodes);
        var witness = try evmz.stateless.WitnessReader.init(
            scratch,
            evmz.crypto.keccak256(state_node),
            indexed,
            &.{},
        );
        defer witness.deinit();

        var executor = Latest.Executor.init(std.testing.allocator, .{
            .state = .{ .reader = witness.reader() },
            .prepared_code_backend = system_prepared_code.backend(),
        });
        defer executor.deinit();

        try std.testing.expectError(
            error.InvalidWitness,
            executor.executeSystemCall(
                testExecutionContext(evmz.addr(1), 100_000),
                evmz.addr(1),
                target,
                &.{},
                .legacy(100_000),
            ),
        );
    }
}

test "executor executeMessage dispatches top-level call" {
    const Osaka = evmz.t.Vm(.osaka) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Osaka.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &.{ 0x60, 0x2a, 0x5f, 0x55, 0x00 } });

    try executor.beginTransaction(execution_context, sender, contract);
    const result = (try executor.executeMessage(.{ .call = .{
        .sender = sender,
        .recipient = contract,
    } }, .legacy(100_000)));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(contract, 0));
}

test "system call preserves parent stack across nested frame growth" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x1111);
    const parent = evmz.addr(0xaaaa);
    const child = evmz.addr(0xbbbb);
    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, parent, .{ .code = &evmz.t.bytecode(.{
        .PUSH1,  0x7b,
        .PUSH0,  .PUSH0,
        .PUSH0,  .PUSH0,
        .PUSH0,  .PUSH2,
        0xbb,    0xbb,
        .PUSH2,  0xff,
        0xff,    .CALL,
        .POP,    .PUSH0,
        .SSTORE, .STOP,
    }) });

    try evmz.t.seedExecutorAccount(&executor, child, .{ .code = &evmz.t.bytecode(.{
        .PUSH1,  0x2a,
        .PUSH1,  0x01,
        .SSTORE, .STOP,
    }) });

    const result = try executor.executeSystemCall(
        testExecutionContext(sender, 200_000),
        sender,
        parent,
        &.{},
        .legacy(200_000),
    );

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 0x7b), try executor.getStorage(parent, 0));
    try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(child, 1));
}

test "exact spec drives call base gas" {
    if (comptime !evmz.t.forkEnabled(.frontier)) return error.SkipZigTest;
    const Frontier = evmz.t.Vm(.frontier) orelse return error.SkipZigTest;
    const ExpensiveCall = evmz.t.CustomVm(.frontier, .{
        .call = .{ .base_gas = evmz.eth.frontier.call.base_gas + 5 },
    }) orelse return error.SkipZigTest;

    const default_gas_left = try executeNestedBalanceCall(Frontier.spec);
    const custom_gas_left = try executeNestedBalanceCall(ExpensiveCall.spec);

    try std.testing.expectEqual(default_gas_left - 5, custom_gas_left);
}

test "exact spec drives top-level delegated account access" {
    const Prague = evmz.t.Vm(.prague) orelse return error.SkipZigTest;
    const overrides = struct {
        fn topLevelDelegatedAccountAccess(
            input: evmz.execution.TopLevelDelegatedAccountAccessInput,
        ) ?evmz.execution.DelegatedAccountAccess {
            _ = input;
            return .{ .status = .cold, .gas = 7 };
        }
    };
    const ExpensiveTopLevelDelegatedAccess = evmz.t.CustomVm(.prague, .{
        .call = .{ .topLevelDelegatedAccountAccess = overrides.topLevelDelegatedAccountAccess },
    }) orelse return error.SkipZigTest;

    const default_gas_left = try executeTopLevelDelegatedCall(Prague.spec);
    const custom_gas_left = try executeTopLevelDelegatedCall(ExpensiveTopLevelDelegatedAccess.spec);

    try std.testing.expectEqual(default_gas_left - 7, custom_gas_left);
}

test "top-level delegated target is a semantic account access" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0x1111);
    const authority = evmz.addr(0x2222);
    const target = evmz.addr(0x3333);
    const Observer = struct {
        target: Address,
        found: bool = false,

        pub fn observe(self: *@This(), observation: anytype) !void {
            const accounts = observation.observations().accounts;
            var index: u32 = 0;
            while (index < accounts.len()) : (index += 1) {
                const record = accounts.at(index);
                if (evmz.Address.eql(record.address, self.target)) {
                    try std.testing.expect(record.observation.semantic_access);
                    self.found = true;
                }
            }
        }
    };

    var observer = Observer{ .target = target };
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    var delegation_code: [eip7702.delegation_code_len]u8 = undefined;
    eip7702.writeDelegationCode(&delegation_code, target);
    try evmz.t.seedExecutorAccount(&executor, authority, .{ .code = &delegation_code });
    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &.{evmz.Opcode.STOP.toByte()} });

    const result = (try runStandaloneObserved(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{
            .sender = sender,
            .recipient = authority,
        } },
        .legacy(100_000),
        &observer,
    ));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expect(observer.found);
}

test "delegated target is observed before insufficient call balance" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0x1111);
    const parent = evmz.addr(0x2222);
    const authority = evmz.addr(0x3333);
    const target = evmz.addr(0x4444);
    const Observer = struct {
        target: Address,
        found: bool = false,

        pub fn observe(self: *@This(), observation: anytype) !void {
            const accounts = observation.observations().accounts;
            var index: u32 = 0;
            while (index < accounts.len()) : (index += 1) {
                const record = accounts.at(index);
                if (!evmz.Address.eql(record.address, self.target)) continue;
                try std.testing.expect(record.observation.semantic_access);
                try std.testing.expect(record.observation.code_read);
                self.found = true;
            }
        }
    };

    var observer = Observer{ .target = target };
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    const parent_code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0, .PUSH0, .PUSH0, .PUSH1, 0x01, .PUSH2, 0x33, 0x33, .GAS, .CALL, .STOP,
    });
    var delegation_code: [eip7702.delegation_code_len]u8 = undefined;
    eip7702.writeDelegationCode(&delegation_code, target);
    try evmz.t.seedExecutorAccount(&executor, parent, .{ .code = &parent_code });
    try evmz.t.seedExecutorAccount(&executor, authority, .{ .code = &delegation_code });
    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &.{evmz.Opcode.STOP.toByte()} });

    const result = (try runStandaloneObserved(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{
            .sender = sender,
            .recipient = parent,
        } },
        .legacy(100_000),
        &observer,
    ));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expect(observer.found);
}

test "top-level call code resolution reuses one traced view" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0x1111);
    const recipient = evmz.addr(0x2222);
    var observations = CodeObservation{
        .required = recipient,
        .expected_code_reads = 1,
    };
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    try evmz.t.seedExecutorAccount(&executor, recipient, .{ .code = &.{evmz.Opcode.STOP.toByte()} });

    const result = (try runStandaloneObserved(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{
            .sender = sender,
            .recipient = recipient,
        } },
        .legacy(100_000),
        &observations,
    ));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 1), observations.calls);
}

test "top-level delegated access failure does not read target code" {
    const overrides = struct {
        fn topLevelDelegatedAccountAccess(
            input: evmz.execution.TopLevelDelegatedAccountAccessInput,
        ) ?evmz.execution.DelegatedAccountAccess {
            _ = input;
            return .{ .status = .cold, .gas = 100_001 };
        }
    };
    const ExpensiveTopLevelDelegatedAccess = evmz.t.CustomVm(.prague, .{
        .call = .{ .topLevelDelegatedAccountAccess = overrides.topLevelDelegatedAccountAccess },
    }) orelse return error.SkipZigTest;
    const ExpensiveExecutor = ExpensiveTopLevelDelegatedAccess.Executor;
    const sender = evmz.addr(0x1111);
    const authority = evmz.addr(0x2222);
    const target = evmz.addr(0x3333);
    var observations = CodeObservation{
        .required = authority,
        .forbidden = target,
        .expected_code_reads = 1,
    };
    var executor = ExpensiveExecutor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    var delegation_code: [eip7702.delegation_code_len]u8 = undefined;
    eip7702.writeDelegationCode(&delegation_code, target);
    try evmz.t.seedExecutorAccount(&executor, authority, .{ .code = &delegation_code });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &.{evmz.Opcode.STOP.toByte()} });

    const result = (try runStandaloneObserved(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{
            .sender = sender,
            .recipient = authority,
        } },
        .legacy(100_000),
        &observations,
    ));

    try std.testing.expectEqual(Interpreter.Status.out_of_gas, result.status());
    try std.testing.expectEqual(@as(usize, 1), observations.calls);
}

test "exact spec drives top-frame value transfer state gas" {
    const Prague = evmz.t.Vm(.prague) orelse return error.SkipZigTest;
    const overrides = struct {
        fn topFrameValueTransferStateGas(
            input: evmz.execution.TopFrameValueTransferInput,
        ) i64 {
            return if (input.creates_account) 9 else 0;
        }
    };
    const ExpensiveTopFrameValueTransfer = evmz.t.CustomVm(.prague, .{
        .call = .{ .topFrameValueTransferStateGas = overrides.topFrameValueTransferStateGas },
    }) orelse return error.SkipZigTest;

    const default_result = try executeTopFrameValueTransfer(Prague.spec);
    const custom_result = try executeTopFrameValueTransfer(ExpensiveTopFrameValueTransfer.spec);

    try std.testing.expectEqual(default_result.gas_left - 9, custom_result.gas_left);
    try std.testing.expectEqual(@as(i64, 9), custom_result.state_gas_spent);
    try std.testing.expectEqual(@as(i64, 9), custom_result.state_gas_from_gas_left);
}

test "exact spec drives empty call recipient touching" {
    const SpuriousDragon = evmz.t.Vm(.spurious_dragon) orelse return error.SkipZigTest;
    const TouchEmptyCallRecipient = evmz.t.CustomVm(.spurious_dragon, .{
        .call = .{ .touches_empty_recipient = true },
    }) orelse return error.SkipZigTest;

    try std.testing.expect(!try emptyCallRecipientMaterialized(SpuriousDragon.spec));
    try std.testing.expect(try emptyCallRecipientMaterialized(TouchEmptyCallRecipient.spec));
}

test "top-level empty call recipient follows EIP-161 fork boundary" {
    const Frontier = evmz.t.Vm(.frontier) orelse return error.SkipZigTest;
    const SpuriousDragon = evmz.t.Vm(.spurious_dragon) orelse return error.SkipZigTest;

    try std.testing.expect(try topLevelEmptyCallRecipientMaterialized(Frontier.spec));
    try std.testing.expect(!try topLevelEmptyCallRecipientMaterialized(SpuriousDragon.spec));
}

test "exact spec drives child call gas forwarding" {
    const Frontier = evmz.t.Vm(.frontier) orelse return error.SkipZigTest;
    const overrides = struct {
        fn childGas(input: evmz.execution.ChildGasInput) evmz.execution.ChildGas {
            _ = input;
            return .{ .gas = 0 };
        }
    };
    const ZeroChildGas = evmz.t.CustomVm(.frontier, .{
        .call = .{ .childGas = overrides.childGas },
    }) orelse return error.SkipZigTest;

    try std.testing.expectEqual(@as(u256, 1), try executeCallResultStore(Frontier.spec));
    try std.testing.expectEqual(@as(u256, 0), try executeCallResultStore(ZeroChildGas.spec));
}

test "exact spec drives create initcode word gas" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const overrides = struct {
        fn createInitCodeWordGas(is_create2: bool) i64 {
            _ = is_create2;
            return 1_000_000;
        }
    };
    const ExpensiveCreateInitCode = evmz.t.CustomVm(.cancun, .{
        .create = .{ .initcodeWordGas = overrides.createInitCodeWordGas },
    }) orelse return error.SkipZigTest;

    try std.testing.expectEqual(Interpreter.Status.success, try executeCreateOpcodeStatus(Cancun.spec));
    try std.testing.expectEqual(Interpreter.Status.out_of_gas, try executeCreateOpcodeStatus(ExpensiveCreateInitCode.spec));
}

fn executeCreateOpcodeStatus(comptime spec: ExactSpec) !Interpreter.Status {
    const sender = evmz.addr(0x1111);
    const contract = evmz.addr(0xaaaa);
    const code = evmz.t.bytecode(.{
        .PUSH7, 0x36,    .PUSH0, .MSTORE8, 0x60,   0x01, .PUSH0, .RETURN,
        .PUSH0, .MSTORE, .PUSH1, 0x07,     .PUSH1, 0x19, .PUSH0, .CREATE,
        .STOP,
    });

    const Exec = executor_module.ExecutorType(spec, OpenWorld, .{});
    var executor = Exec.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    return (try runStandalone(&executor, testExecutionContext(sender, 100_000), .{ .call = .{
        .sender = sender,
        .recipient = contract,
    } }, .legacy(100_000))).status();
}

fn executeCallResultStore(comptime spec: ExactSpec) !u256 {
    const sender = evmz.addr(0x1111);
    const parent = evmz.addr(0xaaaa);
    const target = evmz.addr(0xbbbb);
    const Exec = executor_module.ExecutorType(spec, OpenWorld, .{});
    var executor = Exec.init(std.testing.allocator, .{});
    defer executor.deinit();

    try putFundedSender(&executor, sender);

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &evmz.t.bytecode(.{ .PUSH1, 0x00, .BALANCE, .STOP }) });

    const parent_code = evmz.t.bytecode(.{
        .PUSH1, 0x00,   .PUSH1, 0x00,    .PUSH1, 0x00,   .PUSH1, 0x00,
        .PUSH1, 0x00,   .PUSH2, 0xbb,    0xbb,   .PUSH2, 0xff,   0xff,
        .CALL,  .PUSH1, 0x00,   .SSTORE, .STOP,
    });
    try evmz.t.seedExecutorAccount(&executor, parent, .{ .code = &parent_code });

    const result = (try runStandalone(&executor, testExecutionContext(sender, 100_000), .{ .call = .{
        .sender = sender,
        .recipient = parent,
    } }, .legacy(100_000)));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    return executor.getStorage(parent, 0);
}

fn executeTopLevelDelegatedCall(comptime spec: ExactSpec) !i64 {
    const sender = evmz.addr(0x1111);
    const authority = evmz.addr(0x2222);
    const target = evmz.addr(0x3333);
    const execution_context = testExecutionContext(sender, 100_000);

    const Exec = executor_module.ExecutorType(spec, OpenWorld, .{});
    var executor = Exec.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    var delegation_code: [eip7702.delegation_code_len]u8 = undefined;
    eip7702.writeDelegationCode(&delegation_code, target);
    try evmz.t.seedExecutorAccount(&executor, authority, .{ .code = &delegation_code });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &.{evmz.Opcode.STOP.toByte()} });

    const result = (try runStandalone(&executor, execution_context, .{ .call = .{
        .sender = sender,
        .recipient = authority,
    } }, .legacy(100_000)));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    return result.gas_left;
}

const CodeObservation = struct {
    required: Address,
    forbidden: ?Address = null,
    expected_code_reads: u32,
    calls: usize = 0,

    pub fn observe(
        self: *@This(),
        observation: anytype,
    ) !void {
        self.calls += 1;
        const view = observation.observations();
        var code_reads: u32 = 0;
        var required_found = false;
        var index: u32 = 0;
        while (index < view.accounts.len()) : (index += 1) {
            const record = view.accounts.at(index);
            if (!record.observation.code_read) continue;
            code_reads += 1;
            if (evmz.Address.eql(record.address, self.required)) {
                required_found = true;
            }
            if (self.forbidden) |forbidden| {
                try std.testing.expect(!evmz.Address.eql(record.address, forbidden));
            }
        }

        try std.testing.expect(required_found);
        try std.testing.expectEqual(self.expected_code_reads, code_reads);
    }
};

const TopFrameValueTransferResult = struct {
    gas_left: i64,
    state_gas_spent: i64,
    state_gas_from_gas_left: i64,
};

fn executeTopFrameValueTransfer(comptime spec: ExactSpec) !TopFrameValueTransferResult {
    const sender = evmz.addr(0x1111);
    const recipient = evmz.addr(0x2222);
    const execution_context = testExecutionContext(sender, 100_000);

    const Exec = executor_module.ExecutorType(spec, OpenWorld, .{});
    var executor = Exec.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    const result = (try runStandalone(&executor, execution_context, .{ .call = .{
        .sender = sender,
        .recipient = recipient,
        .value = 1,
    } }, .legacy(100_000)));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    return .{
        .gas_left = result.gas_left,
        .state_gas_spent = result.state_gas_spent,
        .state_gas_from_gas_left = result.state_gas_from_gas_left,
    };
}

fn emptyCallRecipientMaterialized(comptime spec: ExactSpec) !bool {
    const sender = evmz.addr(0x1111);
    const contract = evmz.addr(0x2222);
    const recipient = evmz.addr(0x3333);
    const execution_context = testExecutionContext(sender, 100_000);
    const code = evmz.t.bytecode(.{
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH2, 0x33,
        0x33,   .PUSH2,
        0x27,   0x10,
        .CALL,  .POP,
        .STOP,
    });

    const Exec = executor_module.ExecutorType(spec, OpenWorld, .{});
    var executor = Exec.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    const result = (try runStandalone(&executor, execution_context, .{ .call = .{
        .sender = sender,
        .recipient = contract,
    } }, .legacy(100_000)));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    return executor.state.accountExists(.fromAddress(recipient));
}

fn topLevelEmptyCallRecipientMaterialized(comptime spec: ExactSpec) !bool {
    const sender = evmz.addr(0x1111);
    const recipient = evmz.addr(0x3333);
    const Exec = executor_module.ExecutorType(spec, OpenWorld, .{});
    var executor = Exec.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    const result = try runStandalone(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{ .sender = sender, .recipient = recipient } },
        .legacy(100_000),
    );

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    return executor.state.accountExists(.fromAddress(recipient));
}

fn executeNestedBalanceCall(comptime spec: ExactSpec) !i64 {
    const Exec = executor_module.ExecutorType(spec, OpenWorld, .{});
    const sender = evmz.addr(0x1111);
    const parent = evmz.addr(0xaaaa);
    const target = evmz.addr(0xbbbb);
    var executor = Exec.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &evmz.t.bytecode(.{ .PUSH1, 0x00, .BALANCE, .STOP }) });

    const parent_code = evmz.t.bytecode(.{
        .PUSH1, 0x00,  .PUSH1, 0x00, .PUSH1, 0x00,   .PUSH1, 0x00,
        .PUSH1, 0x00,  .PUSH2, 0xbb, 0xbb,   .PUSH2, 0xff,   0xff,
        .CALL,  .STOP,
    });
    var bytecode = try executor.prepareBytecode(&parent_code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, parent);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = parent,
        .gas = 100_000,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    return result.gas_left;
}

test "recursive call bomb unwinds with iterative call runtime" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const execution_context = testExecutionContext(sender, 1_000_000);
    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    const code = evmz.t.bytecode(.{
        .PUSH1,  0x01,
        .PUSH1,  0x00,
        .SLOAD,  .ADD,
        .PUSH1,  0x00,
        .SSTORE, .PUSH1,
        0x00,    .PUSH1,
        0x00,    .PUSH1,
        0x00,    .PUSH1,
        0x00,    .PUSH1,
        0x00,    .ADDRESS,
        .PUSH1,  0xe0,
        .GAS,    .SUB,
        .CALL,   .PUSH1,
        0x01,    .SSTORE,
        .STOP,
    });
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 20_000_000, .code = &code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 979_000,
        .value = 100_000,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 0x12), try executor.getStorage(contract, 0));
    try std.testing.expectEqual(@as(u256, 1), try executor.getStorage(contract, 1));
}

test "iterative call runtime preserves precompile output" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    const code = evmz.t.bytecode(.{
        .PUSH1,  0x2a,
        .PUSH1,  0x00,
        .MSTORE, .PUSH1,
        0x20,    .PUSH1,
        0x00,    .PUSH1,
        0x20,    .PUSH1,
        0x00,    .PUSH1,
        0x00,    .PUSH1,
        0x04,    .PUSH2,
        0x27,    0x10,
        .CALL,   .POP,
        .PUSH1,  0x20,
        .PUSH1,  0x00,
        .RETURN,
    });
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 90_000,
        .value = 0,
    });

    var expected: [32]u8 = @splat(0);
    expected[31] = 0x2a;
    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqualSlices(u8, &expected, result.output_data);
}

test "top-level call transaction executes precompile recipient" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const precompile = evmz.precompile.Contract.identity.toAddress();
    const execution_context = testExecutionContext(sender, 100_000);
    const input = [_]u8{ 0xde, 0xad };
    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try executor.beginTransaction(execution_context, sender, precompile);
    const result = try executor.executeCallTransaction(sender, precompile, &input, .legacy(1000), 7);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(i64, 982), result.gas_left);
    try std.testing.expectEqualSlices(u8, &input, result.output_data);
    try std.testing.expectEqual(@as(u256, 999_993), executor.cachedAccount(sender).?.balance);
    try std.testing.expectEqual(@as(u256, 7), executor.cachedAccount(precompile).?.balance);
}

test "legacy precompile calls materialize touched empty account until Spurious Dragon" {
    const Frontier = evmz.t.Vm(.frontier) orelse return error.SkipZigTest;
    const SpuriousDragon = evmz.t.Vm(.spurious_dragon) orelse return error.SkipZigTest;
    try expectLegacyPrecompileCall(Frontier, true, 64_922);
    try expectLegacyPrecompileCall(SpuriousDragon, false, 89_262);
}

fn expectLegacyPrecompileCall(
    comptime ExactVm: type,
    materialized: bool,
    gas_left: i64,
) !void {
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const precompile = evmz.precompile.Contract.identity.toAddress();
    const code = evmz.t.bytecode(.{
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x04,
        .PUSH2, 0x27,
        0x10,   .CALL,
        .POP,   .STOP,
    });
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = ExactVm.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 90_000,
        .value = 0,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(gas_left, result.gas_left);
    try std.testing.expectEqual(materialized, executor.cachedAccount(precompile) != null);
}

test "prepared call transaction calls to empty account succeed" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const execution_context = testExecutionContext(sender, 100_000);
    const code = evmz.t.bytecode(.{
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH2, 0x12,
        0x34,   .GAS,
        .CALL,  .PUSH1,
        0x00,   .SSTORE,
        .STOP,
    });

    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 90_000,
        .value = 0,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 1), try executor.getStorage(contract, 0));
}

test "iterative CALLCODE writes target code in caller storage" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const target = evmz.addr(0xbeef);
    const execution_context = testExecutionContext(sender, 100_000);
    const code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0, .PUSH0, .PUSH0, .PUSH0,
        .PUSH2, 0xbe,   0xef,   .GAS,   .CALLCODE,
        .STOP,
    });
    const target_code = evmz.t.bytecode(.{
        .PUSH1, 0xcc,
        .PUSH0, .SSTORE,
        .STOP,
    });

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &target_code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 120_000,
        .value = 0,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 0xcc), try executor.getStorage(contract, 0));
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(target, 0));
}

test "iterative DELEGATECALL preserves parent call value" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const target = evmz.addr(0xbeef);
    const execution_context = testExecutionContext(sender, 100_000);
    const code = evmz.t.bytecode(.{
        .PUSH0,        .PUSH0, .PUSH0, .PUSH0,
        .PUSH2,        0xbe,   0xef,   .GAS,
        .DELEGATECALL, .STOP,
    });
    const target_code = evmz.t.bytecode(.{
        .CALLVALUE,
        .PUSH0,
        .SSTORE,
        .STOP,
    });

    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &target_code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 120_000,
        .value = 0x2a,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(contract, 0));
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(target, 0));
}

test "iterative STATICCALL failure resumes parent with zero result" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const target = evmz.addr(0xbeef);
    const execution_context = testExecutionContext(sender, 100_000);
    const code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0,  .PUSH0,      .PUSH0,
        .PUSH2, 0xbe,    0xef,        .PUSH2,
        0x27,   0x10,    .STATICCALL, .PUSH1,
        0x01,   .SSTORE, .STOP,
    });
    const target_code = evmz.t.bytecode(.{
        .PUSH1, 0xdd,
        .PUSH0, .SSTORE,
        .STOP,
    });

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    var contract_account = evmz.state.MemoryAccount.init(std.testing.allocator);
    try contract_account.setCode(&code);
    try contract_account.storage.put(1, 0x99);
    try executor.state.seedAccount(contract, contract_account);

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &target_code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 120_000,
        .value = 0,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(contract, 1));
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(target, 0));
}

test "prepared call transaction create opcodes deploy code" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const execution_context = testExecutionContext(sender, 100_000);
    const init_code = [_]u8{ 0x36, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xf3 };
    const create_address = evmz.address.create(contract, 0);
    const create2_address = evmz.address.create2(contract, 0x2a, &init_code);
    const code = evmz.t.bytecode(.{
        .PUSH7, 0x36,     .PUSH0, .MSTORE8, 0x60,    0x01,  .PUSH0, .RETURN,
        .PUSH0, .MSTORE,  .PUSH1, 0x07,     .PUSH1,  0x19,  .PUSH0, .CREATE,
        .PUSH0, .SSTORE,  .PUSH1, 0x2a,     .PUSH1,  0x07,  .PUSH1, 0x19,
        .PUSH0, .CREATE2, .PUSH1, 0x01,     .SSTORE, .STOP,
    });

    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 300_000,
        .value = 0,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(create_address.toU256(), try executor.getStorage(contract, 0));
    try std.testing.expectEqual(create2_address.toU256(), try executor.getStorage(contract, 1));
    try std.testing.expectEqualSlices(u8, &.{0x00}, try executor.getCode(create_address));
    try std.testing.expectEqualSlices(u8, &.{0x00}, try executor.getCode(create2_address));
}

test "CREATE2 insufficient balance does not bump creator nonce" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0x0343505c9f9bda06ff73c96183434ffd23442073);
    const contract = evmz.addr(0xbba624a7e00e22fd18816e2e0e1f4f396ce3409c);
    const execution_context = testExecutionContext(sender, 100_000);
    const create2_address = evmz.address.create2(contract, 0, &.{});
    const code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0, .PUSH0, .GAS, .CREATE2, .STOP,
    });

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .nonce = 1, .code = &code });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try executor.beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 100_000,
        .value = 0,
    });

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u64, 1), executor.cachedAccount(contract).?.nonce);
    try std.testing.expect(!executor.state.isAccountWarm(.fromAddress(create2_address)));
}

test "captured runtime records nested call and create frames without generic stepping" {
    const Latest = evmz.t.CaptureVm(.latest).?;
    const sender = evmz.addr(0x371c4d94cf9ed2e0cde964a748609b7c46ec3811);
    const contract = evmz.addr(0xd83874a1c62a78b10ae86b27b59b21c4d34f6d30);
    const child = evmz.addr(0x1234);
    const execution_context = testExecutionContext(sender, 100_000);
    const create_address = evmz.address.create(contract, 0);
    const code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0, .PUSH0,  .PUSH0, .PUSH0,  .PUSH2, 0x12,     0x34,
        .GAS,   .CALL,  .POP,    .PUSH7, 0x36,    .PUSH0, .MSTORE8, 0x60,
        0x01,   .PUSH0, .RETURN, .PUSH0, .MSTORE, .PUSH1, 0x07,     .PUSH1,
        0x19,   .PUSH0, .CREATE, .STOP,
    });

    var tape = trace.TraceTape.initGrowable(std.testing.allocator);
    defer tape.deinit();
    var capture = CaptureContext.init(std.testing.allocator, .{ .tape = &tape });
    defer capture.deinit();
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000_000_000_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    try evmz.t.seedExecutorAccount(&executor, child, .{ .code = &.{@backingInt(evmz.Opcode.STOP)} });

    var bytecode = try executor.prepareBytecode(&code);
    defer bytecode.deinit(std.testing.allocator);

    try capture.begin();
    errdefer capture.abort() catch {};
    try executor.capture(&capture).beginTransaction(execution_context, sender, contract);
    const result = try executor.executePreparedCallTransaction(.{
        .bytecode = bytecode.view(),
        .sender = sender,
        .recipient = contract,
        .gas = 300_000,
        .value = 0,
    });
    const span = (try capture.finish()).?;
    defer tape.resolve(span) catch unreachable;

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 3), span.frames.len);
    try std.testing.expectEqual(trace.TraceFrameKind.root, span.frames[0].kind);
    try std.testing.expectEqual(@as(?u32, 0), span.frames[1].parent_frame_id);
    try std.testing.expectEqual(trace.TraceFrameKind.call, span.frames[1].kind);
    try std.testing.expectEqual(@as(?u32, 0), span.frames[2].parent_frame_id);
    try std.testing.expectEqual(trace.TraceFrameKind.create, span.frames[2].kind);
    for (span.frames) |frame_row| {
        try std.testing.expectEqual(trace.TraceFrameOutcome.success, frame_row.outcome);
    }

    var call_index: ?usize = null;
    var call_child_index: ?usize = null;
    var create_index: ?usize = null;
    var create_child_index: ?usize = null;
    for (span.steps, 0..) |step, index| {
        if (step.frame_id == 0 and step.opcode == @backingInt(evmz.Opcode.CALL)) call_index = index;
        if (step.frame_id == 1) call_child_index = index;
        if (step.frame_id == 0 and step.opcode == @backingInt(evmz.Opcode.CREATE)) create_index = index;
        if (step.frame_id == 2) create_child_index = index;
    }
    try std.testing.expect(call_index.? < call_child_index.?);
    try std.testing.expect(create_index.? < create_child_index.?);
    try std.testing.expect(span.steps[call_index.?].pc_next > span.steps[call_index.?].pc);
    try std.testing.expect(span.steps[create_index.?].pc_next > span.steps[create_index.?].pc);

    var replay = StepOrderRecorder{};
    try replay.consume(span);
    const replay_call_start = replay.firstIndex(.start, .CALL, 0).?;
    const replay_call_end = replay.firstIndex(.end, .CALL, 0).?;
    try std.testing.expect(replay.hasDepthStartBetween(1, replay_call_start, replay_call_end));
    try std.testing.expectEqual(@as(u256, 1), replay.events[replay_call_end].stack_top.?);
    const replay_create_start = replay.firstIndex(.start, .CREATE, 0).?;
    const replay_create_end = replay.firstIndex(.end, .CREATE, 0).?;
    try std.testing.expect(replay.hasDepthStartBetween(1, replay_create_start, replay_create_end));
    try std.testing.expectEqual(create_address.toU256(), replay.events[replay_create_end].stack_top.?);
}

test "captured span is inspectable before executed transaction resolution" {
    const Osaka = evmz.t.CaptureVm(.osaka) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Osaka.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &.{ 0x60, 0x2a, 0x5f, 0x55, 0x00 } });

    var tape = trace.TraceTape.initGrowable(std.testing.allocator);
    defer tape.deinit();
    var capture = CaptureContext.init(std.testing.allocator, .{ .tape = &tape });
    defer capture.deinit();
    const request_value = execution_values.ExecutionRequest{
        .context = execution_context,
        .message = .{ .call = .{
            .sender = sender,
            .recipient = contract,
        } },
        .gas = .legacy(100_000),
    };
    try capture.begin();
    try transaction_runtime.begin(&executor, .{ .captured = &capture });
    errdefer transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request_value, .{});
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    const result = try executor.executeTransactionRequest(request_value);
    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try executor.finalizeExecution();
    const executed = Osaka.Executor.Executed(void){
        .executor = &executor,
        .generation = transaction_runtime.finish(&executor),
        .output_value = {},
    };
    defer executed.discardIfCurrent();

    const span = (try capture.finish()).?;
    try std.testing.expect(span.steps.len > 0);
    try std.testing.expectEqual(@as(u8, @backingInt(evmz.Opcode.SSTORE)), span.steps[2].opcode);
    try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(contract, 0));

    executed.discard();
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(contract, 0));
    try tape.resolve(span);
}

test "active transaction owns rollback before pending state" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const recipient = evmz.addr(0xbbbb);
    const request = execution_values.ExecutionRequest{
        .context = .{
            .chain = .{ .chain_id = 1 },
            .transaction = .{ .origin = sender },
        },
        .message = .{ .call = .{
            .sender = sender,
            .recipient = recipient,
        } },
        .gas = .legacy(100_000),
    };
    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try transaction_runtime.begin(&executor, .normal);
    errdefer transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request, .{});
    const first_generation = executor.attempt.?.owner.transaction.generation;
    try executor.state.addBalance(.fromAddress(sender), 9);
    try std.testing.expectEqual(@as(u256, 9), try executor.getBalance(sender));

    transaction_runtime.discard(&executor);
    try std.testing.expectEqual(@as(u256, 0), try executor.getBalance(sender));
    try std.testing.expect(!executor.hasCurrentTransaction());

    try transaction_runtime.begin(&executor, .normal);
    errdefer transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request, .{});
    defer transaction_runtime.discard(&executor);
    try std.testing.expect(first_generation != executor.attempt.?.owner.transaction.generation);
}

test "active transaction finishes into pending state" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const recipient = evmz.addr(0xbbbb);
    const request = execution_values.ExecutionRequest{
        .context = .{
            .chain = .{ .chain_id = 1 },
            .transaction = .{ .origin = sender },
        },
        .message = .{ .call = .{
            .sender = sender,
            .recipient = recipient,
        } },
        .gas = .legacy(100_000),
    };
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try transaction_runtime.begin(&executor, .normal);
    errdefer transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request, .{});
    try executor.state.addBalance(.fromAddress(sender), 7);
    const executed = Latest.Executor.Executed(void){
        .executor = &executor,
        .generation = transaction_runtime.finish(&executor),
        .output_value = {},
    };
    executed.accept();
    try std.testing.expectEqual(@as(u256, 7), try executor.getBalance(sender));
    try std.testing.expect(!executor.hasCurrentTransaction());
}

test "multi-root transaction preserves committed roots and isolates failed roots" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const Runtime = struct { marker: u8 };
    const sender = evmz.addr(0xaaaa);
    const first_contract = evmz.addr(0x1111);
    const second_contract = evmz.addr(0x2222);
    const failed_contract = evmz.addr(0x3333);
    const first_origin = evmz.addr(0xaaaa_0001);
    const second_origin = evmz.addr(0xaaaa_0002);
    const failed_origin = evmz.addr(0xaaaa_0003);
    const first_code = evmz.t.bytecode(.{
        .PUSH1, 1,      .PUSH0, .SSTORE,
        .PUSH1, 1,      .PUSH0, .TSTORE,
        .PUSH0, .PUSH0, .LOG0,  .STOP,
    });
    const second_code = evmz.t.bytecode(.{
        .ORIGIN, .PUSH0,  .SSTORE,
        .PUSH0,  .TLOAD,  .PUSH1,
        1,       .SSTORE, .PUSH0,
        .PUSH0,  .LOG0,   .STOP,
    });
    const failed_code = evmz.t.bytecode(.{
        .ORIGIN, .PUSH0, .SSTORE,
        .PUSH1,  3,      .PUSH0,
        .TSTORE, .PUSH0, .PUSH0,
        .LOG0,   .PUSH0, .PUSH0,
        .REVERT,
    });

    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, first_contract, .{ .code = &first_code });
    try evmz.t.seedExecutorAccount(&executor, second_contract, .{ .code = &second_code });
    try evmz.t.seedExecutorAccount(&executor, failed_contract, .{ .code = &failed_code });

    var runtime = Runtime{ .marker = 7 };
    const session_context = execution_values.ExecutionContext{
        .chain = .{ .chain_id = 1 },
        .transaction = .{
            .origin = first_origin,
            .extension = .init(&runtime),
        },
    };
    try transaction_runtime.begin(&executor, .normal);
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    try transaction_runtime.beginRootSession(&executor, session_context, .{});

    const first = try transaction_runtime.runRoot(&executor, .{
        .context = session_context,
        .message = .{ .call = .{
            .sender = sender,
            .recipient = first_contract,
        } },
        .gas = .legacy(100_000),
    }, .{});
    try std.testing.expectEqual(Interpreter.Status.success, first.result.status());
    try std.testing.expectEqual(@as(u256, 1), try executor.getStorage(first_contract, 0));
    try std.testing.expectEqual(@as(u256, 1), executor.state.getTransientStorage(.fromAddress(first_contract), 0));
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(first_contract)));
    try std.testing.expectEqual(@as(usize, 1), executor.logView().len());

    var second_context = session_context;
    second_context.transaction.origin = second_origin;
    const second = try transaction_runtime.runRoot(&executor, .{
        .context = second_context,
        .message = .{ .call = .{
            .sender = sender,
            .recipient = second_contract,
        } },
        .gas = .legacy(100_000),
    }, .{});
    try std.testing.expectEqual(Interpreter.Status.success, second.result.status());
    try std.testing.expectEqual(second_origin.toU256(), try executor.getStorage(second_contract, 0));
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(second_contract, 1));
    try std.testing.expectEqual(@as(u256, 0), executor.state.getTransientStorage(.fromAddress(first_contract), 0));
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(first_contract)));
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(second_contract)));
    try std.testing.expectEqual(@as(usize, 2), executor.logView().len());
    try std.testing.expect(executor.execution_context.?.transaction.extension.get(Runtime).? == &runtime);

    var failed_context = session_context;
    failed_context.transaction.origin = failed_origin;
    const failed = try transaction_runtime.runRoot(&executor, .{
        .context = failed_context,
        .message = .{ .call = .{
            .sender = sender,
            .recipient = failed_contract,
        } },
        .gas = .legacy(100_000),
    }, .{});
    try std.testing.expectEqual(Interpreter.Status.revert, failed.result.status());
    try std.testing.expect(!executor.state.isAccountWarm(.fromAddress(failed_contract)));
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(failed_contract, 0));
    try std.testing.expectEqual(@as(u256, 0), executor.state.getTransientStorage(.fromAddress(failed_contract), 0));
    try std.testing.expectEqual(@as(u256, 1), try executor.getStorage(first_contract, 0));
    try std.testing.expectEqual(second_origin.toU256(), try executor.getStorage(second_contract, 0));
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(first_contract)));
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(second_contract)));
    try std.testing.expectEqual(@as(usize, 2), executor.logView().len());

    // Each root's range covers only the logs it kept.
    const logs = executor.logView();
    try std.testing.expectEqual(@as(usize, 1), logs.slice(first.log_range).len());
    try std.testing.expectEqual(first_contract, logs.slice(first.log_range).get(0).address);
    try std.testing.expectEqual(@as(usize, 1), logs.slice(second.log_range).len());
    try std.testing.expectEqual(second_contract, logs.slice(second.log_range).get(0).address);
    try std.testing.expectEqual(@as(usize, 0), logs.slice(failed.log_range).len());
}

test "multi-root entry policy charges target access without warming the caller" {
    const Latest = evmz.t.Vm(.latest).?;
    const entry_point = evmz.addr(0xeeee);
    const session_warm = evmz.addr(0xaaaa);
    const target = evmz.addr(0x1111);
    const failed_target = evmz.addr(0x2222);
    const out_of_gas_target = evmz.addr(0x3333);
    const delegated_target = evmz.addr(0x4444);
    const context = execution_values.ExecutionContext{
        .chain = .{ .chain_id = 1 },
        .transaction = .{ .origin = entry_point },
    };
    const revert_code = evmz.t.bytecode(.{ .PUSH0, .PUSH0, .REVERT });
    const warm_cost: u64 = @intCast(Latest.spec.call.base_gas);
    const cold_cost: u64 = warm_cost + @as(u64, @intCast(Latest.spec.call.cold_account_access_gas.?));

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, target, .{});
    try evmz.t.seedExecutorAccount(&executor, failed_target, .{ .code = &revert_code });
    try evmz.t.seedExecutorAccount(&executor, out_of_gas_target, .{});
    const delegation = [_]u8{ 0xef, 0x01, 0x00 } ++ evmz.addr(0x5555).bytes;
    try evmz.t.seedExecutorAccount(&executor, delegated_target, .{ .code = &delegation });

    try transaction_runtime.begin(&executor, .normal);
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    try transaction_runtime.beginRootSession(&executor, context, .{
        .initial_warm_set = .{ .accounts = &.{session_warm} },
    });
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(session_warm)));
    try std.testing.expect(!executor.state.isAccountWarm(.fromAddress(target)));

    const cold = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = entry_point, .recipient = target } },
        .gas = .legacy(10_000),
    }, .{ .access = .charge_call_target });
    try std.testing.expectEqual(Interpreter.Status.success, cold.result.status());
    try std.testing.expectEqual(@as(i64, @intCast(10_000 - cold_cost)), cold.result.gas_left);
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(target)));
    try std.testing.expect(!executor.state.isAccountWarm(.fromAddress(entry_point)));

    const warm = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = entry_point, .recipient = target } },
        .gas = .legacy(10_000),
    }, .{ .access = .charge_call_target });
    try std.testing.expectEqual(@as(i64, @intCast(10_000 - warm_cost)), warm.result.gas_left);

    // A failed root's access charge rolls back with it.
    const failed = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = entry_point, .recipient = failed_target } },
        .gas = .legacy(10_000),
    }, .{ .access = .charge_call_target });
    try std.testing.expectEqual(Interpreter.Status.revert, failed.result.status());
    try std.testing.expect(!executor.state.isAccountWarm(.fromAddress(failed_target)));

    const out_of_gas = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = entry_point, .recipient = out_of_gas_target } },
        .gas = .legacy(cold_cost - 1),
    }, .{ .access = .charge_call_target });
    try std.testing.expectEqual(TransactionExecutionStage.preparation, out_of_gas.stage);
    try std.testing.expectEqual(Interpreter.Status.out_of_gas, out_of_gas.result.status());
    try std.testing.expect(!executor.state.isAccountWarm(.fromAddress(out_of_gas_target)));

    // Value the caller cannot fund fails before the delegated code's access
    // is charged: only the target's access is paid.
    const unfunded = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = entry_point, .recipient = delegated_target, .value = 1 } },
        .gas = .legacy(10_000),
    }, .{ .access = .charge_call_target });
    try std.testing.expectEqual(TransactionExecutionStage.preparation, unfunded.stage);
    try std.testing.expectEqual(Interpreter.Status.invalid, unfunded.result.status());
    try std.testing.expectEqual(@as(i64, @intCast(10_000 - cold_cost)), unfunded.result.gas_left);
}

test "an unfunded charged root still observes its target" {
    const Latest = evmz.t.Vm(.latest).?;
    const entry_point = evmz.addr(0xeeee);
    const target = evmz.addr(0x1111);
    const context = execution_values.ExecutionContext{
        .chain = .{ .chain_id = 1 },
        .transaction = .{ .origin = entry_point },
    };

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, target, .{});

    try transaction_runtime.begin(&executor, .observed);
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    try transaction_runtime.beginRootSession(&executor, context, .{});
    const unfunded = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = entry_point, .recipient = target, .value = 1 } },
        .gas = .legacy(10_000),
    }, .{ .access = .charge_call_target });
    try std.testing.expectEqual(Interpreter.Status.invalid, unfunded.result.status());
    const executed = Latest.Executor.Executed(void){
        .executor = &executor,
        .generation = transaction_runtime.finish(&executor),
        .output_value = {},
    };
    defer executed.discardIfCurrent();

    // EIP-8141 reads the target to dispatch the frame before it checks the
    // value, so the block access list records the target either way.
    const accounts = executor.state.pendingView().observations().accounts;
    var found = false;
    var index: u32 = 0;
    while (index < accounts.len()) : (index += 1) {
        const record = accounts.at(index);
        if (evmz.Address.eql(record.address, target)) found = record.observation.semantic_access;
    }
    try std.testing.expect(found);
}

test "multi-root static mode reaches nested frames" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const direct = evmz.addr(0x1111);
    const parent = evmz.addr(0x2222);
    const child = evmz.addr(0x3333);
    const context = execution_values.ExecutionContext{
        .chain = .{ .chain_id = 1 },
        .transaction = .{ .origin = sender },
    };
    const write_code = evmz.t.bytecode(.{ .PUSH1, 1, .PUSH0, .SSTORE, .STOP });
    // CALL the child, then return its success flag as one word.
    const parent_code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0,  .PUSH0, .PUSH0, .PUSH0, .PUSH2,  0x33, 0x33, .GAS, .CALL,
        .PUSH0, .MSTORE, .PUSH1, 32,     .PUSH0, .RETURN,
    });

    // Budgets cover EIP-8037 state gas for a new slot, so only static mode
    // stops the writes.
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, direct, .{ .code = &write_code });
    try evmz.t.seedExecutorAccount(&executor, parent, .{ .code = &parent_code });
    try evmz.t.seedExecutorAccount(&executor, child, .{ .code = &write_code });

    try transaction_runtime.begin(&executor, .normal);
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    try transaction_runtime.beginRootSession(&executor, context, .{});

    const direct_write = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = sender, .recipient = direct } },
        .gas = .legacy(1_000_000),
    }, .{ .is_static = true });
    try std.testing.expectEqual(Interpreter.Status.invalid, direct_write.result.status());
    try std.testing.expectEqual(execution_values.TerminalCause.write_protection, direct_write.result.outcome.cause);
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(direct, 0));

    const nested_write = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = sender, .recipient = parent } },
        .gas = .legacy(1_000_000),
    }, .{ .is_static = true });
    try std.testing.expectEqual(Interpreter.Status.success, nested_write.result.status());
    try std.testing.expectEqual(@as(u8, 0), nested_write.result.output_data[31]);
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(child, 0));

    // The same root without static mode writes, so the halt above is the mode.
    const writable = try transaction_runtime.runRoot(&executor, .{
        .context = context,
        .message = .{ .call = .{ .sender = sender, .recipient = direct } },
        .gas = .legacy(1_000_000),
    }, .{});
    try std.testing.expectEqual(Interpreter.Status.success, writable.result.status());
    try std.testing.expectEqual(@as(u256, 1), try executor.getStorage(direct, 0));
}

test "transaction nonce advancement survives payload rollback" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const request = execution_values.ExecutionRequest{
        .context = .{
            .chain = .{ .chain_id = 1 },
            .transaction = .{ .origin = sender },
        },
        .message = .{ .call = .{
            .sender = sender,
            .recipient = contract,
        } },
        .gas = .legacy(100_000),
    };
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .nonce = 7 });
    const revert_code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0, .REVERT,
    });
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &revert_code });

    try transaction_runtime.begin(&executor, .normal);
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request, .{});
    try executor.advanceTransactionNonce(request.message);
    const outcome = try transaction_runtime.runPayload(&executor, request);
    try std.testing.expectEqual(Interpreter.Status.revert, outcome.result.status());
    try std.testing.expectEqual(@as(u64, 8), (try executor.transactionAccountSummary(sender)).?.nonce);

    const executed = Latest.Executor.Executed(void){
        .executor = &executor,
        .generation = transaction_runtime.finish(&executor),
        .output_value = {},
    };
    executed.accept();
    try std.testing.expectEqual(@as(u64, 8), (try executor.getAccount(sender)).?.nonce);
}

test "transaction nonce advancement remains recorded for the runtime" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const recipient = evmz.addr(0xbbbb);
    const request = execution_values.ExecutionRequest{
        .context = .{
            .chain = .{ .chain_id = 1 },
            .transaction = .{ .origin = sender },
        },
        .message = .{ .call = .{
            .sender = sender,
            .recipient = recipient,
        } },
        .gas = .legacy(100_000),
    };
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .nonce = 7 });

    try transaction_runtime.begin(&executor, .normal);
    try transaction_runtime.beginExecution(&executor, request, .{});
    try executor.advanceTransactionNonce(request.message);
    try std.testing.expect(executor.attempt.?.owner.transaction.nonce_advanced);
    try std.testing.expectEqual(@as(u64, 8), (try executor.transactionAccountSummary(sender)).?.nonce);
    transaction_runtime.discard(&executor);

    try transaction_runtime.begin(&executor, .normal);
    defer transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request, .{});
    try executor.advanceTransactionNonce(request.message);
    try std.testing.expectEqual(@as(u64, 8), (try executor.transactionAccountSummary(sender)).?.nonce);
}

test "transaction nonce advancement selects the root create entry" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const recipient = evmz.address.create(sender, 7);
    const request = execution_values.ExecutionRequest{
        .context = .{
            .chain = .{ .chain_id = 1 },
            .transaction = .{ .origin = sender },
        },
        .message = .{
            .create = .{
                .sender = sender,
                .recipient = recipient,
                // PUSH0 PUSH0 RETURN deploys empty runtime code.
                .init_code = &.{ 0x5f, 0x5f, 0xf3 },
            },
        },
        .gas = .legacy(100_000),
    };
    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .nonce = 7 });

    try transaction_runtime.begin(&executor, .normal);
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request, .{});
    try executor.advanceTransactionNonce(request.message);
    const outcome = try transaction_runtime.runPayload(&executor, request);
    try std.testing.expectEqual(Interpreter.Status.success, outcome.result.status());
    try std.testing.expectEqual(@as(u64, 8), (try executor.transactionAccountSummary(sender)).?.nonce);

    try executor.finalizeExecution();
    const executed = Cancun.Executor.Executed(void){
        .executor = &executor,
        .generation = transaction_runtime.finish(&executor),
        .output_value = {},
    };
    executed.accept();
    try std.testing.expectEqual(@as(u64, 8), (try executor.getAccount(sender)).?.nonce);
}

test "transaction nonce advancement leaves max-nonce acceptance to policy" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const max_nonce = std.math.maxInt(u64);
    const recipient = evmz.address.create(sender, max_nonce);
    const request = execution_values.ExecutionRequest{
        .context = .{
            .chain = .{ .chain_id = 1 },
            .transaction = .{ .origin = sender },
        },
        .message = .{
            .create = .{
                .sender = sender,
                .recipient = recipient,
                .init_code = &.{ 0x5f, 0x5f, 0xf3 },
            },
        },
        .gas = .legacy(100_000),
    };
    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .nonce = max_nonce });

    try transaction_runtime.begin(&executor, .normal);
    defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
    try transaction_runtime.beginExecution(&executor, request, .{});
    try executor.advanceTransactionNonce(request.message);
    const outcome = try transaction_runtime.runPayload(&executor, request);
    try std.testing.expectEqual(Interpreter.Status.success, outcome.result.status());
    try std.testing.expectEqual(max_nonce, (try executor.transactionAccountSummary(sender)).?.nonce);

    try executor.finalizeExecution();
    const executed = Cancun.Executor.Executed(void){
        .executor = &executor,
        .generation = transaction_runtime.finish(&executor),
        .output_value = {},
    };
    executed.accept();
    try std.testing.expectEqual(max_nonce, (try executor.getAccount(sender)).?.nonce);
}

test "transaction payload resolves only its inner checkpoint" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const request = execution_values.ExecutionRequest{
        .context = .{
            .chain = .{ .chain_id = 1 },
            .transaction = .{ .origin = sender },
        },
        .message = .{ .call = .{
            .sender = sender,
            .recipient = contract,
        } },
        .gas = .legacy(100_000),
    };

    {
        var executor = Cancun.Executor.init(std.testing.allocator, .{});
        defer executor.deinit();

        const revert_code = evmz.t.bytecode(.{
            .PUSH1, 0x2a,   .PUSH0,  .SSTORE,
            .PUSH0, .PUSH0, .REVERT,
        });
        try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &revert_code });

        try transaction_runtime.begin(&executor, .normal);
        defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
        try executor.state.addBalance(.fromAddress(sender), 7);
        try transaction_runtime.beginExecution(&executor, request, .{});
        try executor.state.addBalance(.fromAddress(sender), 5);

        const outcome = try transaction_runtime.runPayload(&executor, request);
        try std.testing.expectEqual(TransactionExecutionStage.payload, outcome.stage);
        try std.testing.expectEqual(Interpreter.Status.revert, outcome.result.status());
        try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(contract, 0));
        try std.testing.expectEqual(@as(u256, 12), try executor.getBalance(sender));
        const executed = Cancun.Executor.Executed(void){
            .executor = &executor,
            .generation = transaction_runtime.finish(&executor),
            .output_value = {},
        };
        executed.accept();
        try std.testing.expectEqual(@as(u256, 12), try executor.getBalance(sender));
    }

    {
        var executor = Cancun.Executor.init(std.testing.allocator, .{});
        defer executor.deinit();

        const success_code = evmz.t.bytecode(.{
            .PUSH1, 0x2a, .PUSH0, .SSTORE, .STOP,
        });
        try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &success_code });

        try transaction_runtime.begin(&executor, .normal);
        defer if (executor.hasCurrentTransaction()) transaction_runtime.discard(&executor);
        try executor.state.addBalance(.fromAddress(sender), 7);
        try transaction_runtime.beginExecution(&executor, request, .{});

        const outcome = try transaction_runtime.runPayload(&executor, request);
        try std.testing.expectEqual(TransactionExecutionStage.payload, outcome.stage);
        try std.testing.expectEqual(Interpreter.Status.success, outcome.result.status());
        try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(contract, 0));
        try std.testing.expectEqual(@as(u256, 7), try executor.getBalance(sender));

        try executor.finalizeExecution();
        const executed = Cancun.Executor.Executed(void){
            .executor = &executor,
            .generation = transaction_runtime.finish(&executor),
            .output_value = {},
        };
        executed.accept();
        try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(contract, 0));
    }
}

test "executor executes top-level create transaction" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    const init_code = &.{ 0x60, 0x00, 0x60, 0x00, 0x53, 0x60, 0x01, 0x60, 0x00, 0xf3 };
    const create_address = evmz.address.create(sender, 0);

    const request = try beginCreateScope(&executor, execution_context, .{
        .sender = sender,
        .recipient = create_address,
        .init_code = init_code,
    }, .legacy(100_000));
    const result = (try executor.executeMessage(request.message, request.gas));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u64, 1), executor.cachedAccount(sender).?.nonce);
    try std.testing.expectEqualSlices(u8, &.{0x00}, try executor.getCode(create_address));
}

fn expectTransferLog(event_log: Host.Log, from: Address, to: Address, amount: u256) !void {
    try std.testing.expectEqual(evmz.eth.system_address, event_log.address);
    try std.testing.expectEqual(@as(usize, 3), event_log.topics.len);
    try std.testing.expectEqual(evmz.eth.value_transfer_log_topic, event_log.topics[0]);
    try std.testing.expectEqual(from.toU256(), event_log.topics[1]);
    try std.testing.expectEqual(to.toU256(), event_log.topics[2]);
    try std.testing.expectEqual(@as(usize, 32), event_log.data.len);
    var expected_data: [32]u8 = undefined;
    std.mem.writeInt(u256, &expected_data, amount, .big);
    try std.testing.expectEqualSlices(u8, &expected_data, event_log.data);
}

test "Amsterdam value transaction emits transfer log" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const recipient = evmz.addr(0xbbbb);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, recipient);
    const result = try executor.executeCallTransaction(sender, recipient, &.{}, .{
        .regular_left = 50_000,
        .reservoir = evmz.eth.eip8037.new_account_state_gas,
    }, 7);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 1), executor.logView().len());
    try expectTransferLog(executor.logView().get(0), sender, recipient, 7);
}

test "Osaka value transaction does not emit transfer log" {
    const Osaka = evmz.t.Vm(.osaka) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const recipient = evmz.addr(0xbbbb);
    var executor = Osaka.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, recipient);
    const result = try executor.executeCallTransaction(sender, recipient, &.{}, .legacy(50_000), 7);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 0), executor.logView().len());
}

test "Amsterdam nested CALL transfer log rolls back on revert" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const recipient = evmz.addr(0xcccc);
    const code = evmz.t.bytecode(.{
        .PUSH0, .PUSH0, .PUSH0,  .PUSH0, .PUSH1, 0x07, .PUSH2, 0xcc, 0xcc, .PUSH2, 0x27, 0x10, .CALL,
        .PUSH0, .PUSH0, .REVERT,
    });

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 100, .code = &code });

    const result = (try runStandalone(&executor, testExecutionContext(sender, 100_000), .{ .call = .{
        .sender = sender,
        .recipient = contract,
    } }, .{
        .regular_left = 90_000,
        .reservoir = evmz.eth.eip8037.new_account_state_gas,
    }));

    try std.testing.expectEqual(Interpreter.Status.revert, result.status());
    try std.testing.expectEqual(@as(usize, 0), executor.logView().len());
    try std.testing.expectEqual(@as(u256, 0), try executor.state.getBalance(.fromAddress(recipient)));
}

test "Amsterdam CREATE endowment emits transfer log" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const create_address = evmz.address.create(contract, 0);
    const code = evmz.t.bytecode(.{
        .PUSH1, 0x00, .PUSH1, 0x00, .PUSH1, 0x07, .CREATE, .POP, .STOP,
    });

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 100, .code = &code });

    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, contract);
    const result = try executor.executeCallTransaction(sender, contract, &.{}, .{
        .regular_left = 90_000,
        .reservoir = evmz.eth.eip8037.new_account_state_gas,
    }, 0);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 1), executor.logView().len());
    try expectTransferLog(executor.logView().get(0), contract, create_address, 7);
}

test "Amsterdam SELFDESTRUCT transfer emits transfer log" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const beneficiary = evmz.addr(0xcccc);
    const code = evmz.t.bytecode(.{ .PUSH2, 0xcc, 0xcc, .SELFDESTRUCT });

    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 7, .code = &code });

    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, contract);
    var checkpoint = executor.checkpoint();
    defer checkpoint.deinit();
    const result = try executor.executeCallTransaction(sender, contract, &.{}, .{
        .regular_left = 90_000,
        .reservoir = evmz.eth.eip8037.new_account_state_gas,
    }, 0);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 1), executor.logView().len());
    try expectTransferLog(executor.logView().get(0), contract, beneficiary, 7);
}

test "SELFDESTRUCT transfer log allocation failure discards state effects before retry" {
    const LogPolicy = struct {
        var fail_next_log: ?*std.testing.FailingAllocator = null;

        fn transfer(input: execution_values.ValueTransferInput) ?execution_values.ValueTransferLog {
            if (fail_next_log) |allocator| {
                allocator.fail_index = allocator.alloc_index;
                fail_next_log = null;
            }
            return .{ .address = input.from, .topic = 1 };
        }
    };
    const Latest = evmz.t.CustomVm(.latest, .{ .valueTransferLog = LogPolicy.transfer }).?;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const beneficiary = evmz.addr(0xcccc);
    const code = evmz.t.bytecode(.{ .PUSH2, 0xcc, 0xcc, .SELFDESTRUCT });
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var executor = Latest.Executor.init(failing.allocator(), .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 7, .code = &code });
    try evmz.t.seedExecutorAccount(&executor, beneficiary, .{ .balance = 1 });

    LogPolicy.fail_next_log = &failing;
    defer LogPolicy.fail_next_log = null;
    try std.testing.expectError(error.OutOfMemory, runStandalone(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{ .sender = sender, .recipient = contract } },
        .legacy(100_000),
    ));
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(LogPolicy.fail_next_log == null);
    try std.testing.expect(executor.execution_context == null);
    try std.testing.expect(!executor.state.transaction_active);
    try std.testing.expectEqual(@as(u256, 7), try executor.getBalance(contract));
    try std.testing.expectEqual(@as(u256, 1), try executor.getBalance(beneficiary));
    try std.testing.expectEqual(@as(usize, 0), executor.logView().len());

    const result = try runStandalone(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{ .sender = sender, .recipient = contract } },
        .legacy(100_000),
    );
    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u256, 0), try executor.getBalance(contract));
    try std.testing.expectEqual(@as(u256, 8), try executor.getBalance(beneficiary));
    try std.testing.expectEqual(@as(usize, 1), executor.logView().len());
}

fn initCodeReturningRuntimeSize(size: u32) [6]u8 {
    return .{
        evmz.Opcode.PUSH3.toByte(),
        @as(u8, @intCast(size >> 16)),
        @as(u8, @intCast((size >> 8) & 0xff)),
        @as(u8, @intCast(size & 0xff)),
        evmz.Opcode.PUSH0.toByte(),
        evmz.Opcode.RETURN.toByte(),
    };
}

fn putFundedSender(executor: anytype, sender: Address) !void {
    try evmz.t.seedExecutorAccount(executor, sender, .{ .balance = 100_000_000 });
}

test "Amsterdam raises create runtime code size limit" {
    if (comptime !evmz.t.forkEnabled(.osaka)) return error.SkipZigTest;
    const Latest = evmz.t.Vm(.latest).?;
    const Osaka = evmz.t.Vm(.osaka) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 20_000_000);
    const default_max_code_size = evmz.eth.osaka.create.code_size_limit.?;
    const oversized_osaka = initCodeReturningRuntimeSize(default_max_code_size + 1);
    const oversized_amsterdam = initCodeReturningRuntimeSize(evmz.eth.latest.create.code_size_limit.? + 1);

    var osaka = Osaka.Executor.init(std.testing.allocator, .{});
    defer osaka.deinit();
    try putFundedSender(&osaka, sender);

    const osaka_result = (try runStandalone(&osaka, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &oversized_osaka,
    } }, .legacy(20_000_000)));
    try std.testing.expectEqual(Interpreter.Status.out_of_gas, osaka_result.status());
    try std.testing.expectEqual(evmz.execution.TerminalCause.max_code_size_exceeded, osaka_result.outcome.cause);
    try std.testing.expectEqual(evmz.execution.FrameHalt.returned, osaka_result.frame_halt.?);
    try std.testing.expect(osaka_result.checkpoint_reverted);

    var latest = Latest.Executor.init(std.testing.allocator, .{});
    defer latest.deinit();
    try putFundedSender(&latest, sender);

    const latest_result = (try runStandalone(&latest, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &oversized_osaka,
    } }, .{
        .regular_left = 20_000_000,
        .reservoir = evmz.eth.eip8037.new_account_state_gas + (default_max_code_size + 1) * evmz.eth.eip8037.cost_per_state_byte,
    }));
    try std.testing.expectEqual(Interpreter.Status.success, latest_result.status());
    try std.testing.expectEqual(@as(usize, default_max_code_size + 1), (try latest.getCode(evmz.address.create(sender, 0))).len);

    var amsterdam_over = Latest.Executor.init(std.testing.allocator, .{});
    defer amsterdam_over.deinit();
    try putFundedSender(&amsterdam_over, sender);

    const amsterdam_over_result = (try runStandalone(&amsterdam_over, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &oversized_amsterdam,
    } }, .legacy(20_000_000)));
    try std.testing.expectEqual(Interpreter.Status.out_of_gas, amsterdam_over_result.status());
    try std.testing.expectEqual(evmz.execution.TerminalCause.max_code_size_exceeded, amsterdam_over_result.outcome.cause);
    try std.testing.expect(amsterdam_over_result.checkpoint_reverted);
}

test "exact spec drives create runtime code size limit" {
    const Tiny = evmz.t.CustomVm(.shanghai, .{
        .create = .{ .code_size_limit = .{ .replace = 1 } },
    }) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    const two_byte_runtime = initCodeReturningRuntimeSize(2);

    var executor = Tiny.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    const result = (try runStandalone(&executor, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &two_byte_runtime,
    } }, .legacy(100_000)));
    try std.testing.expectEqual(Interpreter.Status.out_of_gas, result.status());
    try std.testing.expectEqual(evmz.execution.TerminalCause.max_code_size_exceeded, result.outcome.cause);
    try std.testing.expect(result.checkpoint_reverted);
}

test "exact spec drives create runtime prefix rejection" {
    const Shanghai = evmz.t.Vm(.shanghai) orelse return error.SkipZigTest;
    const overrides = struct {
        fn rejectsCreateCode(code: []const u8) bool {
            _ = code;
            return false;
        }
    };
    const AllowEf = evmz.t.CustomVm(.shanghai, .{
        .create = .{ .rejectsCode = overrides.rejectsCreateCode },
    }) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    const init_code = evmz.t.bytecode(.{
        .PUSH1, 0xef, .PUSH0, .MSTORE8,
        .PUSH1, 0x01, .PUSH0, .RETURN,
    });

    var default_executor = Shanghai.Executor.init(std.testing.allocator, .{});
    defer default_executor.deinit();
    try putFundedSender(&default_executor, sender);

    const default_result = (try runStandalone(&default_executor, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &init_code,
    } }, .legacy(100_000)));
    try std.testing.expectEqual(Interpreter.Status.invalid, default_result.status());
    try std.testing.expectEqual(evmz.execution.TerminalCause.invalid_code, default_result.outcome.cause);
    try std.testing.expect(default_result.checkpoint_reverted);

    var custom_executor = AllowEf.Executor.init(std.testing.allocator, .{});
    defer custom_executor.deinit();
    try putFundedSender(&custom_executor, sender);

    const custom_result = (try runStandalone(&custom_executor, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &init_code,
    } }, .legacy(100_000)));
    try std.testing.expectEqual(Interpreter.Status.success, custom_result.status());
    try std.testing.expectEqualSlices(u8, &.{0xef}, try custom_executor.getCode(evmz.address.create(sender, 0)));
}

test "exact spec drives create deposit gas" {
    const Latest = evmz.t.Vm(.latest).?;
    const overrides = struct {
        fn expensiveDepositRegularGas(runtime_size: i64) error{Overflow}!i64 {
            _ = runtime_size;
            return 1_000_000;
        }

        fn overflowingDepositRegularGas(runtime_size: i64) error{Overflow}!i64 {
            _ = runtime_size;
            return error.Overflow;
        }
    };
    const ExpensiveDeposit = evmz.t.CustomVm(.latest, .{
        .create = .{ .depositRegularGas = overrides.expensiveDepositRegularGas },
    }).?;
    const OverflowingDeposit = evmz.t.CustomVm(.latest, .{
        .create = .{ .depositRegularGas = overrides.overflowingDepositRegularGas },
    }).?;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    const init_code = initCodeReturningRuntimeSize(1);

    var default_executor = Latest.Executor.init(std.testing.allocator, .{});
    defer default_executor.deinit();
    try putFundedSender(&default_executor, sender);

    const default_result = (try runStandalone(&default_executor, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &init_code,
    } }, .legacy(100_000)));
    try std.testing.expectEqual(Interpreter.Status.success, default_result.status());
    try std.testing.expectEqual(@as(usize, 1), (try default_executor.getCode(evmz.address.create(sender, 0))).len);

    var custom_executor = ExpensiveDeposit.Executor.init(std.testing.allocator, .{});
    defer custom_executor.deinit();
    try putFundedSender(&custom_executor, sender);

    const custom_result = (try runStandalone(&custom_executor, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &init_code,
    } }, .legacy(100_000)));
    try std.testing.expectEqual(Interpreter.Status.out_of_gas, custom_result.status());
    try std.testing.expectEqual(evmz.execution.TerminalCause.code_store_out_of_gas, custom_result.outcome.cause);
    try std.testing.expect(custom_result.checkpoint_reverted);

    var overflow_executor = OverflowingDeposit.Executor.init(std.testing.allocator, .{});
    defer overflow_executor.deinit();
    try putFundedSender(&overflow_executor, sender);

    const overflow_result = (try runStandalone(&overflow_executor, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &init_code,
    } }, .legacy(100_000)));
    try std.testing.expectEqual(Interpreter.Status.out_of_gas, overflow_result.status());
    try std.testing.expectEqual(
        evmz.execution.TerminalCause.code_store_out_of_gas,
        overflow_result.outcome.cause,
    );
    try std.testing.expect(overflow_result.checkpoint_reverted);
}

test "exact spec drives created account initial nonce" {
    const NonceSeven = evmz.t.CustomVm(.shanghai, .{
        .create = .{ .initial_nonce = 7 },
    }) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    const init_code = initCodeReturningRuntimeSize(1);

    var executor = NonceSeven.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    const result = (try runStandalone(&executor, execution_context, .{ .create = .{
        .sender = sender,
        .recipient = evmz.address.create(sender, 0),
        .init_code = &init_code,
    } }, .legacy(100_000)));
    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(u64, 7), executor.cachedAccount(evmz.address.create(sender, 0)).?.nonce);
}

test "exact spec drives precompile warm access" {
    const Berlin = evmz.t.Vm(.berlin) orelse return error.SkipZigTest;
    // An all-inactive catalog is now a plain config value, no custom type.
    const no_precompiles_config = comptime config: {
        var config = evmz.eth.precompile.berlin_config;
        config.active = .initFill(false);
        break :config config;
    };
    const NoPrecompile = evmz.t.CustomVm(.berlin, .{
        .precompile = .{ .config = no_precompiles_config },
    }) orelse return error.SkipZigTest;
    const precompile_address = evmz.addr(0x01);

    var default_executor = Berlin.Executor.init(std.testing.allocator, .{});
    defer default_executor.deinit();
    try default_executor.beginStateTransition(testExecutionContext(precompile_address, 100_000));
    defer default_executor.discardStateTransition();
    var default_host = default_executor.host();
    try std.testing.expectEqual(execution_values.AccessStatus.warm, try default_host.accessAccount(.fromAddress(precompile_address)));

    var custom_executor = NoPrecompile.Executor.init(std.testing.allocator, .{});
    defer custom_executor.deinit();
    try custom_executor.beginStateTransition(testExecutionContext(precompile_address, 100_000));
    defer custom_executor.discardStateTransition();
    var custom_host = custom_executor.host();
    try std.testing.expectEqual(execution_values.AccessStatus.cold, try custom_host.accessAccount(.fromAddress(precompile_address)));
}

test "exact spec drives precompile execution" {
    const CustomPrecompileOverrides = struct {
        const custom_address = evmz.addr(0x1234);

        /// Custom dispatch leaf beside the untouched catalog config.
        pub const Precompile = struct {
            pub const Entry = enum { custom };

            pub fn resolve(target: Address) ?Entry {
                if (!evmz.Address.eql(target, custom_address)) return null;
                return .custom;
            }

            pub fn execute(
                entry: Entry,
                call: evmz.precompile.Call,
            ) evmz.precompile.Error!evmz.precompile.Result {
                _ = entry;
                return .{
                    .status = .success,
                    .output_data = try call.allocator.dupe(u8, &.{0xaa}),
                    .gas_left = call.gas - 7,
                };
            }
        };
    };
    const CustomPrecompile = evmz.t.CustomVm(.cancun, .{
        .precompile = .{
            .config = evmz.eth.precompile.cancun_config,
            .custom = CustomPrecompileOverrides.Precompile,
        },
    }) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);

    var executor = CustomPrecompile.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    const result = (try runStandalone(&executor, execution_context, .{ .call = .{
        .sender = sender,
        .recipient = CustomPrecompileOverrides.custom_address,
        .input = &.{0xbb},
    } }, .legacy(1_000)));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(i64, 993), result.gas_left);
    try std.testing.expectEqualSlices(u8, &.{0xaa}, result.output_data);
    try std.testing.expectEqual(@as(usize, 0), executor.frame_store.maxRowCount());
}

test "exact spec drives selfdestruct host policy" {
    const overrides = struct {
        fn selfDestructPolicy(
            input: evmz.execution.SelfDestructPolicyInput,
        ) evmz.execution.SelfDestructPolicy {
            _ = input;
            return .{
                .clear_balance = false,
                .mark_selfdestructed = false,
            };
        }
    };
    const KeepSelfDestructBalance = evmz.t.CustomVm(.cancun, .{
        .self_destruct = .{
            .policy = overrides.selfDestructPolicy,
            .refund_gas = 7,
        },
    }) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const beneficiary = evmz.addr(0xcccc);
    const code = evmz.t.bytecode(.{ .PUSH2, 0xcc, 0xcc, .SELFDESTRUCT });

    var executor = KeepSelfDestructBalance.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 7, .code = &code });

    try evmz.t.seedExecutorAccount(&executor, beneficiary, .{});

    const result = (try runStandalone(&executor, testExecutionContext(sender, 100_000), .{ .call = .{
        .sender = sender,
        .recipient = contract,
    } }, .legacy(100_000)));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(i64, 7), result.gas_refund);
    try std.testing.expectEqual(@as(u256, 7), executor.cachedAccount(contract).?.balance);
    try std.testing.expectEqual(@as(u256, 7), executor.cachedAccount(beneficiary).?.balance);
    try std.testing.expect(!executor.state.world.accountRow(executor.state.world.findAccount(.fromAddress(contract)).?).flags.selfdestructed);
}

test "create warms created address from Berlin" {
    const Berlin = evmz.t.Vm(.berlin) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Berlin.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    const init_code = &.{ 0x60, 0x00, 0x60, 0x00, 0xf3 };
    const create_address = evmz.address.create(sender, 0);
    const request = try beginCreateScope(&executor, execution_context, .{
        .sender = sender,
        .recipient = create_address,
        .init_code = init_code,
    }, .legacy(100_000));
    const result = (try executor.executeMessage(request.message, request.gas));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(create_address)));
}

test "callcode with insufficient balance leaves caller storage unchanged" {
    const Latest = evmz.t.Vm(.latest).?;
    const caller = evmz.addr(0xaaaa);
    const target = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(caller, 100_000);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, caller, .{ .balance = 0 });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &.{ 0x60, 0x11, 0x60, 0x64, 0x55, 0x00 } });

    try executor.beginTransaction(execution_context, caller, caller);
    defer executor.discardStateTransition();
    const result = (try executeHostCall(&executor, .{
        .depth = 1,
        .kind = .callcode,
        .gas = 100_000,
        .recipient = caller,
        .sender = caller,
        .input_data = &.{},
        .value = 1,
        .code_address = target,
    }));

    try std.testing.expectEqual(Interpreter.Status.invalid, result.status());
    try std.testing.expectEqual(@as(i64, 100_000), result.gas_left);
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(caller, 0x64));
}

test "create address collision preserves nonce and warmth outside payload rollback" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1 });

    const create_address = evmz.address.create(sender, 0);
    try evmz.t.seedExecutorAccount(&executor, create_address, .{ .nonce = 1 });

    const request = try beginCreateScope(&executor, execution_context, .{
        .sender = sender,
        .recipient = create_address,
        .init_code = &.{0x00},
        .value = 1,
    }, .legacy(100_000));
    defer executor.discardStateTransition();
    const result = (try executor.executeMessage(request.message, request.gas));

    try std.testing.expectEqual(Interpreter.Status.invalid, result.status());
    try std.testing.expectEqual(@as(u64, 1), executor.cachedAccount(sender).?.nonce);
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(create_address)));
}

test "create observes the computed address only after preflight validation" {
    // EIP-7928 includes a CREATE/CREATE2 target "only once the EVM accesses the
    // computed address". Amsterdam EELS `generic_create` aborts on the
    // balance/nonce/depth preflight before `accessed_addresses.add`, so a
    // preflight rejection must not emit a BAL access for the attempted address.
    try std.testing.expect(!try createObservesTarget(0));
    try std.testing.expect(try createObservesTarget(1));
}

fn createObservesTarget(creator_balance: u256) !bool {
    const Amsterdam = evmz.t.Vm(.amsterdam) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x1111);
    const contract = evmz.addr(0xaaaa);
    const creator_nonce: u64 = 1;

    const Observer = struct {
        target: Address,
        found: bool = false,

        pub fn observe(self: *@This(), observation: anytype) !void {
            const accounts = observation.observations().accounts;
            var index: u32 = 0;
            while (index < accounts.len()) : (index += 1) {
                if (evmz.Address.eql(accounts.at(index).address, self.target))
                    self.found = true;
            }
        }
    };

    var observer = Observer{ .target = evmz.address.create(contract, creator_nonce) };
    var executor = Amsterdam.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try putFundedSender(&executor, sender);

    // CREATE(value = 1, offset = 0, size = 0)
    const code = evmz.t.bytecode(.{
        .PUSH1, 0x00, .PUSH1, 0x00, .PUSH1, 0x01, .CREATE, .STOP,
    });
    try evmz.t.seedExecutorAccount(&executor, contract, .{
        .code = &code,
        .nonce = creator_nonce,
        .balance = creator_balance,
    });

    const result = (try runStandaloneObserved(
        &executor,
        testExecutionContext(sender, 100_000),
        .{ .call = .{ .sender = sender, .recipient = contract } },
        .{
            .regular_left = 1_000_000,
            .reservoir = evmz.eth.eip8037.new_account_state_gas,
        },
        &observer,
    ));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    return observer.found;
}

test "call-like message at max depth still executes in recipient storage" {
    const Frontier = evmz.t.Vm(.frontier) orelse return error.SkipZigTest;
    const caller = evmz.addr(0xaaaa);
    const target = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(caller, 100_000);
    var executor = Frontier.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, caller, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, target, .{});

    inline for (.{ Host.CallKind.callcode, Host.CallKind.delegatecall }, 0..) |kind, slot| {
        try executor.beginTransaction(execution_context, caller, caller);
        try executor.state.setCode(.fromAddress(target), &.{ 0x60, 0x2a, 0x60, @intCast(slot), 0x55, 0x00 });
        const result = (try executeHostCall(&executor, .{
            .depth = Host.max_call_depth,
            .kind = kind,
            .gas = 100_000,
            .recipient = caller,
            .sender = caller,
            .input_data = &.{},
            .value = 0,
            .code_address = target,
        }));

        try std.testing.expectEqual(Interpreter.Status.success, result.status());
        try std.testing.expectEqual(@as(u256, 0x2a), try executor.getStorage(caller, slot));
        try executor.commitTransaction();
    }
}

test "value call at max depth returns stipend without child execution" {
    const Berlin = evmz.t.Vm(.berlin) orelse return error.SkipZigTest;
    const caller = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(caller, 100_000);
    var executor = Berlin.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, caller, .{ .balance = 1_000_000 });

    const code = evmz.t.bytecode(.{
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x01,
        .PUSH2, 0xbb,
        0xbb,   .PUSH1,
        0x00,   .CALL,
        .STOP,
    });
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    try executor.beginTransaction(execution_context, caller, contract);
    const result = (try executeHostCall(&executor, .{
        .depth = Host.max_call_depth,
        .kind = .call,
        .gas = 100_000,
        .recipient = contract,
        .sender = caller,
        .input_data = &.{},
        .value = 0,
        .code_address = contract,
    }));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(i64, 93_179), result.gas_left);
    try std.testing.expectEqual(@as(u256, 0), executor.cachedAccount(contract).?.balance);
}

test "Amsterdam value call at max depth refills new-account state gas" {
    const Latest = evmz.t.Vm(.latest).?;
    const caller = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const recipient = evmz.addr(0xcccc);
    const execution_context = testExecutionContext(caller, 300_000);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, caller, .{ .balance = 1_000_000 });

    const code = evmz.t.bytecode(.{
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x00,
        .PUSH1, 0x01,
        .PUSH2, 0xcc,
        0xcc,   .PUSH2,
        0x27,   0x10,
        .CALL,  .STOP,
    });
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 1, .code = &code });

    try executor.beginTransaction(execution_context, caller, contract);
    const result = (try executeHostCall(&executor, .{
        .depth = Host.max_call_depth,
        .kind = .call,
        .gas = 100_000,
        .gas_reservoir = evmz.eth.eip8037.new_account_state_gas,
        .recipient = contract,
        .sender = caller,
        .input_data = &.{},
        .value = 0,
        .code_address = contract,
    }));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(i64, evmz.eth.eip8037.new_account_state_gas), result.gas_reservoir);
    try std.testing.expectEqual(@as(i64, 0), result.state_gas_spent);
    try std.testing.expect(!try executor.state.accountExists(.fromAddress(recipient)));
}

test "Amsterdam create at max depth refills new-account state gas" {
    const Latest = evmz.t.Vm(.latest).?;
    const caller = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(caller, 300_000);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, caller, .{ .balance = 1_000_000 });

    const code = evmz.t.bytecode(.{ .PUSH0, .PUSH0, .PUSH0, .CREATE, .STOP });
    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    try executor.beginTransaction(execution_context, caller, contract);
    const result = (try executeHostCall(&executor, .{
        .depth = Host.max_call_depth,
        .kind = .call,
        .gas = 100_000,
        .gas_reservoir = evmz.eth.eip8037.new_account_state_gas,
        .recipient = contract,
        .sender = caller,
        .input_data = &.{},
        .value = 0,
        .code_address = contract,
    }));

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(i64, evmz.eth.eip8037.new_account_state_gas), result.gas_reservoir);
    try std.testing.expectEqual(@as(i64, 0), result.state_gas_spent);
    try std.testing.expectEqual(@as(u64, 0), executor.cachedAccount(contract).?.nonce);
}

test "exceptional child call rolls back storage via checkpoint" {
    const Berlin = evmz.t.Vm(.berlin) orelse return error.SkipZigTest;
    const caller = evmz.addr(0xaaaa);
    const target = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(caller, 100_000);
    var executor = Berlin.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, caller, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &.{ 0x60, 0x11, 0x60, 0x64, 0x55, 0xfe } });

    try executor.beginTransaction(execution_context, caller, caller);
    const result = (try executeHostCall(&executor, .{
        .depth = 1,
        .kind = .call,
        .gas = 100_000,
        .recipient = target,
        .sender = caller,
        .input_data = &.{},
        .value = 0,
        .code_address = target,
    }));

    try std.testing.expectEqual(Interpreter.Status.invalid, result.status());
    try std.testing.expectEqual(@as(i64, 0), result.gas_left);
    try std.testing.expectEqual(@as(u256, 0), try executor.state.getStorage(.fromAddress(target), 0x64));
}

test "contract creation rejects EF-prefixed runtime code from London" {
    const London = evmz.t.Vm(.london) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = London.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    const init_code = &.{ 0x60, 0xef, 0x60, 0x00, 0x53, 0x60, 0x10, 0x60, 0x00, 0xf3 };
    const create_address = evmz.address.create(sender, 0);
    const request = try beginCreateScope(&executor, execution_context, .{
        .sender = sender,
        .recipient = create_address,
        .init_code = init_code,
    }, .legacy(100_000));
    const result = (try executor.executeMessage(request.message, request.gas));

    try std.testing.expectEqual(Interpreter.Status.invalid, result.status());
    try std.testing.expectEqual(@as(i64, 0), result.gas_left);
    try std.testing.expectEqual(@as(u64, 1), executor.cachedAccount(sender).?.nonce);
    try std.testing.expect(executor.cachedAccount(create_address) == null);
    try std.testing.expect(executor.state.isAccountWarm(.fromAddress(create_address)));
}

test "selfdestruct charges new-account cost for nonzero balance" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = Cancun.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .balance = 1, .code = &.{ 0x5f, 0xff } });

    try executor.beginTransaction(execution_context, sender, contract);
    var checkpoint = executor.checkpoint();
    defer checkpoint.deinit();
    const result = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(100_000), 0);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    // Raw message scope omits family semantics: the zero beneficiary is cold
    // unless the transaction program supplies Ethereum's coinbase warm-up.
    try std.testing.expectEqual(@as(i64, 67_398), result.gas_left);
}

test "TangerineWhistle selfdestruct charges new-account cost without balance transfer" {
    const SpuriousDragon = evmz.t.Vm(.spurious_dragon) orelse return error.SkipZigTest;
    const TangerineWhistle = evmz.t.Vm(.tangerine_whistle) orelse return error.SkipZigTest;
    try expectEmptySelfDestructGas(TangerineWhistle, 69_997);
    try expectEmptySelfDestructGas(SpuriousDragon, 94_997);
}

fn expectEmptySelfDestructGas(comptime ExactVm: type, expected_gas_left: i64) !void {
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const code = evmz.t.bytecode(.{ .PUSH1, 0x00, .SELFDESTRUCT });
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = ExactVm.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    try executor.beginTransaction(execution_context, sender, contract);
    var checkpoint = executor.checkpoint();
    defer checkpoint.deinit();
    const result = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(100_000), 0);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(expected_gas_left, result.gas_left);
}

test "SELFDESTRUCT refund is removed at London" {
    const Berlin = evmz.t.Vm(.berlin) orelse return error.SkipZigTest;
    const London = evmz.t.Vm(.london) orelse return error.SkipZigTest;
    try expectSelfDestructRefund(Berlin, 24_000);
    try expectSelfDestructRefund(London, 0);
}

fn expectSelfDestructRefund(comptime ExactVm: type, expected_refund: i64) !void {
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const code = evmz.t.bytecode(.{ .PUSH1, 0x00, .SELFDESTRUCT });
    const execution_context = testExecutionContext(sender, 100_000);
    var executor = ExactVm.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{ .code = &code });

    try executor.beginTransaction(execution_context, sender, contract);
    var checkpoint = executor.checkpoint();
    defer checkpoint.deinit();
    const result = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(100_000), 0);

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(expected_refund, result.gas_refund);
}

test "active precompiles are warm but not existing state accounts" {
    const Latest = evmz.t.Vm(.latest).?;
    const precompile_address = evmz.addr(2);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try executor.beginStateTransition(testExecutionContext(precompile_address, 100_000));
    var host_iface = executor.host();
    try std.testing.expect(!try host_iface.accountExists(.fromAddress(precompile_address)));
    try std.testing.expectEqual(execution_values.AccessStatus.warm, try host_iface.accessAccount(.fromAddress(precompile_address)));
    try std.testing.expectEqual(@as(u256, 0), try host_iface.getCodeHash(.fromAddress(precompile_address)));

    executor.discardStateTransition();

    // Alive, so the address is a real state account: an EIP-161-empty one is
    // dead and would still report zero.
    try evmz.t.seedExecutorAccount(&executor, precompile_address, .{ .balance = 1 });
    try executor.beginStateTransition(testExecutionContext(precompile_address, 100_000));
    defer executor.discardStateTransition();
    host_iface = executor.host();
    try std.testing.expectEqual(uint256.fromBytes32(&evmz.crypto.keccak256_empty), try host_iface.getCodeHash(.fromAddress(precompile_address)));
}

test "EXTCODESIZE and CALL canonicalize and share warmth for high-bit address words" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const root = evmz.addr(0xbbbb);
    const target = evmz.addr(0x1234);
    const address_word = (@as(u256, 0xdeadbeef) << 224) | target.toU256();
    const address_bytes = uint256.toBytes32(address_word);
    const child_code = evmz.t.bytecode(.{ .PUSH1, 0x2a, .PUSH0, .MSTORE, .PUSH1, 0x20, .PUSH0, .RETURN });
    var gas_left: [2]i64 = undefined;

    inline for (.{ false, true }, 0..) |prewarm, index| {
        const root_code = highBitAddressCallCode(prewarm, address_bytes);
        var executor = Latest.Executor.init(std.testing.allocator, .{});
        defer executor.deinit();
        try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });
        try evmz.t.seedExecutorAccount(&executor, root, .{ .code = &root_code });
        try evmz.t.seedExecutorAccount(&executor, target, .{ .code = &child_code });

        try executor.beginTransaction(testExecutionContext(sender, 200_000), sender, root);
        const result = try executor.executeCallTransaction(sender, root, &.{}, .legacy(200_000), 0);

        try std.testing.expectEqual(Interpreter.Status.success, result.status());
        try std.testing.expectEqual(@as(usize, 32), result.output_data.len);
        try std.testing.expectEqual(@as(u8, 0x2a), result.output_data[31]);
        try std.testing.expect(executor.state.isAccountWarm(.fromAddress(target)));
        gas_left[index] = result.gas_left;
    }

    // The EXTCODESIZE prefix costs PUSH32 + cold EXTCODESIZE + POP (2705),
    // while making CALL warm saves 2500 versus the direct-call program.
    try std.testing.expectEqual(gas_left[0] - 205, gas_left[1]);
}

fn highBitAddressCallCode(comptime prewarm: bool, address_bytes: [32]u8) [if (prewarm) 83 else 48]u8 {
    var code: [if (prewarm) 83 else 48]u8 = undefined;
    var pc: usize = 0;
    if (prewarm) {
        code[pc] = Opcode.PUSH32.toByte();
        @memcpy(code[pc + 1 ..][0..32], &address_bytes);
        pc += 33;
        code[pc] = Opcode.EXTCODESIZE.toByte();
        code[pc + 1] = Opcode.POP.toByte();
        pc += 2;
    }

    code[pc] = Opcode.PUSH1.toByte();
    code[pc + 1] = 0x20;
    @memset(code[pc + 2 ..][0..4], Opcode.PUSH0.toByte());
    pc += 6;
    code[pc] = Opcode.PUSH32.toByte();
    @memcpy(code[pc + 1 ..][0..32], &address_bytes);
    pc += 33;
    code[pc] = Opcode.PUSH2.toByte();
    code[pc + 1] = 0xff;
    code[pc + 2] = 0xff;
    code[pc + 3] = Opcode.CALL.toByte();
    code[pc + 4] = Opcode.POP.toByte();
    code[pc + 5] = Opcode.PUSH1.toByte();
    code[pc + 6] = 0x20;
    code[pc + 7] = Opcode.PUSH0.toByte();
    code[pc + 8] = Opcode.RETURN.toByte();
    pc += 9;
    std.debug.assert(pc == code.len);
    return code;
}

test "delegated precompile targets are warm" {
    const Latest = evmz.t.Vm(.latest).?;
    const Prague = evmz.t.Vm(.prague) orelse return error.SkipZigTest;
    try expectDelegatedPrecompileWarm(Prague);
    try expectDelegatedPrecompileWarm(Latest);
}

fn expectDelegatedPrecompileWarm(comptime ExactVm: type) !void {
    const authority = evmz.addr(0xbbbb);
    const precompile_address = evmz.addr(2);
    var executor = ExactVm.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    var code: [eip7702.delegation_code_len]u8 = undefined;
    eip7702.writeDelegationCode(&code, precompile_address);
    try evmz.t.seedExecutorAccount(&executor, authority, .{ .code = &code });

    try executor.beginStateTransition(testExecutionContext(authority, 100_000));
    defer executor.discardStateTransition();
    var host_iface = executor.host();
    try std.testing.expectEqual(execution_values.AccessStatus.warm, (try host_iface.accessDelegatedAccount(.fromAddress(authority))).?);
}

test "sealed observations expose storage state without a trace tape" {
    const Berlin = evmz.t.Vm(.berlin) orelse return error.SkipZigTest;
    const sender = evmz.addr(0xaaaa);
    const contract = evmz.addr(0xbbbb);
    const execution_context = testExecutionContext(sender, 100_000);

    const StorageObserver = struct {
        address: Address,
        key: u256,
        expected: u256,
        calls: usize = 0,

        pub fn observe(self: *@This(), observation: anytype) !void {
            self.calls += 1;
            const storage = observation.observations().storage;
            var index: u32 = 0;
            while (index < storage.len()) : (index += 1) {
                const record = storage.at(index);
                if (!evmz.Address.eql(record.address, self.address) or record.key != self.key) continue;
                try std.testing.expect(record.observation.value_read);
                try std.testing.expect(record.effect.written);
                try std.testing.expectEqual(@as(u256, 0), record.original);
                try std.testing.expectEqual(self.expected, record.current);
                return;
            }
            return error.ExpectedStorageObservationMissing;
        }
    };
    var observations = StorageObserver{
        .address = contract,
        .key = 0,
        .expected = 42,
    };
    var executor = Berlin.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();

    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    try evmz.t.seedExecutorAccount(&executor, contract, .{
        .code = &.{
            0x60, 0x2a, // PUSH1 42
            0x60, 0x00, // PUSH1 0
            0x55, // SSTORE
            0x00, // STOP
        },
    });
    const observed = executor.observe(&observations);
    try observed.beginTransaction(execution_context, sender, contract);
    defer executor.discardStateTransition();
    const result = try executor.executeCallTransaction(sender, contract, &.{}, .legacy(100_000), 0);
    try executor.finalizeExecution();
    try observed.acceptStateTransition();

    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expectEqual(@as(usize, 1), observations.calls);
}

const StepEventKind = enum {
    start,
    end,
};

const StepOrderRecorder = struct {
    const Event = struct {
        kind: StepEventKind,
        opcode: u8,
        depth: u16,
        stack_top: ?u256 = null,
    };

    events: [128]Event = undefined,
    len: usize = 0,

    fn consume(self: *StepOrderRecorder, span: trace.TraceSpan) !void {
        var cursor = trace.TraceCursor.init(span);
        while (try cursor.next()) |event| switch (event) {
            .step_start => |view| self.append(.{
                .kind = .start,
                .opcode = view.row.opcode,
                .depth = view.frame.depth,
            }),
            .step_end => |view| self.append(.{
                .kind = .end,
                .opcode = view.row.opcode,
                .depth = view.frame.depth,
                .stack_top = if (view.state.stack.?.len == 0)
                    null
                else
                    view.state.stack.?[view.state.stack.?.len - 1],
            }),
            .frame_enter, .frame_leave => {},
        };
    }

    fn firstIndex(self: *const StepOrderRecorder, kind: StepEventKind, opcode: evmz.Opcode, depth: u16) ?usize {
        for (self.events[0..self.len], 0..) |event, index| {
            if (event.kind == kind and event.opcode == @backingInt(opcode) and event.depth == depth) return index;
        }
        return null;
    }

    fn hasDepthStartBetween(self: *const StepOrderRecorder, depth: u16, start_index: usize, end_index: usize) bool {
        for (self.events[start_index + 1 .. end_index]) |event| {
            if (event.kind == .start and event.depth == depth) return true;
        }
        return false;
    }

    fn append(self: *StepOrderRecorder, event: Event) void {
        std.debug.assert(self.len < self.events.len);
        self.events[self.len] = event;
        self.len += 1;
    }
};

fn executeHostCall(executor: anytype, msg: Host.Message) !Host.Result {
    var host_iface = executor.host();
    const result = try host_iface.call(msg);
    return result;
}

test "EIP-161 empty accounts do not exist from Spurious Dragon on" {
    const Cancun = evmz.t.Vm(.cancun) orelse return error.SkipZigTest;
    const sender = evmz.addr(0x1111);
    const probe = evmz.addr(0xaaaa);
    const seeded_empty = evmz.addr(0x00e0);

    // PUSH2 0x00e0, EXTCODEHASH, PUSH0, SSTORE, STOP
    const probe_code = evmz.t.bytecode(.{
        .PUSH2, 0x00,
        0xe0,   .EXTCODEHASH,
        .PUSH0, .SSTORE,
        .STOP,
    });

    // A reader may hand back an EIP-161-empty account: `MemoryStore` does it
    // for any address a fixture seeds without fields. EIP-1052 requires zero
    // for such an account, not the hash of empty code.
    {
        var executor = Cancun.Executor.init(std.testing.allocator, .{});
        defer executor.deinit();
        try evmz.t.seedExecutorAccount(&executor, seeded_empty, .{});
        try evmz.t.seedExecutorAccount(&executor, probe, .{ .code = &probe_code });
        _ = try executor.executeSystemCall(
            testExecutionContext(sender, 200_000),
            sender,
            probe,
            &.{},
            .legacy(200_000),
        );
        try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(probe, 0));
        try std.testing.expect(!try executor.state.accountExists(.fromAddress(seeded_empty)));
    }

    // Alive through balance alone: an ordinary codeless account still reports
    // the empty-code hash.
    {
        var executor = Cancun.Executor.init(std.testing.allocator, .{});
        defer executor.deinit();
        try evmz.t.seedExecutorAccount(&executor, seeded_empty, .{ .balance = 1 });
        try evmz.t.seedExecutorAccount(&executor, probe, .{ .code = &probe_code });
        _ = try executor.executeSystemCall(
            testExecutionContext(sender, 200_000),
            sender,
            probe,
            &.{},
            .legacy(200_000),
        );
        try std.testing.expectEqual(
            @as(u256, std.mem.readInt(u256, &evmz.crypto.keccak256_empty, .big)),
            try executor.getStorage(probe, 0),
        );
    }
}

test "discardAcceptedKeepingRows serves parent values without the reader" {
    const Latest = evmz.t.Vm(.latest).?;
    const target = evmz.addr(0xbbbb);
    const CountingReader = struct {
        inner: evmz.state.Reader,
        reads: usize = 0,

        fn loadAccount(ptr: *anyopaque, address: evmz.Address) anyerror!?evmz.state.Account {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.reads += 1;
            return self.inner.loadAccount(address);
        }

        fn loadCode(ptr: *anyopaque, code_hash: [32]u8) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.reads += 1;
            return self.inner.loadCode(code_hash);
        }

        fn getStorage(ptr: *anyopaque, address: evmz.Address, key: u256) anyerror!u256 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.reads += 1;
            return self.inner.getStorage(address, key);
        }

        const vtable: evmz.state.Reader.VTable = .{
            .loadAccount = loadAccount,
            .loadCode = loadCode,
            .getStorage = getStorage,
        };

        fn reader(self: *@This()) evmz.state.Reader {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var backing = evmz.state.MemoryStore.init(std.testing.allocator);
    defer backing.deinit();
    const account = try backing.getOrCreateAccount(target);
    account.account.balance = 10;
    try account.storage.put(7, 3);
    var counting: CountingReader = .{ .inner = backing.reader() };

    var executor = Latest.Executor.init(std.testing.allocator, .{
        .state = .{ .reader = counting.reader() },
    });
    defer executor.deinit();

    // Each attempt writes over the parent; the next must see the parent again,
    // cold, and only the first may reach the reader.
    var first_reads: usize = 0;
    for (0..3) |attempt| {
        try executor.beginStateTransition(testExecutionContext(target, 100_000));
        const load = try executor.state.loadStorage(.fromAddress(target), 7);
        try std.testing.expectEqual(@as(u256, 3), load.value);
        try std.testing.expectEqual(.cold, load.access_status);
        try std.testing.expectEqual(@as(u256, 10), try executor.getBalance(target));
        _ = try executor.state.storeStorage(.fromAddress(target), 7, 9);
        try executor.addBalance(target, 5);
        try std.testing.expectEqual(@as(u256, 9), try executor.getStorage(target, 7));
        executor.acceptStateTransition();
        executor.discardAcceptedKeepingRows();
        if (attempt == 0) first_reads = counting.reads;
    }
    try std.testing.expect(first_reads != 0);
    try std.testing.expectEqual(first_reads, counting.reads);

    // `restoreBranch` drops rows admitted after the snapshot. The next row takes
    // the dropped row's id and must keep its own parent value, not the dropped one's.
    const dropped = evmz.addr(0xcccc);
    const kept = evmz.addr(0xdddd);
    (try backing.getOrCreateAccount(dropped)).account.balance = 20;
    (try backing.getOrCreateAccount(kept)).account.balance = 30;
    var snapshot = try executor.branchSnapshot();
    defer snapshot.deinit();
    try executor.beginStateTransition(testExecutionContext(target, 100_000));
    try std.testing.expectEqual(@as(u256, 20), try executor.getBalance(dropped));
    try executor.addBalance(dropped, 1);
    executor.acceptStateTransition();
    executor.restoreBranch(&snapshot);

    try executor.beginStateTransition(testExecutionContext(target, 100_000));
    try std.testing.expectEqual(@as(u256, 30), try executor.getBalance(kept));
    try executor.addBalance(kept, 1);
    executor.acceptStateTransition();
    executor.discardAcceptedKeepingRows();

    const kept_reads = counting.reads;
    try executor.beginStateTransition(testExecutionContext(target, 100_000));
    try std.testing.expectEqual(@as(u256, 30), try executor.getBalance(kept));
    try std.testing.expectEqual(@as(u256, 10), try executor.getBalance(target));
    executor.acceptStateTransition();
    executor.discardAcceptedKeepingRows();
    try std.testing.expectEqual(kept_reads, counting.reads);
}

test "pre-Spurious-Dragon retains empty accounts as real state" {
    const TangerineWhistle = evmz.t.Vm(.tangerine_whistle) orelse return error.SkipZigTest;
    const seeded_empty = evmz.addr(0x00e0);
    var executor = TangerineWhistle.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try std.testing.expect(executor.state.world.retains_empty_accounts);
    executor.discardAccepted();
    try std.testing.expect(executor.state.world.retains_empty_accounts);
    try evmz.t.seedExecutorAccount(&executor, seeded_empty, .{});

    const attempt = executor.state.beginAttempt();
    executor.state.openSession();
    defer {
        executor.state.closeSession();
        executor.state.sealAttempt(attempt);
        executor.state.discardAttempt(attempt);
    }
    try std.testing.expect(try executor.state.accountExists(.fromAddress(seeded_empty)));
}

test "execution finalization permits settlement and outer rollback without reopening the session" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const target = evmz.addr(0xbbbb);
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    // A resource batch spans idle periods and must not count as active execution.
    executor.beginSystemCallBatch();
    defer executor.endSystemCallBatch();
    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, target);
    defer executor.discardStateTransition();
    _ = try executor.executeCallTransaction(sender, target, &.{}, .legacy(100_000), 0);
    _ = try executor.executeCallTransaction(sender, target, &.{}, .legacy(100_000), 0);
    try executor.addBalance(target, 3);
    var outer = executor.checkpoint();
    try executor.finalizeExecution();
    try executor.addBalance(target, 5);
    try std.testing.expectEqual(@as(u256, 8), try executor.getBalance(target));
    outer.restore();
    try std.testing.expectEqual(@as(u256, 3), try executor.getBalance(target));
    try std.testing.expectEqual(.closed, executor.execution_phase);
    try executor.finalizeExecution();
    executor.acceptStateTransition();

    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, target);
    _ = try executor.executeCallTransaction(sender, target, &.{}, .legacy(100_000), 0);
    try executor.commitTransaction();
    try std.testing.expectEqual(@as(u256, 3), try executor.getBalance(target));
}

test "reinvoked SELFDESTRUCT preserves CREATE nonce until finalization" {
    const Latest = evmz.t.Vm(.latest).?;
    const sender = evmz.addr(0xaaaa);
    const victim = evmz.address.create(sender, 0);
    const initial_nonce = Latest.spec.create.initial_nonce;
    const first_child = evmz.address.create(victim, initial_nonce);
    const second_child = evmz.address.create(victim, initial_nonce + 1);
    // Pass each call's value to an empty child, then revert on nonempty calldata
    // or SELFDESTRUCT to self. The reverting frame must undo its CREATE nonce bump.
    const runtime = comptime evmz.t.bytecode(.{
        .PUSH0,        .PUSH0,    .CALLVALUE, .CREATE, .POP,
        .CALLDATASIZE, .PUSH1,    11,         .JUMPI,  .ADDRESS,
        .SELFDESTRUCT, .JUMPDEST, .PUSH0,     .PUSH0,  .REVERT,
    });
    const init_code = comptime evmz.t.bytecode(.{.PUSH15}) ++ runtime ++ evmz.t.bytecode(.{
        .PUSH0, .MSTORE, .PUSH1, runtime.len, .PUSH1, 32 - runtime.len, .RETURN,
    });
    var executor = Latest.Executor.init(std.testing.allocator, .{});
    defer executor.deinit();
    try evmz.t.seedExecutorAccount(&executor, sender, .{ .balance = 1_000_000 });

    const request = try beginCreateScope(&executor, testExecutionContext(sender, 1_000_000), .{
        .sender = sender,
        .recipient = victim,
        .init_code = &init_code,
        .value = 7,
    }, .legacy(1_000_000));
    defer executor.discardStateTransition();
    try std.testing.expectEqual(
        Interpreter.Status.success,
        (try executor.executeMessage(request.message, request.gas)).status(),
    );

    var checkpoint = executor.checkpoint();
    defer checkpoint.deinit();
    const first = try executor.executeCallTransaction(sender, victim, &.{}, .legacy(1_000_000), 1);
    checkpoint.commit();
    try std.testing.expectEqual(Interpreter.Status.success, first.status());
    try std.testing.expectEqual(initial_nonce + 1, executor.cachedAccount(victim).?.nonce);
    try std.testing.expectEqual(@as(u256, 1), try executor.getBalance(first_child));

    checkpoint = executor.checkpoint();
    const reverted = try executor.executeCallTransaction(sender, victim, &.{1}, .legacy(1_000_000), 2);
    checkpoint.restore();
    try std.testing.expectEqual(Interpreter.Status.revert, reverted.status());
    try std.testing.expectEqual(initial_nonce + 1, executor.cachedAccount(victim).?.nonce);
    try std.testing.expect(executor.cachedAccount(second_child) == null);

    checkpoint = executor.checkpoint();
    const last = try executor.executeCallTransaction(sender, victim, &.{}, .legacy(1_000_000), 3);
    checkpoint.commit();
    try std.testing.expectEqual(Interpreter.Status.success, last.status());
    try std.testing.expectEqual(initial_nonce + 2, executor.cachedAccount(victim).?.nonce);
    try std.testing.expectEqualSlices(u8, &runtime, try executor.getCode(victim));
    try std.testing.expect(executor.cachedAccount(evmz.address.create(victim, 0)) == null);
    try std.testing.expect(executor.cachedAccount(evmz.address.create(victim, initial_nonce + 2)) == null);

    try executor.commitTransaction();
    try std.testing.expectEqual(@as(u64, 0), executor.cachedAccount(victim).?.nonce);
    try std.testing.expectEqual(@as(u256, 7), try executor.getBalance(victim));
    try std.testing.expectEqual(@as(usize, 0), (try executor.getCode(victim)).len);
    try std.testing.expectEqual(initial_nonce, executor.cachedAccount(first_child).?.nonce);
    try std.testing.expectEqual(initial_nonce, executor.cachedAccount(second_child).?.nonce);
    try std.testing.expectEqual(@as(u256, 1), try executor.getBalance(first_child));
    try std.testing.expectEqual(@as(u256, 3), try executor.getBalance(second_child));
}

test "execution finalization failure preserves the session and lifecycle changes" {
    const Latest = evmz.t.Vm(.latest).?;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var executor = Latest.Executor.init(failing.allocator(), .{});
    defer executor.deinit();
    const target = evmz.addr(0xbbbb);
    try executor.beginStateTransition(testExecutionContext(target, 100_000));
    defer executor.discardStateTransition();
    var creation = executor.checkpoint();
    try executor.state.initializeContract(.fromAddress(target), Latest.spec.create.initial_nonce);
    creation.commit();
    _ = try executor.state.setStorage(.fromAddress(target), 7, 11);
    {
        const destruction = executor.state.checkpoint();
        errdefer executor.state.revertToCheckpoint(destruction);
        _ = try executor.state.applySelfDestruct(.fromAddress(target), .fromAddress(target), .{
            .clear_balance = false,
            .mark_selfdestructed = true,
        }, false);
        executor.state.commitCheckpoint(destruction);
    }
    // Force the next finalization checkpoint to allocate an account undo.
    executor.state.journal.accounts.shrinkAndFree(executor.allocator, executor.state.journal.accounts.items.len);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, executor.finalizeExecution());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(.idle, executor.execution_phase);
    try std.testing.expect(executor.state.world.accountRow(executor.state.world.findAccount(.fromAddress(target)).?).flags.selfdestructed);
    try std.testing.expectEqual(@as(u256, 11), try executor.getStorage(target, 7));
    try executor.finalizeExecution();
    try std.testing.expectEqual(.closed, executor.execution_phase);
    try std.testing.expectEqual(@as(u256, 0), try executor.getStorage(target, 7));
}

test "execution finalization phase covers native dispatch and restores after errors" {
    const Native = struct {
        pub fn active(address: Address) bool {
            return Address.eql(address, evmz.addr(0x1234));
        }
        pub fn execute(_: *@This(), ctx: anytype, call: execution_values.NativeContractCall) !execution_values.NativeContractStep {
            try std.testing.expectEqual(.running, ctx.executor.execution_phase);
            if (call.child != null) return error.NativeProbeFailed;
            return .{ .call = .{
                .kind = .call,
                .recipient = evmz.addr(0xbbbb),
                .code_address = evmz.addr(0xbbbb),
                .sender = call.message.recipient,
                .gas = call.ledger.gas_left,
            } };
        }
    };
    const Latest = evmz.t.CustomVm(.latest, .{ .native_contract = Native }).?;
    var native: Native = .{};
    var executor = Latest.Executor.init(std.testing.allocator, .{ .native_contract = &native });
    defer executor.deinit();
    const sender = evmz.addr(0xaaaa);
    const target = evmz.addr(0x1234);
    try executor.beginTransaction(testExecutionContext(sender, 100_000), sender, target);
    defer executor.discardStateTransition();
    var dispatch_checkpoint = executor.checkpoint();
    defer dispatch_checkpoint.deinit();
    try std.testing.expectError(error.NativeProbeFailed, executor.executeCallTransaction(sender, target, &.{}, .legacy(100_000), 0));
    dispatch_checkpoint.restore();
    try std.testing.expectEqual(.idle, executor.execution_phase);
    try executor.finalizeExecution();
}

test "execution finalization phase covers direct prepared frames" {
    const Latest = evmz.t.Vm(.latest).?;
    const Probe = struct {
        executor: ?*Latest.Executor = null,
        called: bool = false,

        fn getBlockHash(ptr: *anyopaque, _: u64) !?u256 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try std.testing.expectEqual(.running, self.executor.?.execution_phase);
            try std.testing.expectEqual(@as(u32, 0), self.executor.?.frame_store.len());
            self.called = true;
            return 7;
        }
    };
    var probe = Probe{};
    var executor = Latest.Executor.init(std.testing.allocator, .{
        .block_hash_source = .{ .ptr = &probe, .vtable = &.{ .getBlockHash = Probe.getBlockHash } },
    });
    defer executor.deinit();
    probe.executor = &executor;
    const sender = evmz.addr(0xaaaa);
    const target = evmz.addr(0xbbbb);
    var context = testExecutionContext(sender, 100_000);
    context.block.number = 2;
    try executor.beginTransaction(context, sender, target);
    defer executor.discardStateTransition();
    var bytecode = try executor.prepareBytecode(&.{ 0x60, 1, 0x40, 0x50, 0x00 });
    defer bytecode.deinit(std.testing.allocator);
    executor.beginPreparedCodeExecution();
    defer executor.endPreparedCodeExecution();
    const result = try executor.executePreparedCallMessageDirect(.{
        .depth = 0,
        .kind = .call,
        .gas = 100_000,
        .sender = sender,
        .recipient = target,
        .code_address = target,
        .input_data = &.{},
        .value = 0,
    }, bytecode.view());
    try std.testing.expectEqual(Interpreter.Status.success, result.status());
    try std.testing.expect(probe.called);
    try std.testing.expectEqual(.idle, executor.execution_phase);
    try executor.finalizeExecution();
}
