//! Long-lived transaction benchmark over state-test fixtures, by default EVM2's
//! benchmark set in `fixtures/tx`.
//!
//! A fixture file holds one or more state tests, each one transaction on one
//! fork, and each test is a benchmark named by its key. A test first runs once
//! on a fresh host and must reach its post-state root. It then runs
//! repeatedly on one long-lived executor: block init, the
//! transaction, finish, and `discardAccepted`, so code and prepared code stay
//! warm across iterations while rows reload from the pre-state. Only that loop
//! is measured, in batches, so no clock read lands inside an iteration.
//!
//! Under the CodSpeed runner (`CODSPEED_RUNNER_MODE` set), the loop reports
//! through instrument-hooks: CPU simulation measures one fixed batch of warm
//! iterations, sized by gas, and walltime writes its rounds to
//! `$CODSPEED_PROFILE_FOLDER/results`. Otherwise
//! each test prints `name,fork,gas,iters,min_ns,median_ns,max_ns`, from
//! per-iteration means of each round.
const std = @import("std");
const evmz = @import("evmz");
const statetest = @import("statetest");
const build_options = @import("build_options");

const fixture = statetest.fixture;

const usage = "usage: evmz-tx-fixture [--rounds N] <fixture.json>...\n";
const uri_prefix = "bench/src/tx_fixture.zig::";
const round_ns = 50 * std.time.ns_per_ms;
const warmup_ns = 500 * std.time.ns_per_ms;
/// Warm iterations before the measured one under CPU simulation, where every
/// iteration costs the same and wall time is meaningless.
const simulation_warmup_iters = 2;
/// Gas one CPU-simulation window spends. Callgrind clears its simulated caches
/// when a window opens, so a short transaction measured alone costs mostly cold
/// misses; batching iterations up to this much gas amortizes them. Gas, unlike
/// wall time, gives the same batch on every run.
const simulation_window_gas = 2_000_000;

const Mode = enum {
    local,
    simulation,
    walltime,

    fn fromEnv(env: *const std.process.Environ.Map) !Mode {
        const value = env.get("CODSPEED_RUNNER_MODE") orelse return .local;
        if (std.mem.eql(u8, value, "walltime")) return .walltime;
        // The runner still passes the pre-rename `instrumentation` for simulation.
        if (std.mem.eql(u8, value, "simulation") or std.mem.eql(u8, value, "instrumentation"))
            return .simulation;
        return error.UnsupportedCodspeedMode;
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(allocator);
    _ = args.next();
    var rounds: usize = 20;
    var paths: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--rounds")) {
            rounds = try std.fmt.parseInt(usize, args.next() orelse return error.MissingRounds, 10);
        } else try paths.append(allocator, arg);
    }
    if (paths.items.len == 0 or rounds == 0) {
        std.debug.print(usage, .{});
        return error.InvalidArguments;
    }

    const mode = try Mode.fromEnv(init.environ_map);
    var hooks = try Hooks.init(mode);
    defer hooks.deinit();
    var results: std.ArrayList(walltime.Benchmark) = .empty;
    for (paths.items) |path| try runFixture(io, allocator, path, rounds, mode, &hooks, &results);
    if (mode == .walltime) try walltime.write(io, allocator, init.environ_map, results.items);
}

fn runFixture(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    rounds: usize,
    mode: Mode,
    hooks: *Hooks,
    results: *std.ArrayList(walltime.Benchmark),
) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .parse_numbers = false });
    const tests = fixture.asObject(value) orelse return error.MalformedFixture;
    for (tests.keys(), tests.values()) |name, test_value| {
        const document = fixture.asObject(test_value) orelse return error.MalformedFixture;
        const forks = fixture.asObject(document.get("post") orelse return error.MalformedFixture) orelse
            return error.MalformedFixture;
        if (forks.count() != 1) return error.ExpectedSingleFork;
        const vectors = fixture.asArray(forks.values()[0]) orelse return error.MalformedFixture;
        if (vectors.items.len != 1) return error.ExpectedSingleVector;
        const post = fixture.asObject(vectors.items[0]) orelse return error.MalformedFixture;
        const fork_name = forks.keys()[0];
        const expected_root = try fixture.parseBytesFromValue(allocator, post.get("hash") orelse
            return error.MalformedFixture);

        const case: Case = .{
            .name = name,
            .uri = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ uri_prefix, name }, 0),
            .fork = fork_name,
            .expected_root = expected_root,
            .rounds = rounds,
        };
        // Only the forks the vendored fixtures use: every fork compiles another engine.
        switch (fixture.parseStateFork(fork_name) orelse return error.UnsupportedFork) {
            inline .istanbul, .berlin, .cancun, .prague, .osaka => |revision| {
                const vector = try statetest.parseVector(revision, allocator, &document, &post, fork_name);
                try Bench(revision).run(io, allocator, vector, case, mode, hooks, results);
            },
            else => return error.UnsupportedFork,
        }
    }
}

const Case = struct {
    name: []const u8,
    uri: [:0]const u8,
    fork: []const u8,
    expected_root: []const u8,
    rounds: usize,
};

fn Bench(comptime revision: evmz.eth.Revision) type {
    const Vm = evmz.Vm(evmz.eth.specAt(revision));
    return struct {
        const Self = @This();

        executor: *Vm.Executor,
        env: evmz.Env,
        tx: evmz.Transaction,
        iterations: u64 = 1,
        failure: ?anyerror = null,

        /// One long-lived iteration; returns the block's gas used.
        fn step(self: *Self) !u64 {
            var block = try Vm.BlockExecution.init(self.executor, self.env);
            const gas_used = switch (try block.transact(self.tx)) {
                .included => block.finish().gas_used,
                .rejected => return error.TransactionRejected,
            };
            self.executor.discardAccepted();
            return gas_used;
        }

        fn loop(context: *anyopaque) callconv(.c) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            for (0..self.iterations) |_| _ = self.step() catch |err| {
                self.failure = err;
                return false;
            };
            return true;
        }

        fn measured(self: *Self) !void {
            if (!@call(.never_inline, __codspeed_root_frame__run, .{ self, &loop }))
                return self.failure.?;
        }

        fn run(
            io: std.Io,
            allocator: std.mem.Allocator,
            vector: statetest.Vector,
            case: Case,
            mode: Mode,
            hooks: *Hooks,
            results: *std.ArrayList(walltime.Benchmark),
        ) !void {
            // The transaction must reach the fixture's post-state root once.
            var host = try statetest.Host(revision, false).init(allocator, &vector.pre, vector.env);
            defer host.deinit();
            const checked = switch (try host.transact(vector.tx, null)) {
                .executed => |executed| executed,
                .rejected => return error.TransactionRejected,
            };
            if (checked.status != .success) return error.TransactionFailed;
            const state_root = try host.stateRoot(allocator);
            if (!std.mem.eql(u8, &state_root, case.expected_root)) return error.StateRootMismatch;
            const gas = checked.gas.used;

            var store = evmz.state.MemoryStore.init(std.heap.smp_allocator);
            defer store.deinit();
            try fixture.seedMemoryStore(allocator, &store, &vector.pre);
            var pool = evmz.prepared_code.InMemoryPreparedPool.init(std.heap.smp_allocator);
            defer pool.deinit();
            var executor = Vm.Executor.init(std.heap.smp_allocator, .{
                .state = .{ .reader = store.reader() },
                .prepared_code_backend = pool.backend(),
                .block_hash_source = statetest.BlockHashSource.source(),
            });
            defer executor.deinit();
            var self: Self = .{ .executor = &executor, .env = vector.env, .tx = vector.tx };

            // Warm up, checking that every iteration spends the checked gas.
            var warmup_iters: u64 = 0;
            const warmup_start = std.Io.Clock.awake.now(io);
            var warmup_elapsed: u64 = 0;
            while (if (mode == .simulation)
                warmup_iters < simulation_warmup_iters
            else
                warmup_iters < 2 or warmup_elapsed < warmup_ns)
            {
                if (try self.step() != gas) return error.GasMismatch;
                warmup_iters += 1;
                warmup_elapsed = @intCast(warmup_start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
            }

            if (mode == .simulation) {
                self.iterations = @max(1, simulation_window_gas / gas);
                try hooks.startBenchmark();
                try self.measured();
                try hooks.stopBenchmark();
                return hooks.executedBenchmark(case.uri);
            }

            self.iterations = @max(1, round_ns * warmup_iters / @max(1, warmup_elapsed));
            const times = try allocator.alloc(u64, case.rounds);
            try hooks.startBenchmark();
            for (times) |*time| {
                const start = std.Io.Clock.awake.now(io);
                try self.measured();
                time.* = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
            }
            try hooks.stopBenchmark();
            try hooks.executedBenchmark(case.uri);

            switch (mode) {
                .walltime => try results.append(allocator, try .init(allocator, case, self.iterations, times, .{
                    .warmup_iters = warmup_iters,
                    .warmup_ns = warmup_elapsed,
                })),
                .local => {
                    const per_iter = try allocator.alloc(u64, times.len);
                    for (per_iter, times) |*mean, time| mean.* = time / self.iterations;
                    std.mem.sortUnstable(u64, per_iter, {}, std.sort.asc(u64));
                    var buffer: [256]u8 = undefined;
                    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
                    try stdout.interface.print("{s},{s},{d},{d},{d},{d},{d}\n", .{
                        case.name,   case.fork,                  gas,                        self.iterations,
                        per_iter[0], per_iter[per_iter.len / 2], per_iter[per_iter.len - 1],
                    });
                    try stdout.interface.flush();
                },
                .simulation => unreachable,
            }
        }
    };
}

/// CodSpeed roots flamegraphs at a symbol whose name starts with
/// `__codspeed_root_frame__`. Exporting keeps the name unmangled.
export fn __codspeed_root_frame__run(
    context: *anyopaque,
    measured: *const fn (*anyopaque) callconv(.c) bool,
) callconv(.c) bool {
    return measured(context);
}

/// CodSpeed's instrument-hooks C library, linked only when the build passes
/// `-Dcodspeed-hooks`. Without it, every call is a no-op and only local mode runs.
const Hooks = struct {
    handle: ?*Handle,

    const Handle = opaque {};
    const integration_name = "evmz-tx-fixture";
    const integration_version = "0.1.0";

    extern fn instrument_hooks_init() ?*Handle;
    extern fn instrument_hooks_deinit(?*Handle) void;
    extern fn instrument_hooks_is_instrumented(?*Handle) bool;
    extern fn instrument_hooks_set_integration(?*Handle, [*:0]const u8, [*:0]const u8) u8;
    extern fn instrument_hooks_start_benchmark(?*Handle) u8;
    extern fn instrument_hooks_stop_benchmark(?*Handle) u8;
    extern fn instrument_hooks_set_executed_benchmark(?*Handle, i32, [*:0]const u8) u8;

    fn init(mode: Mode) !Hooks {
        if (mode == .local) return .{ .handle = null };
        if (comptime build_options.codspeed) {
            const handle = instrument_hooks_init() orelse return error.CodspeedHooksInit;
            errdefer instrument_hooks_deinit(handle);
            if (!instrument_hooks_is_instrumented(handle)) return error.CodspeedNotInstrumented;
            try check(instrument_hooks_set_integration(handle, integration_name, integration_version));
            return .{ .handle = handle };
        } else return error.CodspeedHooksNotBuilt;
    }

    fn deinit(self: *Hooks) void {
        if (comptime build_options.codspeed) if (self.handle) |handle| instrument_hooks_deinit(handle);
    }

    fn startBenchmark(self: *Hooks) !void {
        if (comptime build_options.codspeed) if (self.handle) |handle|
            try check(instrument_hooks_start_benchmark(handle));
    }

    fn stopBenchmark(self: *Hooks) !void {
        if (comptime build_options.codspeed) if (self.handle) |handle|
            try check(instrument_hooks_stop_benchmark(handle));
    }

    fn executedBenchmark(self: *Hooks, uri: [:0]const u8) !void {
        if (comptime build_options.codspeed) if (self.handle) |handle|
            try check(instrument_hooks_set_executed_benchmark(handle, std.c.getpid(), uri));
    }

    fn check(status: u8) !void {
        if (status != 0) return error.CodspeedHooksFailed;
    }
};

/// The walltime results file the CodSpeed runner reads, one per process.
const walltime = struct {
    const Benchmark = struct {
        name: []const u8,
        uri: []const u8,
        config: struct { warmup_time_ns: ?f64 },
        stats: Stats,

        const Warmup = struct { warmup_iters: u64, warmup_ns: u64 };

        /// `times` holds the duration of each round of `iters` iterations.
        fn init(allocator: std.mem.Allocator, case: Case, iters: u64, times: []const u64, warmup: Warmup) !Benchmark {
            const per_iter = try allocator.alloc(f64, times.len);
            var total: u64 = 0;
            for (per_iter, times) |*mean, time| {
                mean.* = @floatFromInt(time / iters);
                total += time;
            }
            std.mem.sortUnstable(f64, per_iter, {}, std.sort.asc(f64));
            const n: f64 = @floatFromInt(per_iter.len);
            var sum: f64 = 0;
            for (per_iter) |x| sum += x;
            const mean = sum / n;
            var squares: f64 = 0;
            for (per_iter) |x| squares += (x - mean) * (x - mean);
            const stdev = if (per_iter.len < 2) 0 else @sqrt(squares / (n - 1));
            const q1 = quantile(per_iter, 0.25);
            const q3 = quantile(per_iter, 0.75);
            const iqr = q3 - q1;
            var iqr_outliers: u64 = 0;
            var stdev_outliers: u64 = 0;
            for (per_iter) |x| {
                if (x < q1 - 1.5 * iqr or x > q3 + 1.5 * iqr) iqr_outliers += 1;
                if (x < mean - 3 * stdev or x > mean + 3 * stdev) stdev_outliers += 1;
            }
            return .{
                .name = case.name,
                .uri = case.uri,
                .config = .{ .warmup_time_ns = @floatFromInt(warmup.warmup_ns) },
                .stats = .{
                    .min_ns = per_iter[0],
                    .max_ns = per_iter[per_iter.len - 1],
                    .mean_ns = mean,
                    .stdev_ns = stdev,
                    .q1_ns = q1,
                    .median_ns = quantile(per_iter, 0.5),
                    .q3_ns = q3,
                    .rounds = per_iter.len,
                    .total_time = @as(f64, @floatFromInt(total)) / std.time.ns_per_s,
                    .iqr_outlier_rounds = iqr_outliers,
                    .stdev_outlier_rounds = stdev_outliers,
                    .iter_per_round = iters,
                    .warmup_iters = warmup.warmup_iters,
                },
            };
        }
    };

    const Stats = struct {
        min_ns: f64,
        max_ns: f64,
        mean_ns: f64,
        stdev_ns: f64,
        q1_ns: f64,
        median_ns: f64,
        q3_ns: f64,
        rounds: u64,
        /// Seconds.
        total_time: f64,
        iqr_outlier_rounds: u64,
        stdev_outlier_rounds: u64,
        iter_per_round: u64,
        warmup_iters: u64,
    };

    /// Linear interpolation between the closest ranks of sorted `values`.
    fn quantile(values: []const f64, q: f64) f64 {
        const rank = q * @as(f64, @floatFromInt(values.len - 1));
        const low: usize = @intFromFloat(@floor(rank));
        const high = @min(low + 1, values.len - 1);
        return values[low] + (rank - @floor(rank)) * (values[high] - values[low]);
    }

    fn write(
        io: std.Io,
        allocator: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        benchmarks: []const Benchmark,
    ) !void {
        const pid = std.c.getpid();
        const folder = env.get("CODSPEED_PROFILE_FOLDER") orelse return error.MissingCodspeedProfileFolder;
        const dir = try std.fs.path.join(allocator, &.{ folder, "results" });
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const json = try std.json.Stringify.valueAlloc(allocator, .{
            .creator = .{ .name = Hooks.integration_name, .version = Hooks.integration_version, .pid = pid },
            .instrument = .{ .type = "walltime" },
            .benchmarks = benchmarks,
        }, .{});
        const path = try std.fmt.allocPrint(allocator, "{s}/{d}.json", .{ dir, pid });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
    }
};
