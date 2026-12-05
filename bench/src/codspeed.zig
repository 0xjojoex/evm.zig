//! CodSpeed harness: runs the VM-loop fixtures and the transaction-loop cases once each inside
//! a CodSpeed measurement window, through the `instrument-hooks` library.
//!
//! Run it under the `codspeed` runner from the `bench` directory:
//!
//!     zig build codspeed -Doptimize=ReleaseFast
//!     codspeed run -m simulation -- ./zig-out/bin/evmz-codspeed
//!
//! Each benchmark keeps the scope of the lane it mirrors. A VM-loop benchmark times one
//! bound-interpreter `execute()` call, with deployment, bytecode analysis and frame setup
//! outside the window, like `vm-loop --engine evmz`. A transaction-loop benchmark times a batch
//! of complete legacy transactions on a long-lived VM, like `tx-loop`.
//!
//! The window holds a single run because CPU simulation is deterministic. One untimed run
//! before it brings the allocator to the state the timed run sees.
const std = @import("std");
const evmz = @import("evmz");
const common = @import("common.zig");
const vm_loop = @import("vm_loop.zig");
const tx_loop = @import("tx_loop.zig");
const Hooks = @import("instrument_hooks.zig").Hooks;

const revision: evmz.eth.Revision = .amsterdam;
const Vm = evmz.Vm(evmz.eth.specAt(revision));

/// Repository-relative path of this file: the prefix of every benchmark URI.
const uri_file = "bench/src/codspeed.zig";
const integration_name = "evmz-codspeed";
const integration_version = "0.1.0";

const default_fixtures_dir = "fixtures/vm-loop";
const max_fixture_text_size = 16 * 1024;

/// The VM-core set `zig build compare` runs.
const vm_loop_fixtures = [_][]const u8{
    "arithmetic-loop",
    "memory-mstore-loop",
    "keccak-loop",
    "ten-thousand-hashes",
    "storage-sload-loop",
    "storage-sstore-loop",
    "log0-loop",
    "log0-data32-loop",
    "log4-loop",
    "log4-data32-loop",
    "erc20-mint",
    "erc20-transfer",
    "erc20-approval-transfer",
    "snailtracer",
};

const TxLoopBench = struct {
    case: tx_loop.Case,
    code_cache: bool,
};

const tx_loop_benches = [_]TxLoopBench{
    .{ .case = .eth_transfer, .code_cache = true },
    .{ .case = .stop_call, .code_cache = true },
    .{ .case = .erc20_transfer, .code_cache = true },
    .{ .case = .erc20_transfer, .code_cache = false },
};

/// Transactions per timed transaction-loop batch.
const tx_loop_txs = 100;

const Options = struct {
    fixtures_dir: []const u8 = default_fixtures_dir,
    filter: ?[]const u8 = null,
    list: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const allocator = try common.benchmarkAllocator(init);
    const io = init.io;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();

    var options = Options{};
    while (args.next()) |arg_z| {
        const arg = arg_z[0..arg_z.len];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--filter")) {
            options.filter = args.next() orelse return error.MissingFilter;
        } else if (common.stripPrefix(arg, "--filter=")) |value| {
            options.filter = value;
        } else if (std.mem.eql(u8, arg, "--fixtures-dir")) {
            options.fixtures_dir = args.next() orelse return error.MissingFixturesDir;
        } else if (common.stripPrefix(arg, "--fixtures-dir=")) |value| {
            options.fixtures_dir = value;
        } else if (std.mem.eql(u8, arg, "--list")) {
            options.list = true;
        } else {
            return error.UnknownArgument;
        }
    }

    const hooks = try Hooks.init();
    defer hooks.deinit();
    try hooks.setIntegration(integration_name, integration_version);
    if (!options.list and !hooks.isInstrumented()) {
        std.debug.print("not running under the codspeed runner: benchmarks run unmeasured\n", .{});
    }

    var uri_buffer: [256]u8 = undefined;
    for (vm_loop_fixtures) |fixture| {
        const uri = try std.fmt.bufPrintSentinel(&uri_buffer, "{s}::vm_loop::{s}", .{ uri_file, fixture }, 0);
        if (!selected(options, uri)) continue;
        if (!options.list) try benchVmLoop(io, allocator, hooks, options.fixtures_dir, fixture, uri);
        std.debug.print("{s}\n", .{uri});
    }
    for (tx_loop_benches) |bench| {
        const uri = try std.fmt.bufPrintSentinel(&uri_buffer, "{s}::tx_loop::{s}[{s}]", .{
            uri_file,
            @tagName(bench.case),
            if (bench.code_cache) "code_cache" else "no_code_cache",
        }, 0);
        if (!selected(options, uri)) continue;
        if (!options.list) try benchTxLoop(io, allocator, hooks, options.fixtures_dir, bench, uri);
        std.debug.print("{s}\n", .{uri});
    }
}

fn printUsage() void {
    std.debug.print(
        \\Usage:
        \\  codspeed run -m simulation -- ./zig-out/bin/evmz-codspeed [options]
        \\
        \\Options:
        \\  --filter <text>         only run benchmarks whose URI contains <text>
        \\  --fixtures-dir <path>   VM-loop fixture root, default fixtures/vm-loop
        \\  --list                  print the benchmark URIs without running them
        \\
    , .{});
}

fn selected(options: Options, uri: []const u8) bool {
    const filter = options.filter orelse return true;
    return std.mem.indexOf(u8, uri, filter) != null;
}

/// Calls `Context.run` between `hooks.start` and `hooks.stop`, inside the root frame that
/// CodSpeed uses as the root of the flame graph.
fn measure(hooks: Hooks, uri: [*:0]const u8, comptime Context: type, context: *Context) !void {
    const Trampoline = struct {
        fn call(opaque_context: *anyopaque) callconv(.c) void {
            const ctx: *Context = @ptrCast(@alignCast(opaque_context));
            ctx.result = ctx.run();
        }
    };
    try hooks.start();
    @call(.never_inline, __codspeed_root_frame__run, .{ context, &Trampoline.call });
    try hooks.stop();
    try context.result;
    try hooks.setExecutedBenchmark(uri);
}

/// CodSpeed finds the flame graph root by the `__codspeed_root_frame__` symbol prefix, so this
/// function is exported to keep that exact symbol name, and is never inlined.
export fn __codspeed_root_frame__run(
    context: *anyopaque,
    run: *const fn (*anyopaque) callconv(.c) void,
) callconv(.c) void {
    run(context);
}

const FixtureCall = struct {
    host: common.CountingHost,
    host_iface: evmz.Host = undefined,
    msg: evmz.Host.Message,
    frame: Vm.Interpreter.OwnedCallFrame = undefined,
    result: anyerror!void = {},
    status_ok: bool = false,

    /// Binds a fresh host and frame; `self` must not move afterwards.
    fn init(
        self: *FixtureCall,
        allocator: std.mem.Allocator,
        profile: common.HostProfile,
        bytecode: *const evmz.Bytecode,
        call_data: []const u8,
        gas_limit: u64,
    ) !void {
        self.* = .{
            .host = .init(allocator, profile),
            .msg = .{
                .depth = 0,
                .kind = .call,
                .gas = @intCast(gas_limit),
                .recipient = common.contract_address,
                .sender = common.caller_address,
                .input_data = call_data,
                .value = 0,
                .code_address = common.contract_address,
            },
        };
        errdefer self.host.deinit();
        self.host_iface = self.host.host();
        self.frame = try .init(allocator, .{
            .host = &self.host_iface,
            .msg = &self.msg,
            .execution_context = &common.static_execution_context,
            .source = .{ .bytecode = bytecode.view() },
        });
    }

    fn deinit(self: *FixtureCall) void {
        self.frame.deinit();
        self.host.deinit();
    }

    fn run(self: *FixtureCall) anyerror!void {
        var interpreter = self.frame.interpreter();
        const result = try interpreter.execute();
        self.status_ok = result.status() == .success;
    }

    fn check(self: *FixtureCall, profile: common.HostProfile) !void {
        if (!self.status_ok) return error.CallFailed;
        try common.rejectNullHostTouches(profile, self.host.counters);
    }
};

fn benchVmLoop(
    io: std.Io,
    allocator: std.mem.Allocator,
    hooks: Hooks,
    fixtures_dir: []const u8,
    fixture: []const u8,
    uri: [*:0]const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ fixtures_dir, fixture });
    const call_data_hex = try readFixtureText(io, arena, dir, "calldata.hex") orelse "";
    const call_data = try common.decodeHexAlloc(arena, call_data_hex);
    const profile: common.HostProfile = if (try readFixtureText(io, arena, dir, "host-profile.txt")) |text|
        common.parseHostProfile(std.mem.trim(u8, text, " \t\r\n")) orelse return error.InvalidHostProfile
    else
        .null;
    const gas_limit: u64 = if (try readFixtureText(io, arena, dir, "gas-limit.txt")) |text|
        try std.fmt.parseUnsigned(u64, std.mem.trim(u8, text, " \t\r\n"), 10)
    else
        @intCast(common.max_gas);

    var deploy_host = common.CountingHost.init(allocator, profile);
    defer deploy_host.deinit();
    var deploy_host_iface = deploy_host.host();
    const init_path = try std.fmt.allocPrint(arena, "{s}/init.hex", .{dir});
    const runtime_code = try vm_loop.loadRuntimeCode(revision, io, allocator, &deploy_host_iface, init_path);
    defer allocator.free(runtime_code);

    var bytecode = try evmz.Bytecode.init(allocator, runtime_code);
    defer bytecode.deinit(allocator);

    {
        var warmup: FixtureCall = undefined;
        try warmup.init(allocator, profile, &bytecode, call_data, gas_limit);
        defer warmup.deinit();
        try warmup.run();
        try warmup.check(profile);
    }

    var call: FixtureCall = undefined;
    try call.init(allocator, profile, &bytecode, call_data, gas_limit);
    defer call.deinit();
    try measure(hooks, uri, FixtureCall, &call);
    try call.check(profile);
}

fn readFixtureText(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
) !?[]const u8 {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_fixture_text_size)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn benchTxLoop(
    io: std.Io,
    allocator: std.mem.Allocator,
    hooks: Hooks,
    fixtures_dir: []const u8,
    bench: TxLoopBench,
    uri: [*:0]const u8,
) !void {
    const Runner = tx_loop.Runner(Vm);

    var memory = evmz.state.MemoryStore.init(allocator);
    defer memory.deinit();
    (try memory.getOrCreateAccount(tx_loop.sender)).account.balance = tx_loop.sender_balance;

    var pool = evmz.InMemoryPreparedPool.init(allocator);
    defer pool.deinit();
    var runner: Runner = .{ .vm = .init(allocator, .{
        .state = .{ .reader = memory.reader() },
        .prepared_code_backend = if (bench.code_cache) pool.backend() else null,
    }) };
    defer runner.vm.deinit();

    const workload = try runner.prepare(io, allocator, .{
        .case = bench.case,
        .spec = revision,
        .repeats = 1,
        .warmups = 1,
        .txs = tx_loop_txs,
        .code_cache = bench.code_cache,
        .fixtures_dir = fixtures_dir,
    });
    _ = try runner.runBatch(&workload, tx_loop_txs);

    const Batch = struct {
        runner: *Runner,
        workload: *const @TypeOf(workload),
        result: anyerror!void = {},

        fn run(self: *@This()) anyerror!void {
            _ = try self.runner.runBatch(self.workload, tx_loop_txs);
        }
    };
    var batch: Batch = .{ .runner = &runner, .workload = &workload };
    try measure(hooks, uri, Batch, &batch);
}
