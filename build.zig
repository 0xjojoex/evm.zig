const std = @import("std");
const Translator = @import("translate_c").Translator;

/// The package version, `build.zig.zon` `.version`. The CLI and the EEST runner
/// report it, so a release commit changes only the manifest.
pub const version: []const u8 = @import("build.zig.zon").version;

const ZiskConfig = struct {
    version: []const u8,
    commit: []const u8,
    rust_toolchain: []const u8,
};

const zisk: ZiskConfig = .{
    .version = "1.4.0-alpha",
    .commit = "64a1f1664184e76053686745d50c6b9aaa51b034",
    .rust_toolchain = "zisk-4.1.0",
};

const EvmzBuildConfig = struct {
    profile: Profile,
    native_keccak: KeccakBackend,
    mcl_jit: bool,
};

const PackageModules = struct {
    ssz: *std.Build.Module,
    rlp: *std.Build.Module,
    mpt: *std.Build.Module,
    stdx: *std.Build.Module,
};

const EvmzModuleConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    build_options: *std.Build.Step.Options,
    stateless_profile: *std.Build.Module,
    packages: PackageModules,
    native_precompiles: ?NativePrecompileDeps = null,
    xkcp: ?*std.Build.Step.Compile = null,
    libsecp256k1: ?*std.Build.Dependency = null,
    omit_frame_pointer: ?bool = null,
    pic: ?bool = null,
    guest: bool = false,
    strip: ?bool = null,
    exported: bool = false,
};

const TestConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    packages: PackageModules,
    stateless_profile: *std.Build.Module,
    native_build_options: *std.Build.Step.Options,
    native_test_options: *std.Build.Step.Options,
    native_test_options_all: *std.Build.Step.Options,
    zkvm_test_options: *std.Build.Step.Options,
    zkvm_test_options_all: *std.Build.Step.Options,
    native_precompiles: NativePrecompileDeps,
    xkcp: ?*std.Build.Step.Compile,
    libsecp256k1: ?*std.Build.Dependency,
    selected_profile: Profile,
};

const TestSteps = struct {
    native: *std.Build.Step,
    native_all: *std.Build.Step,
    zkvm: *std.Build.Step,
    zkvm_all: *std.Build.Step,
    packages: *std.Build.Step,
    selected: *std.Build.Step,
};

const GuestPayloadSteps = struct {
    tests: *std.Build.Step,
    abi: *std.Build.Step,
};

pub fn build(b: *std.Build) void {
    if (b.pkg_hash.len == 0) addZiskConfig(b);

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const core = b.option(
        bool,
        "core",
        "Configure the evmz core; false exports only the SSZ, RLP, and MPT modules",
    ) orelse true;
    if (!core) {
        _ = createPackageModules(b, target, optimize, null, true);
        return;
    }
    checkWasmTarget(target);
    const profile = b.option(Profile, "profile", "Build profile") orelse .native;
    const is_native_profile = profile == .native;
    const requested_native_keccak = b.option(
        KeccakOption,
        "native-keccak",
        "Native Keccak backend; auto (default): xkcp on x86_64 and macOS aarch64, else std",
    ) orelse .auto;
    const native_keccak = resolveNativeKeccak(profile, target, requested_native_keccak);
    const pic = b.option(bool, "pic", "Build the public evmz module as position-independent code") orelse false;
    const mcl_jit = b.option(
        bool,
        "mcl-jit",
        "Use mcl's JIT for BN254 on x86_64 targets with ADX and BMI2; the host must allow executable memory",
    ) orelse false;
    const evmz_build = EvmzBuildConfig{
        .profile = profile,
        .native_keccak = native_keccak,
        .mcl_jit = mcl_jit,
    };
    const stateless_schemas = b.option(
        []const []const u8,
        "stateless-schema",
        "Stateless wire schema id compiled into the router, e.g. 0x1501 (repeatable; default all known)",
    ) orelse &.{};
    const native_build_options = buildOptions(
        b,
        .native,
        native_keccak,
        stateless_schemas,
        null,
        .native,
    );
    const zkvm_build_options = buildOptions(
        b,
        .zkvm,
        .std,
        stateless_schemas,
        null,
        .native,
    );
    const test_forks = b.option(
        TestForks,
        "test-forks",
        "Fork revisions compiled into unit tests (ci always builds all)",
    ) orelse .dev;
    const native_test_options = buildOptions(b, .native, native_keccak, stateless_schemas, test_forks, .native);
    const native_test_options_all = buildOptions(b, .native, native_keccak, stateless_schemas, .all, .native);
    const zkvm_test_options = buildOptions(b, .zkvm, .std, stateless_schemas, test_forks, .native);
    const zkvm_test_options_all = buildOptions(b, .zkvm, .std, stateless_schemas, .all, .native);
    const stateless_profile_none_mod = b.createModule(.{
        .root_source_file = b.path("guest/profile_none.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bench_optimize = b.option(
        std.lang.Optimize,
        "bench-optimize",
        "Optimization mode forwarded to benchmark runners",
    ) orelse .fast;
    const bench_support_min = b.option(
        []const u8,
        "bench-support-min",
        "Minimum Ethereum revision compiled into the VM-loop benchmark",
    );
    const bench_support_max = b.option(
        []const u8,
        "bench-support-max",
        "Maximum Ethereum revision compiled into the VM-loop benchmark",
    );
    const bench_micro_filter = b.option(
        []const u8,
        "micro-filter",
        "Only run benchmark micro tests whose names contain this filter",
    );
    const frame_pointers = b.option(
        bool,
        "frame-pointers",
        "Keep frame pointers in native artifacts (default: debug and safe builds only)",
    );
    const c_api_revisions = b.option(
        CApiRevisions,
        "c-api-revisions",
        "Revisions compiled into libevmz (default: the recent four)",
    ) orelse .recent;
    // Frame pointers cost ~3 instructions per tail-dispatch handler. A safe
    // build exists to produce a readable crash, so it keeps them; fast and
    // small builds omit them to match the benchmarked artifacts.
    const omit_frame_pointer = !(frame_pointers orelse (optimize == .debug or optimize == .safe));
    // Guest cycles are the cost on a zkVM, so every release guest omits them
    // and `-Dframe-pointers` does not reach it.
    const omit_guest_frame_pointer = optimize != .debug;

    const packages = createPackageModules(b, target, optimize, null, true);
    const native_evmz_mod = createEvmzModule(b, .{
        .target = target,
        .optimize = optimize,
        .build_options = native_build_options,
        .stateless_profile = stateless_profile_none_mod,
        .packages = packages,
        .omit_frame_pointer = omit_frame_pointer,
        .pic = if (pic) true else null,
        .exported = is_native_profile,
    });
    const zkvm_evmz_mod = createEvmzModule(b, .{
        .target = target,
        .optimize = optimize,
        .build_options = zkvm_build_options,
        .stateless_profile = stateless_profile_none_mod,
        .packages = packages,
        .omit_frame_pointer = omit_guest_frame_pointer,
        .pic = if (pic) true else null,
        .exported = !is_native_profile,
    });
    const evmz_mod = if (is_native_profile) native_evmz_mod else zkvm_evmz_mod;

    // A parent requesting the zkVM module supplies its guest accelerator
    // provider at link time. Repository test and guest steps still configure
    // native providers when this package is the top-level build.
    if (!is_native_profile and b.pkg_hash.len != 0) return;

    // The fixture tools are repository-only and not exported; `eest/` builds
    // its own copies from this package's `tools/` sources.
    const fixtures_mod = b.createModule(.{
        .root_source_file = b.path("tools/fixtures.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "evmz", .module = native_evmz_mod }},
    });
    const statetest_mod = b.createModule(.{
        .root_source_file = b.path("tools/statetest/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = native_evmz_mod },
            .{ .name = "fixtures", .module = fixtures_mod },
        },
    });
    const blocktest_mod = b.createModule(.{
        .root_source_file = b.path("tools/blocktest/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = native_evmz_mod },
            .{ .name = "fixtures", .module = fixtures_mod },
        },
    });

    const use_xkcp = native_keccak == .xkcp;
    const xkcp_dep = if (use_xkcp) b.lazyDependency("xkcp", .{}) else null;
    if (use_xkcp and xkcp_dep == null) return;
    const xkcp_object = if (xkcp_dep) |dep|
        buildXkcpObject(b, target, optimize, dep, if (pic) "xkcp-pic" else "xkcp", if (pic) true else null)
    else
        null;
    if (xkcp_dep) |dep| {
        const install_license = b.addInstallFile(dep.path("LICENSE"), "share/licenses/evmz/XKCP.txt");
        b.getInstallStep().dependOn(&install_license.step);
    }
    // libsecp256k1 is the only native secp256k1 provider: native builds already
    // compile C for the precompiles, and one backend keeps signing, ECDH, and
    // recovery on a single audited implementation. Its sources compile into
    // each consuming module (see `addNativeSecp256k1`) so Zig binds upstream
    // directly through `src/crypto/libsecp256k1.zig`.
    const libsecp256k1_dep = b.lazyDependency("libsecp256k1", .{}) orelse return;
    {
        const install_license = b.addInstallFile(libsecp256k1_dep.path("COPYING"), "share/licenses/evmz/libsecp256k1.txt");
        b.getInstallStep().dependOn(&install_license.step);
    }
    const native_precompile_deps = nativePrecompileDeps(
        b,
        target,
        optimize,
        if (pic) true else null,
        mcl_jit,
    ) orelse return;
    addPrecompileNative(b, native_evmz_mod, native_precompile_deps);
    addNativeKeccak(native_evmz_mod, xkcp_object);
    addNativeSecp256k1(native_evmz_mod, libsecp256k1_dep);

    const mpt_mod = packages.mpt;

    const core_check = b.addObject(.{
        .name = "evmz",
        .root_module = evmz_mod,
    });
    core_check.use_llvm = true;
    b.default_step.dependOn(&core_check.step);
    b.step("check", "Compile the public evmz module").dependOn(&core_check.step);

    const tidy_step = addTidy(b);
    const fmt_step = addFmtCheck(b);
    const check_guest_elf_tests = addCheckGuestElf(b);
    const check_wasm_bswap_tests = addCheckWasmBswapTests(b);
    const check_zisk_failure_status_tests = addCheckZiskFailureStatus(b);

    const debug_cli_mod = b.createModule(.{
        .root_source_file = b.path("tools/debug/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "evmz", .module = native_evmz_mod }},
    });

    const statetest_cli_mod = b.createModule(.{
        .root_source_file = b.path("tools/statetest/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = native_evmz_mod },
            .{ .name = "statetest", .module = statetest_mod },
        },
    });
    const statetest_tests = b.addTest(.{ .root_module = statetest_cli_mod });
    statetest_tests.use_llvm = true;
    const run_statetest_tests = b.addRunArtifact(statetest_tests);
    const fixtures_tests = b.addTest(.{ .root_module = fixtures_mod });
    fixtures_tests.use_llvm = true;
    const run_fixtures_tests = b.addRunArtifact(fixtures_tests);
    const statetest_test_step = b.step("statetest-test", "Test state-test tooling");
    statetest_test_step.dependOn(&run_statetest_tests.step);
    statetest_test_step.dependOn(&run_fixtures_tests.step);

    const blocktest_cli_mod = b.createModule(.{
        .root_source_file = b.path("tools/blocktest/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = native_evmz_mod },
            .{ .name = "blocktest", .module = blocktest_mod },
        },
    });
    const blocktest_tests = b.addTest(.{ .root_module = blocktest_cli_mod });
    blocktest_tests.use_llvm = true;
    const run_blocktest_tests = b.addRunArtifact(blocktest_tests);
    const blocktest_module_tests = b.addTest(.{ .root_module = blocktest_mod });
    blocktest_module_tests.use_llvm = true;
    const run_blocktest_module_tests = b.addRunArtifact(blocktest_module_tests);
    const blocktest_test_step = b.step("blocktest-test", "Test block-test tooling");
    blocktest_test_step.dependOn(&run_blocktest_tests.step);
    blocktest_test_step.dependOn(&run_blocktest_module_tests.step);

    const t8n_mod = b.createModule(.{
        .root_source_file = b.path("tools/t8n/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "evmz", .module = native_evmz_mod }},
    });
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("tools/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "t8n", .module = t8n_mod },
            .{ .name = "statetest", .module = statetest_cli_mod },
            .{ .name = "blocktest", .module = blocktest_cli_mod },
            .{ .name = "debug", .module = debug_cli_mod },
        },
    });
    const cli_options = b.addOptions();
    cli_options.addOption([]const u8, "version", version);
    cli_mod.addOptions("build_options", cli_options);
    const cli = b.addExecutable(.{ .name = "evmz", .root_module = cli_mod });
    cli.use_llvm = true;
    const check_cli_version = b.addRunArtifact(cli);
    check_cli_version.addArg("--version");
    check_cli_version.expectStdOutEqual(b.fmt("evmz {s} (zig {s})\n", .{
        version,
        @import("builtin").zig_version_string,
    }));
    b.step("version-check", "Check that evmz --version reports the package version")
        .dependOn(&check_cli_version.step);
    const install_cli = b.addInstallArtifact(cli, .{});
    b.getInstallStep().dependOn(&install_cli.step);
    b.step("cli-build", "Build the evmz command-line tool").dependOn(&install_cli.step);
    const run_cli = b.addRunArtifact(cli);
    run_cli.stdio = .inherit;
    run_cli.addPassthruArgs();
    b.step("run", "Run evmz with subcommands").dependOn(&run_cli.step);
    for ([_][]const u8{ "t8n", "statetest", "blocktest", "debug" }) |command| {
        const run = b.addRunArtifact(cli);
        run.addArg(command);
        if (std.mem.eql(u8, command, "debug")) run.stdio = .inherit;
        run.addPassthruArgs();
        b.step(command, b.fmt("Run evmz {s}", .{command})).dependOn(&run.step);
    }
    const t8n_tests = b.addTest(.{ .root_module = t8n_mod });
    t8n_tests.use_llvm = true;
    const run_t8n_tests = b.addRunArtifact(t8n_tests);
    b.step("t8n-test", "Test transition tooling").dependOn(&run_t8n_tests.step);
    addT8nSteps(
        b,
        install_cli,
        b.option([]const u8, "eest-source", "Path to an execution-specs source checkout"),
        b.option([]const u8, "t8n-reference-bin", "Reference t8n binary; defaults to EELS"),
        b.option([]const u8, "t8n-diff-output", "Directory for t8n mismatch artifacts"),
    );

    const tests = addTests(b, .{
        .target = target,
        .optimize = optimize,
        .packages = packages,
        .stateless_profile = stateless_profile_none_mod,
        .native_build_options = native_build_options,
        .native_test_options = native_test_options,
        .native_test_options_all = native_test_options_all,
        .zkvm_test_options = zkvm_test_options,
        .zkvm_test_options_all = zkvm_test_options_all,
        .native_precompiles = native_precompile_deps,
        .xkcp = xkcp_object,
        .libsecp256k1 = libsecp256k1_dep,
        .selected_profile = profile,
    });
    const c_api_test_step = addCApi(b, .{
        .target = target,
        .optimize = optimize,
        .evmz = native_evmz_mod,
        .statetest = statetest_mod,
        .revisions = c_api_revisions,
        .omit_frame_pointer = omit_frame_pointer,
        .pic = if (pic) true else null,
        .blst_lib = native_precompile_deps.blst_lib,
        .precompiles = native_precompile_deps.object,
    });
    const ci_step = b.step("ci", "Run deterministic pull-request verification");
    ci_step.dependOn(&core_check.step);
    ci_step.dependOn(&run_statetest_tests.step);
    ci_step.dependOn(&run_fixtures_tests.step);
    ci_step.dependOn(&run_t8n_tests.step);
    ci_step.dependOn(&check_cli_version.step);
    ci_step.dependOn(blocktest_test_step);
    // ci always verifies the full fork matrix; -Dtest-forks cannot weaken it.
    ci_step.dependOn(tests.native_all);
    ci_step.dependOn(tests.zkvm_all);
    ci_step.dependOn(tests.packages);
    ci_step.dependOn(c_api_test_step);
    ci_step.dependOn(check_guest_elf_tests);
    ci_step.dependOn(check_wasm_bswap_tests);
    ci_step.dependOn(check_zisk_failure_status_tests);
    ci_step.dependOn(tidy_step);
    ci_step.dependOn(fmt_step);

    {
        // Keep builtin-fuzzer targets pure Zig: Zig 0.16's fuzzer currently trips
        // on native precompile coverage, and default-runner fuzz needs no traces.
        const uint256_fuzz_mod = b.createModule(.{
            .root_source_file = b.path("src/uint256.zig"),
            .target = target,
            .optimize = optimize,
            .error_tracing = false,
        });
        const uint256_fuzz_tests = b.addTest(.{
            .name = "uint256-fuzz",
            .root_module = uint256_fuzz_mod,
        });
        uint256_fuzz_tests.use_llvm = true;
        const run_uint256_fuzz_tests = b.addRunArtifact(uint256_fuzz_tests);

        const modexp_fuzz_mod = b.createModule(.{
            .root_source_file = b.path("src/precompile/modexp.zig"),
            .target = target,
            .optimize = optimize,
            .error_tracing = false,
        });
        const modexp_fuzz_tests = b.addTest(.{
            .name = "modexp-fuzz",
            .root_module = modexp_fuzz_mod,
        });
        modexp_fuzz_tests.use_llvm = true;
        const run_modexp_fuzz_tests = b.addRunArtifact(modexp_fuzz_tests);

        const rlp_fuzz_mod = b.createModule(.{
            .root_source_file = b.path("pkg/rlp/src/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .error_tracing = false,
        });
        const rlp_fuzz_tests = b.addTest(.{
            .name = "rlp-fuzz",
            .root_module = rlp_fuzz_mod,
        });
        rlp_fuzz_tests.use_llvm = true;
        const run_rlp_fuzz_tests = b.addRunArtifact(rlp_fuzz_tests);

        const mpt_fuzz_mod = b.createModule(.{
            .root_source_file = b.path("pkg/mpt/src/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .error_tracing = false,
        });
        mpt_fuzz_mod.addImport("mpt", mpt_mod);
        const mpt_fuzz_tests = b.addTest(.{
            .name = "mpt-fuzz",
            .root_module = mpt_fuzz_mod,
        });
        mpt_fuzz_tests.use_llvm = true;
        const run_mpt_fuzz_tests = b.addRunArtifact(mpt_fuzz_tests);

        const fuzz_step = b.step("fuzz", "Run fuzzable pure-Zig unit tests");
        fuzz_step.dependOn(&run_uint256_fuzz_tests.step);
        fuzz_step.dependOn(&run_modexp_fuzz_tests.step);
        fuzz_step.dependOn(&run_rlp_fuzz_tests.step);
        fuzz_step.dependOn(&run_mpt_fuzz_tests.step);

        const uint256_fuzz_step = b.step("fuzz-uint256", "Run uint256 fuzz tests");
        uint256_fuzz_step.dependOn(&run_uint256_fuzz_tests.step);

        const modexp_fuzz_step = b.step("fuzz-modexp", "Run modexp fuzz tests");
        modexp_fuzz_step.dependOn(&run_modexp_fuzz_tests.step);

        const rlp_fuzz_step = b.step("fuzz-rlp", "Run RLP fuzz tests");
        rlp_fuzz_step.dependOn(&run_rlp_fuzz_tests.step);

        const mpt_fuzz_step = b.step("fuzz-mpt", "Run MPT fuzz tests");
        mpt_fuzz_step.dependOn(&run_mpt_fuzz_tests.step);
    }

    const optimize_name = @tagName(optimize);
    const bench_optimize_name = @tagName(bench_optimize);
    if (pathExists(b, "eest/build.zig")) {
        addEestDelegate(b, "eest-test", "Run sidecar EEST runner tests", "test", optimize_name, null, evmz_build, ci_step);
        addEestDelegate(b, "zkevm", "Run EEST zkEVM stateless SSZ fixtures", "zkevm", optimize_name, null, evmz_build, null);
        addEestDelegate(b, "zkevm-mutations", "Run typed stateless mutation rejection fixtures", "zkevm-mutations", optimize_name, null, evmz_build, null);
        addEestDelegate(b, "zkevm-input", "Extract one EEST zkEVM stateless input for a zkVM guest", "zkevm-input", optimize_name, null, evmz_build, null);
        addEestDelegate(b, "zkevm-ere", "Run raw ERE stateless input through native adapter", "zkevm-ere", optimize_name, null, evmz_build, null);
        addEestDelegate(b, "eest-consume", "Run execution-spec fixtures through consume direct", "consume", optimize_name, null, evmz_build, null);
        addEestDelegate(b, "zkevm-consume", "Run tests-zkevm fixtures through consume direct", "consume-zkevm", optimize_name, null, evmz_build, null);
        addEestDelegate(b, "zkevm-resolve", "Resolve tests-zkevm through execution-specs", "resolve-zkevm", optimize_name, null, evmz_build, null);
        addChildBuild(b, .{
            .directory = "eest",
            .step_name = "ssz-conformance",
            .description = "Run consensus-spec generic SSZ fixtures",
            .child_step = "ssz-conformance",
            .build_args = &.{"-Dpinned-consensus-fixtures=true"},
            .optimize = optimize_name,
            .evmz = evmz_build,
        });
    }
    if (pathExists(b, "bench/build.zig")) {
        addBenchDelegate(b, "bench-test", "Run benchmark sidecar tests", "test", null, evmz_build, null);
        addBenchRevisionDelegate(b, "bench-vm-loop", "Run evmz VM-loop fixture runner", "vm-loop", bench_optimize_name, bench_support_min, bench_support_max, evmz_build);
        addBenchDelegate(b, "bench-evmone-vm-loop", "Run standalone evmone VM-loop fixture runner", "evmone-vm-loop", bench_optimize_name, evmz_build, null);
        addBenchDelegate(b, "bench-evm2-vm-loop", "Run EVM2 VM-loop fixture runner", "evm2-vm-loop", null, evmz_build, null);
        addBenchRevisionDelegate(b, "bench-compare", "Run VM-core comparison", "compare", bench_optimize_name, bench_support_min, bench_support_max, evmz_build);
        addBenchDelegate(b, "bench-block-lifecycle", "Run VM block lifecycle benchmark", "block-lifecycle", bench_optimize_name, evmz_build, null);
        addBenchDelegate(b, "bench-tx-loop", "Run evmz transaction-level benchmark", "tx-loop", bench_optimize_name, evmz_build, null);
        addBenchDelegate(b, "bench-evm2-tx-loop", "Run EVM2 transaction-level benchmark", "evm2-tx-loop", null, evmz_build, null);
        addBenchDelegate(b, "bench-evmone-tx-loop", "Run evmone transaction-level benchmark", "evmone-tx-loop", bench_optimize_name, evmz_build, null);
        addBenchDelegate(b, "bench-tx-loop-compare", "Run transaction-level comparison", "tx-loop-compare", bench_optimize_name, evmz_build, null);
        addBenchDelegate(b, "bench-kernel", "Run pure opcode kernel benchmark", "kernel", bench_optimize_name, evmz_build, null);
        addBenchDelegate(b, "bench-code-analysis", "Run code-analysis morphology and timing report", "code-analysis", bench_optimize_name, evmz_build, null);
        addBenchDelegate(b, "bench-evm2-kernel", "Run EVM2 opcode kernel benchmark", "evm2-kernel", null, evmz_build, null);
        addBenchDelegate(b, "bench-report", "Run all benchmark layers and write a comparison report", "report", bench_optimize_name, evmz_build, null);
        addBenchMicroDelegate(b, bench_optimize_name, bench_micro_filter, evmz_build);
    }
    if (pathExists(b, "pkg/ssz/bench/build.zig")) {
        addSszBenchDelegate(b, bench_optimize_name);
    }
    // ZisK reserves a fixed payload heap after `_bss_end`. SP1 and OpenVM use
    // their platform allocator for both Zig and Rust, matching ERE guests and
    // leaving one contiguous heap for accelerators and post-run measurement.
    const guest_heap_bytes = b.option(
        u64,
        "guest-heap-bytes",
        "Fixed ZisK guest payload heap capacity in bytes",
    ) orelse 480 * 1024 * 1024;
    // 0xA0430000 + 532217856 = 0xBFFC0000, ZisK's heap top: the 256 KiB above it
    // is the ZisK library and float library scratch RAM.
    const guest_zisk_ram_bytes = b.option(
        u64,
        "guest-zisk-ram-bytes",
        "ZisK guest RAM envelope in bytes",
    ) orelse 532217856;

    const guest_payload_steps = addGuestPayloadTests(b, target, optimize, evmz_mod, guest_heap_bytes);
    ci_step.dependOn(guest_payload_steps.tests);
    ci_step.dependOn(guest_payload_steps.abi);
    const ziskos_staticlib_path = b.option(
        []const u8,
        "ziskos-staticlib",
        "Path to a ZisK libziskos_staticlib.a provider for guest-zisk",
    );
    const sp1_staticlib_path = b.option(
        []const u8,
        "sp1-staticlib",
        "Override the repo-owned SP1 provider archive",
    );
    const guest_input_path = b.option([]const u8, "guest-input", "Path to zkVM guest input");
    const guest_output_path = b.option([]const u8, "guest-output", "Path to write zkVM public output");
    const guest_payload = b.option(GuestPayload, "guest-payload", "Guest payload") orelse .@"stateless-ere";
    const guest_zisk_strip = b.option(bool, "guest-zisk-strip", "Strip symbols from the ZisK guest ELF") orelse false;
    const guest_sp1_strip = b.option(bool, "guest-sp1-strip", "Strip symbols from the SP1 guest ELF") orelse false;
    const guest_openvm_strip = b.option(bool, "guest-openvm-strip", "Strip symbols from the OpenVM guest ELF") orelse false;
    const guest_zisk_profile_tags = b.option(bool, "guest-zisk-profile-tags", "Instrument ZisK stateless validation phases") orelse false;
    addGuest(
        b,
        .zisk,
        optimize,
        ziskos_staticlib_path,
        guest_payload,
        guest_input_path,
        guest_output_path,
        guest_zisk_strip,
        omit_guest_frame_pointer,
        guest_zisk_profile_tags,
        guest_heap_bytes,
        guest_zisk_ram_bytes,
        stateless_schemas,
    );
    addGuest(
        b,
        .sp1,
        optimize,
        sp1_staticlib_path,
        guest_payload,
        guest_input_path,
        guest_output_path,
        guest_sp1_strip,
        omit_guest_frame_pointer,
        false,
        guest_heap_bytes,
        null,
        stateless_schemas,
    );
    addGuest(
        b,
        .openvm,
        optimize,
        null,
        guest_payload,
        guest_input_path,
        guest_output_path,
        guest_openvm_strip,
        omit_guest_frame_pointer,
        false,
        guest_heap_bytes,
        null,
        stateless_schemas,
    );

    // examples
    if (pathExists(b, "examples/build.zig")) {
        const example_name = b.option(
            []const u8,
            "example-name",
            "Name of the example",
        ) orelse "basic.zig";

        if (!std.mem.endsWith(u8, example_name, ".zig"))
            std.debug.panic("examples must be Zig source files: '{s}'", .{example_name});
        addExamplesDelegate(b, "example", "Run the selected Zig example", "example", example_name, target, optimize_name, evmz_build, null);
        addExamplesDelegate(b, "example-test", "Run tests in the selected Zig example", "example-test", example_name, target, optimize_name, evmz_build, null);
        addExamplesDelegate(b, "examples-test-all", "Run tests in all Zig examples", "test", example_name, target, optimize_name, evmz_build, null);
    }
}

fn addT8nSteps(
    b: *std.Build,
    install_t8n: *std.Build.Step.InstallArtifact,
    execution_specs_source: ?[]const u8,
    reference_binary: ?[]const u8,
    mismatch_output: ?[]const u8,
) void {
    const fill_step = b.step("t8n-fill", "Fill execution-specs source tests with evmz t8n");
    const diff_step = b.step("t8n-diff", "Diff EEST-generated transitions against another t8n");
    const source = execution_specs_source orelse {
        const fail = &b.addFail(
            "t8n-fill and t8n-diff require -Deest-source=/path/to/execution-specs",
        ).step;
        fill_step.dependOn(fail);
        diff_step.dependOn(fail);
        return;
    };

    const fill = addEestFill(b, install_t8n, source, "eest-fill");
    fill.addArg("--");
    fill.addPassthruArgs();
    fill_step.dependOn(&fill.step);

    const diff = addEestFill(b, install_t8n, source, "eest-diff");
    diff.addArgs(&.{
        "-p",
        "evmz_differential",
        "--evmz-diff-output",
        mismatch_output orelse (b.root.joinString(b.allocator, ".zig-cache/eest-diff/mismatches") catch @panic("OOM")),
        "-x",
    });
    if (reference_binary) |reference| diff.addArgs(&.{ "--evmz-diff-reference", reference });
    diff.addArg("--");
    diff.addPassthruArgs();
    diff_step.dependOn(&diff.step);
}

/// `uv run fill` inside the execution-specs checkout with the installed
/// evmz t8n; every output lives under `.zig-cache/<cache_name>/`.
fn addEestFill(
    b: *std.Build,
    install_t8n: *std.Build.Step.InstallArtifact,
    source: []const u8,
    cache_name: []const u8,
) *std.Build.Step.Run {
    const cache = b.root.joinString(b.allocator, b.fmt(".zig-cache/{s}", .{cache_name})) catch @panic("OOM");
    const fill = b.addSystemCommand(&.{"python3"});
    fill.addFileArg2(b.path("eest/scripts/fill.py"), .{ .make_absolute = true });
    fill.addArgs(&.{ "uv", "run", "--frozen", "--project" });
    fill.addDirectoryArg(b.path("eest/consume"));
    fill.addArgs(&.{ "fill", "--evm-bin" });
    fill.addArtifactArg2(install_t8n.artifact, .{ .make_absolute = true });
    fill.step.dependOn(&install_t8n.step);
    fill.addArgs(&.{
        "-p",
        "evmz_transition_tool",
        "--filler-path",
        "tests",
        "--output",
        b.fmt("{s}/fixtures", .{cache}),
        "--log-to",
        b.fmt("{s}/logs", .{cache}),
        "-o",
        b.fmt("cache_dir={s}/pytest-cache", .{cache}),
        "--clean",
        "--no-html",
        "-q",
    });
    fill.setEnvironmentVariable("GIT_ALLOW_PROTOCOL", "file:https");
    fill.setEnvironmentVariable("PYTHONDONTWRITEBYTECODE", "1");
    fill.setCwd(.{ .cwd_relative = source });
    return fill;
}

fn addZiskConfig(b: *std.Build) void {
    const generated = b.addWriteFiles().add("zisk.env", b.fmt(
        \\ZISK_VERSION={s}
        \\ZISK_COMMIT={s}
        \\ZISK_RUST_TOOLCHAIN={s}
        \\
    , .{ zisk.version, zisk.commit, zisk.rust_toolchain }));
    const install = b.addInstallFile(generated, "share/evmz/zisk.env");
    b.step("zisk-config", "Write the pinned ZisK build configuration").dependOn(&install.step);
}

// `b.option` validates and lists these in `zig build --help`
const Profile = enum { native, zkvm };
const KeccakOption = enum { auto, std, xkcp };
const KeccakBackend = enum { std, xkcp };
// Membership is resolved in `src/t.zig`.
const TestForks = enum { head, dev, all };

/// Revisions compiled into `libevmz`; `src/c_api.zig` resolves the preset.
/// Each revision is one exact engine, so the default keeps the archive small.
const CApiRevisions = enum { recent, all };

/// The interpreter dispatches through guaranteed tail calls, and the native
/// providers are C that needs libc, so the one wasm target evmz supports is
/// wasm32-wasi with the `tail_call` feature. `core = false` builds anywhere.
fn checkWasmTarget(target: std.Build.ResolvedTarget) void {
    const info = target.result;
    if (!info.cpu.arch.isWasm()) return;
    if (info.cpu.arch != .wasm32 or info.os.tag != .wasi) std.process.fatal(
        "evmz supports wasm only as wasm32-wasi, not {t}-{t}; use -Dcore=false for the RLP, MPT, and SSZ modules",
        .{ info.cpu.arch, info.os.tag },
    );
    if (!info.cpu.has(.wasm, .tail_call)) std.process.fatal(
        "evmz on wasm32 needs the tail_call feature, such as -Dcpu=generic+tail_call",
        .{},
    );
}

/// `auto` picks the measured-faster backend for the target; an explicit choice
/// is honored, or the build fails where it cannot be. The zkVM profile routes
/// Keccak through its accelerators, so it ignores the option.
fn resolveNativeKeccak(
    profile: Profile,
    target: std.Build.ResolvedTarget,
    requested: KeccakOption,
) KeccakBackend {
    if (profile != .native) return .std;
    const arch = target.result.cpu.arch;
    const xkcp_builds = switch (arch) {
        .x86_64, .aarch64, .riscv64 => true,
        else => false,
    };
    switch (requested) {
        .std => return .std,
        .xkcp => {
            if (!xkcp_builds) std.process.fatal(
                "-Dnative-keccak=xkcp is not available for {t}; use auto or std",
                .{arch},
            );
            return .xkcp;
        },
        // Neoverse-V2 issues the SHA3 instructions XKCP's aarch64 lane uses on
        // one pipe, so std is 2x faster there and XKCP's plain C only matches
        // it. Apple cores issue them on every SIMD pipe. riscv64 has only the
        // plain C lane.
        .auto => return if (arch == .x86_64 or
            (arch == .aarch64 and target.result.os.tag == .macos))
            .xkcp
        else
            .std,
    }
}

fn buildOptions(
    b: *std.Build,
    profile: Profile,
    native_keccak: KeccakBackend,
    stateless_schemas: []const []const u8,
    test_forks: ?TestForks,
    guest_backend: GuestBackend,
) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(Profile, "profile", profile);
    options.addOption(GuestBackend, "guest_backend", guest_backend);
    options.addOption(KeccakBackend, "native_keccak", native_keccak);
    options.addOption([]const []const u8, "stateless_schemas", stateless_schemas);
    // Test-only: absent from production and guest options so the knob can
    // never dirty shipped artifacts. `t.zig` treats a missing field as `all`.
    if (test_forks) |preset| options.addOption([]const u8, "test_forks", @tagName(preset));
    return options;
}

fn createPackageModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    omit_frame_pointer: ?bool,
    exported: bool,
) PackageModules {
    const ssz_options = std.Build.Module.CreateOptions{
        .root_source_file = b.path("pkg/ssz/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
    };
    const rlp_options = std.Build.Module.CreateOptions{
        .root_source_file = b.path("pkg/rlp/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
    };
    const mpt_options = std.Build.Module.CreateOptions{
        .root_source_file = b.path("pkg/mpt/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
    };
    const stdx_options = std.Build.Module.CreateOptions{
        .root_source_file = b.path("pkg/stdx/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
    };
    const ssz = if (exported) b.addModule("ssz", ssz_options) else b.createModule(ssz_options);
    const rlp = if (exported) b.addModule("rlp", rlp_options) else b.createModule(rlp_options);
    const mpt = if (exported) b.addModule("mpt", mpt_options) else b.createModule(mpt_options);
    const stdx = b.createModule(stdx_options);
    mpt.addImport("rlp", rlp);
    mpt.addImport("stdx", stdx);
    return .{
        .ssz = ssz,
        .rlp = rlp,
        .mpt = mpt,
        .stdx = stdx,
    };
}

fn createEvmzModule(b: *std.Build, config: EvmzModuleConfig) *std.Build.Module {
    const options = std.Build.Module.CreateOptions{
        .root_source_file = b.path("src/evm.zig"),
        .target = config.target,
        .optimize = config.optimize,
        .single_threaded = if (config.guest) true else null,
        .strip = config.strip,
        .unwind_tables = if (config.guest) .none else null,
        .code_model = if (config.guest) .medium else .default,
        .pic = if (config.guest) false else config.pic,
        .omit_frame_pointer = config.omit_frame_pointer,
        .error_tracing = if (config.guest) false else null,
        // LLVM emits an invalid `return_call` when a stack-protector check
        // meets a wasm tail call. Wasm keeps return addresses off linear
        // memory, so the protector guards little there.
        .stack_protector = if (config.target.result.cpu.arch.isWasm()) false else null,
    };
    const module = if (config.exported)
        b.addModule("evmz", options)
    else
        b.createModule(options);
    module.addOptions("build_options", config.build_options);
    module.addImport("stateless_profile", config.stateless_profile);
    module.addImport("ssz", config.packages.ssz);
    module.addImport("rlp", config.packages.rlp);
    module.addImport("mpt", config.packages.mpt);
    module.addImport("stdx", config.packages.stdx);
    module.addIncludePath(b.path("include"));
    if (config.native_precompiles) |deps| addPrecompileNative(b, module, deps);
    addNativeKeccak(module, config.xkcp);
    addNativeSecp256k1(module, config.libsecp256k1);
    return module;
}

const CApiConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    evmz: *std.Build.Module,
    /// The state-fixture parser, for the ABI's fixture-driven test.
    statetest: *std.Build.Module,
    revisions: CApiRevisions,
    omit_frame_pointer: bool,
    pic: ?bool,
    blst_lib: *std.Build.Step.Compile,
    /// An archive of its own only on wasm; elsewhere it is inside `libevmz`.
    precompiles: *std.Build.Step.Compile,
};

/// `libevmz`, the C session ABI declared in `include/evmz/evmz.h`.
///
/// `zig build c-api` installs the static archive, `libblst`, and the header.
/// The archive holds evmz, compiler-rt, and every native provider except blst,
/// which is its own archive: a host links `-levmz -lblst`, plus libc++ when
/// built with `-Dmcl-jit`. On wasm the precompile providers are a third
/// archive, `-lnative-precompiles`. Returns the step that tests the ABI.
fn addCApi(b: *std.Build, config: CApiConfig) *std.Build.Step {
    const header_path = b.path("include/evmz/evmz.h");
    const options = b.addOptions();
    options.addOption([]const u8, "revisions", @tagName(config.revisions));

    // The implementation takes its types from the translated header, so the
    // header stays the one definition of the ABI's layout.
    const header: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "evmz_h",
        .c_source_file = header_path,
        .target = config.target,
        .optimize = config.optimize,
    });
    const module = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = config.target,
        .optimize = config.optimize,
        .omit_frame_pointer = config.omit_frame_pointer,
        .pic = config.pic,
        .link_libc = true,
        .imports = &.{
            .{ .name = "evmz", .module = config.evmz },
            .{ .name = "evmz_h", .module = header.mod },
            .{ .name = "statetest", .module = config.statetest },
        },
    });
    module.addOptions("c_api_options", options);

    const lib = b.addLibrary(.{
        .name = "evmz",
        .linkage = .static,
        .root_module = module,
    });
    lib.use_llvm = true;
    // A host links with its own toolchain, which supplies neither Zig's
    // compiler-rt for the wide-integer arithmetic evmz emits nor the UBSan
    // runtime the C dependencies call in a safe build.
    lib.bundle_compiler_rt = true;
    lib.bundle_ubsan_rt = true;
    lib.installHeader(header_path, "evmz/evmz.h");

    // A host's linker reads the archives, and Apple's rejects one Zig leaves
    // unpadded, so they are installed through `tools/pad_archive.zig`. The
    // artifact step itself installs only the header.
    // https://codeberg.org/ziglang/zig/issues/30572
    const pad_archive_mod = b.createModule(.{
        .root_source_file = b.path("tools/pad_archive.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const pad_archive = b.addExecutable(.{ .name = "pad-archive", .root_module = pad_archive_mod });
    const pad_archive_tests = b.addTest(.{
        .name = "pad-archive-test",
        .root_module = pad_archive_mod,
    });

    const install_step = b.step("c-api", "Build and install libevmz and its C header");
    install_step.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .disabled }).step);
    for ([_]*std.Build.Step.Compile{ lib, config.blst_lib, config.precompiles }) |archive| {
        // Outside wasm the precompile providers are an object inside `libevmz`.
        if (archive.kind != .lib) continue;
        const pad = b.addRunArtifact(pad_archive);
        pad.addArtifactArg(archive);
        const padded = pad.addOutputFileArg(archive.out_filename);
        install_step.dependOn(&b.addInstallLibFile(padded, archive.out_filename).step);
    }

    const tests = b.addTest(.{
        .name = "c-api-tests",
        .root_module = module,
        .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .simple },
    });
    tests.use_llvm = true;

    // A C program proves the header parses as C and the archive links.
    const smoke_mod = b.createModule(.{
        .target = config.target,
        .optimize = config.optimize,
        .link_libc = true,
    });
    smoke_mod.addCSourceFile(.{
        .file = b.path("tools/c_api_smoke.c"),
        .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Wpedantic", "-Werror" },
    });
    smoke_mod.linkLibrary(lib);
    const smoke = b.addExecutable(.{ .name = "c-api-smoke", .root_module = smoke_mod });

    const test_step = b.step("c-api-test", "Test the C session ABI");
    test_step.dependOn(runTests(b, tests));
    test_step.dependOn(&b.addRunArtifact(smoke).step);
    test_step.dependOn(&b.addRunArtifact(pad_archive_tests).step);
    return test_step;
}

/// Forward `zig build test -- <substring>` to the custom runner as runtime
/// filters; argv changes re-run the cached binary without recompiling.
fn runTests(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(tests);
    run.addPassthruArgs();
    return &run.step;
}

fn addTests(b: *std.Build, config: TestConfig) TestSteps {
    // Compile-time pruning stays a deliberate build option; ad-hoc filtering
    // belongs to the runner's TEST_FILTER env var, which needs no recompile.
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Compile only tests whose names contain this filter (repeatable)",
    ) orelse &.{};
    const test_runner = std.Build.Step.Compile.TestRunner{
        .path = b.path("tools/test_runner.zig"),
        .mode = .simple,
    };
    const native_test_mod = createEvmzModule(b, .{
        .target = config.target,
        .optimize = config.optimize,
        .build_options = config.native_test_options,
        .stateless_profile = config.stateless_profile,
        .packages = config.packages,
        .native_precompiles = config.native_precompiles,
        .xkcp = config.xkcp,
        .libsecp256k1 = config.libsecp256k1,
    });
    const native_tests = b.addTest(.{
        .name = "evmz-native-tests",
        .root_module = native_test_mod,
        .filters = test_filters,
        .test_runner = test_runner,
    });

    // Zig 0.16's self-hosted x86_64 backend cannot lower `.always_tail`.
    native_tests.use_llvm = true;
    const native_step = b.step("test-evmz-native", "Run native-profile evmz tests");
    native_step.dependOn(runTests(b, native_tests));

    const native_all_test_mod = createEvmzModule(b, .{
        .target = config.target,
        .optimize = config.optimize,
        .build_options = config.native_test_options_all,
        .stateless_profile = config.stateless_profile,
        .packages = config.packages,
        .native_precompiles = config.native_precompiles,
        .xkcp = config.xkcp,
        .libsecp256k1 = config.libsecp256k1,
    });
    const native_all_tests = b.addTest(.{
        .name = "evmz-native-all-tests",
        .root_module = native_all_test_mod,
        .filters = test_filters,
        .test_runner = test_runner,
    });
    native_all_tests.use_llvm = true;
    if (config.target.result.cpu.arch.isWasm()) {
        // The same compile also writes its optimized IR; the check reads it.
        const check = addCheckWasmBswap(b);
        check.addFileArg(native_all_tests.getEmittedLlvmIr());
        b.step(
            "wasm-bswap-check",
            "Reject byte swaps LLVM miscompiles on wasm in the all-forks test build",
        ).dependOn(&check.step);
    }
    const native_all_step = b.step(
        "test-evmz-native-all",
        "Run native-profile evmz tests with the full fork matrix",
    );
    native_all_step.dependOn(runTests(b, native_all_tests));

    const zkvm_test_mod = createEvmzModule(b, .{
        .target = config.target,
        .optimize = config.optimize,
        .build_options = config.zkvm_test_options,
        .stateless_profile = config.stateless_profile,
        .packages = config.packages,
    });
    const provider_mod = b.createModule(.{
        .root_source_file = b.path("src/zkvm_accelerators_native_test.zig"),
        .target = config.target,
        .optimize = config.optimize,
    });
    provider_mod.addOptions("build_options", config.native_build_options);
    addPrecompileNative(b, provider_mod, config.native_precompiles);
    const provider = b.addObject(.{
        .name = "zkvm-test-accelerators",
        .root_module = provider_mod,
    });
    provider.use_llvm = true;
    zkvm_test_mod.addObject(provider);
    zkvm_test_mod.link_libcpp = config.native_precompiles.link_libcpp;

    const zkvm_tests = b.addTest(.{
        .name = "evmz-zkvm-tests",
        .root_module = zkvm_test_mod,
        .filters = test_filters,
        .test_runner = test_runner,
    });
    zkvm_tests.use_llvm = true;
    const provider_tests = b.addTest(.{
        .name = "zkvm-test-accelerators",
        .root_module = provider_mod,
    });
    provider_tests.use_llvm = true;
    const zkvm_step = b.step("test-evmz-zkvm", "Run zkVM-profile evmz semantic tests");
    zkvm_step.dependOn(runTests(b, zkvm_tests));
    zkvm_step.dependOn(&b.addRunArtifact(provider_tests).step);

    const zkvm_all_test_mod = createEvmzModule(b, .{
        .target = config.target,
        .optimize = config.optimize,
        .build_options = config.zkvm_test_options_all,
        .stateless_profile = config.stateless_profile,
        .packages = config.packages,
    });
    zkvm_all_test_mod.addObject(provider);
    zkvm_all_test_mod.link_libcpp = config.native_precompiles.link_libcpp;
    const zkvm_all_tests = b.addTest(.{
        .name = "evmz-zkvm-all-tests",
        .root_module = zkvm_all_test_mod,
        .filters = test_filters,
        .test_runner = test_runner,
    });
    zkvm_all_tests.use_llvm = true;
    const zkvm_all_step = b.step(
        "test-evmz-zkvm-all",
        "Run zkVM-profile evmz semantic tests with the full fork matrix",
    );
    zkvm_all_step.dependOn(runTests(b, zkvm_all_tests));
    zkvm_all_step.dependOn(&b.addRunArtifact(provider_tests).step);

    const ssz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/ssz/src/test.zig"),
            .target = config.target,
            .optimize = config.optimize,
        }),
        .filters = test_filters,
        .test_runner = test_runner,
    });
    const rlp_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/rlp/src/test.zig"),
            .target = config.target,
            .optimize = config.optimize,
        }),
        .filters = test_filters,
        .test_runner = test_runner,
    });
    const mpt_tests_mod = b.createModule(.{
        .root_source_file = b.path("pkg/mpt/test.zig"),
        .target = config.target,
        .optimize = config.optimize,
    });
    mpt_tests_mod.addImport("mpt", config.packages.mpt);
    const mpt_tests = b.addTest(.{
        .root_module = mpt_tests_mod,
        .filters = test_filters,
        .test_runner = test_runner,
    });
    const mpt_key_tests = b.addTest(.{
        .name = "mpt-key-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/mpt/src/proof.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .imports = &.{ .{ .name = "rlp", .module = config.packages.rlp }, .{ .name = "stdx", .module = config.packages.stdx } },
        }),
        .filters = test_filters,
        .test_runner = test_runner,
    });
    const stdx_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/stdx/src/test.zig"),
            .target = config.target,
            .optimize = config.optimize,
        }),
        .filters = test_filters,
        .test_runner = test_runner,
    });
    const packages_step = b.step("test-packages", "Run stdx, SSZ, RLP, and MPT tests");
    packages_step.dependOn(runTests(b, stdx_tests));
    packages_step.dependOn(runTests(b, ssz_tests));
    packages_step.dependOn(runTests(b, rlp_tests));
    packages_step.dependOn(runTests(b, mpt_tests));
    packages_step.dependOn(runTests(b, mpt_key_tests));

    const selected_step = b.step("test", "Run unit tests for the selected profile");
    selected_step.dependOn(if (config.selected_profile == .native) native_step else zkvm_step);
    selected_step.dependOn(packages_step);

    return .{
        .native = native_step,
        .native_all = native_all_step,
        .zkvm = zkvm_step,
        .zkvm_all = zkvm_all_step,
        .packages = packages_step,
        .selected = selected_step,
    };
}

fn guestOptions(
    b: *std.Build,
    backend: GuestBackend,
    heap_bytes: u64,
) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(GuestBackend, "backend", backend);
    options.addOption(u64, "heap_bytes", heap_bytes);
    return options;
}

const GuestBackend = enum {
    native,
    zisk,
    sp1,
    openvm,

    fn config(self: GuestBackend) GuestBackendConfig {
        return switch (self) {
            .native => unreachable,
            .zisk => .{
                .target = "riscv64-freestanding",
                .target_features = "generic_rv64+m+zbb+zbs+zbkb+zicclsm+unaligned_scalar_mem+relax",
                .runtime_root = "guest/runtime/zisk/root.zig",
                .linker_script = "guest/runtime/zisk/zisk-rv64.ld",
                .artifact_name = "evmz-guest-zisk",
                .install_dir = "guest/zisk",
                .build_step = "guest-zisk",
                .build_description = "Build the ZisK rv64 guest ELF",
                .runner = .{
                    .step = "guest-zisk-run",
                    .description = "Run the ZisK guest ELF with ziskemu",
                },
                .missing_provider = "guest-zisk requires -Dziskos-staticlib=<path>/libziskos_staticlib.a",
                .heap = .fixed,
            },
            .sp1 => .{
                .target = "riscv64-freestanding",
                .target_features = "generic_rv64+m+relax",
                .runtime_root = "guest/runtime/sp1/root.zig",
                .linker_script = "guest/runtime/sp1/sp1-rv64.ld",
                .artifact_name = "evmz-guest-sp1",
                .install_dir = "guest/sp1",
                .build_step = "guest-sp1",
                .build_description = "Build the SP1 rv64 guest ELF",
                .runner = .{
                    .step = "guest-sp1-run",
                    .description = "Run the SP1 guest ELF",
                },
                .missing_provider = null,
                .heap = .platform,
            },
            .openvm => .{
                .target = "riscv64-freestanding",
                .target_features = "generic_rv64+m+zicclsm+unaligned_scalar_mem+relax",
                .runtime_root = "guest/runtime/openvm/root.zig",
                .linker_script = "guest/runtime/openvm/openvm-rv64.ld",
                .artifact_name = "evmz-guest-openvm",
                .install_dir = "guest/openvm",
                .build_step = "guest-openvm",
                .build_description = "Build the OpenVM rv64 guest ELF",
                .missing_provider = null,
                .heap = .platform,
            },
        };
    }
};

const GuestRunnerConfig = struct {
    step: []const u8,
    description: []const u8,
};

const GuestBackendConfig = struct {
    target: []const u8,
    target_features: []const u8,
    runtime_root: []const u8,
    linker_script: []const u8,
    artifact_name: []const u8,
    install_dir: []const u8,
    build_step: []const u8,
    build_description: []const u8,
    runner: ?GuestRunnerConfig = null,
    missing_provider: ?[]const u8,
    heap: GuestHeap,
};

const GuestHeap = enum { fixed, platform };

const GuestCompilePolicy = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    omit_frame_pointer: bool,
    strip: bool,

    fn module(
        self: GuestCompilePolicy,
        b: *std.Build,
        source: []const u8,
        imports: []const std.Build.Module.Import,
    ) *std.Build.Module {
        return b.createModule(.{
            .root_source_file = b.path(source),
            .target = self.target,
            .optimize = self.optimize,
            .code_model = .medium,
            .error_tracing = false,
            .omit_frame_pointer = self.omit_frame_pointer,
            .imports = imports,
            .pic = false,
            .single_threaded = true,
            .strip = self.strip,
            .unwind_tables = .none,
        });
    }
};

const GuestPayload = enum {
    basic,
    @"exit-failure-probe",
    @"jumpdest-test",
    @"stateless-ere",

    fn source(self: GuestPayload) []const u8 {
        return switch (self) {
            .basic => "guest/payload/basic.zig",
            .@"exit-failure-probe" => "guest/payload/exit_failure_probe.zig",
            .@"jumpdest-test" => "guest/payload/jumpdest_test.zig",
            .@"stateless-ere" => "guest/payload/stateless_ere.zig",
        };
    }
};

fn addGuestPayloadTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    evmz_mod: *std.Build.Module,
    heap_bytes: u64,
) GuestPayloadSteps {
    const abi_backend: GuestBackend = if (target.result.os.tag == .freestanding) .zisk else .native;
    const guest_options = guestOptions(b, abi_backend, heap_bytes);
    const guest_options_mod = guest_options.createModule();
    const guest_allocator_mod = b.createModule(.{
        .root_source_file = b.path("guest/allocator.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
        },
    });
    const basic_payload_mod = b.createModule(.{
        .root_source_file = b.path("guest/payload/basic.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
            .{ .name = "guest_allocator", .module = guest_allocator_mod },
        },
    });
    const guest_io_mod = b.createModule(.{
        .root_source_file = b.path("guest/io.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
        },
    });
    const stateless_ere_payload_mod = b.createModule(.{
        .root_source_file = b.path("guest/payload/stateless_ere.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
            .{ .name = "guest_io", .module = guest_io_mod },
            .{ .name = "guest_allocator", .module = guest_allocator_mod },
        },
    });
    const payload_tests_mod = b.createModule(.{
        .root_source_file = b.path("guest/payload/test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_allocator", .module = guest_allocator_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
            .{ .name = "guest_payload_basic", .module = basic_payload_mod },
            .{ .name = "guest_payload_stateless_ere", .module = stateless_ere_payload_mod },
        },
    });
    const payload_tests = b.addTest(.{
        .name = "guest-payload-tests",
        .root_module = payload_tests_mod,
    });
    payload_tests.use_llvm = true;

    const test_step = b.step("guest-payload-test", "Run native tests for guest payload fixtures");
    test_step.dependOn(&b.addRunArtifact(payload_tests).step);

    const basic_abi = b.addObject(.{
        .name = "guest-payload-basic-abi",
        .root_module = basic_payload_mod,
    });
    basic_abi.use_llvm = true;
    const stateless_ere_abi = b.addObject(.{
        .name = "guest-payload-stateless-ere-abi",
        .root_module = stateless_ere_payload_mod,
    });
    stateless_ere_abi.use_llvm = true;
    const abi_step = b.step(
        "guest-payload-abi-check",
        "Compile guest payloads with production C exports enabled",
    );
    abi_step.dependOn(&basic_abi.step);
    abi_step.dependOn(&stateless_ere_abi.step);

    return .{ .tests = test_step, .abi = abi_step };
}

fn addGuest(
    b: *std.Build,
    backend: GuestBackend,
    optimize: std.lang.Optimize,
    provider_path_option: ?[]const u8,
    guest_payload: GuestPayload,
    guest_input_path: ?[]const u8,
    guest_output_path: ?[]const u8,
    strip: bool,
    omit_frame_pointer: bool,
    profile_tags: bool,
    heap_bytes: u64,
    ram_bytes: ?u64,
    stateless_schemas: []const []const u8,
) void {
    const config = backend.config();
    const payload_heap_bytes: ?u64 = switch (config.heap) {
        .fixed => heap_bytes,
        .platform => null,
    };
    // A zero heap_bytes collapses _heap_start onto _heap_end, which the guest
    // allocator reads as unreachable. Every other memory bound is left to the linker
    // script, which unlike this function knows the guest's own data and bss sizes.
    const unbuildable: ?[]const u8 = if (provider_path_option == null and config.missing_provider != null)
        config.missing_provider.?
    else if (payload_heap_bytes == 0)
        "guest-heap-bytes must be greater than zero"
    else
        null;
    if (unbuildable) |message| {
        const fail = b.addFail(message);
        const guest_step = b.step(config.build_step, config.build_description);
        guest_step.dependOn(&fail.step);
        if (config.runner) |runner| {
            const run_step = b.step(runner.step, runner.description);
            run_step.dependOn(&fail.step);
        }
        return;
    }
    const target = b.resolveTargetQuery(std.Target.Query.parse(.{
        .arch_os_abi = config.target,
        .cpu_features = config.target_features,
    }) catch @panic("invalid guest target"));
    const policy = GuestCompilePolicy{
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
        .strip = strip,
    };
    const guest_options = guestOptions(b, backend, payload_heap_bytes orelse 0);
    const guest_options_mod = guest_options.createModule();
    const guest_payload_source = guest_payload.source();
    const stateless_profile_mod = policy.module(
        b,
        if (profile_tags) "guest/profile_zisk.zig" else "guest/profile_none.zig",
        &.{},
    );

    const packages = createPackageModules(b, target, optimize, omit_frame_pointer, false);
    const evmz_mod = createEvmzModule(b, .{
        .target = target,
        .optimize = optimize,
        .build_options = buildOptions(b, .zkvm, .std, stateless_schemas, null, backend),
        .stateless_profile = stateless_profile_mod,
        .packages = packages,
        .omit_frame_pointer = omit_frame_pointer,
        .guest = true,
        .strip = strip,
    });

    const guest_allocator_mod = policy.module(
        b,
        "guest/allocator.zig",
        &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
        },
    );
    const payload_mod = policy.module(
        b,
        guest_payload_source,
        &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
            .{ .name = "guest_allocator", .module = guest_allocator_mod },
        },
    );
    const guest_io_mod = policy.module(
        b,
        "guest/io.zig",
        &.{
            .{ .name = "evmz", .module = evmz_mod },
            .{ .name = "guest_options", .module = guest_options_mod },
        },
    );
    payload_mod.addImport("guest_io", guest_io_mod);
    const root_mod = policy.module(
        b,
        config.runtime_root,
        &.{.{ .name = "guest_payload", .module = payload_mod }},
    );
    if (backend == .zisk) {
        const zisk_dep = b.lazyDependency("zisk", .{}) orelse return;
        root_mod.addIncludePath(zisk_dep.path("ziskasm/lang/c/include"));
        root_mod.addCSourceFile(.{ .file = b.path("guest/runtime/zisk/evm.c"), .flags = &.{} });
    }
    if (provider_path_option) |path| {
        root_mod.addObjectFile(.{ .cwd_relative = path });
    } else if (backend == .sp1) {
        root_mod.addObjectFile(buildSp1Provider(b));
    } else if (backend == .openvm) {
        root_mod.addObjectFile(buildOpenVmProvider(b));
    } else {
        root_mod.addObjectFile(.{ .cwd_relative = provider_path_option.? });
    }
    if (payload_heap_bytes) |bytes| {
        const memory_symbols_source = if (ram_bytes) |ram|
            b.fmt(
                \\.global _evmz_payload_heap_size
                \\.set _evmz_payload_heap_size, {d}
                \\.global _evmz_ram_size
                \\.set _evmz_ram_size, {d}
                \\
            , .{ bytes, ram })
        else
            b.fmt(
                \\.global _evmz_payload_heap_size
                \\.set _evmz_payload_heap_size, {d}
                \\
            , .{bytes});
        const memory_symbols = b.addWriteFiles().add(
            b.fmt("evmz-guest-memory-{s}.S", .{@tagName(backend)}),
            memory_symbols_source,
        );
        root_mod.addAssemblyFile(memory_symbols);
    }
    const guest = b.addExecutable(.{
        .name = config.artifact_name,
        .root_module = root_mod,
    });
    guest.entry = .{ .symbol_name = "_start" };
    guest.link_gc_sections = true;
    guest.setLinkerScript(b.path(config.linker_script));

    const install_guest = b.addInstallArtifact(guest, .{
        .dest_dir = .{ .override = .{ .custom = config.install_dir } },
        .dest_sub_path = b.fmt("{s}.elf", .{config.artifact_name}),
    });

    const guest_step = b.step(config.build_step, config.build_description);
    guest_step.dependOn(&install_guest.step);

    if (config.runner) |runner| {
        addGuestRunner(b, backend, runner, guest, guest_input_path, guest_output_path);
    }
}

fn buildOpenVmProvider(b: *std.Build) std.Build.LazyPath {
    const manifest = b.path("guest/runtime/openvm/provider/Cargo.toml");
    const target_dir = std.Build.LazyPath.cache_root.path(b, "openvm-provider");
    const build_provider = b.addSystemCommand(&.{"sh"});
    build_provider.addFileArg(b.path("guest/runtime/openvm/provider/build.sh"));
    // The provider script changes directory before writing the archive.
    const archive = build_provider.addOutputFileArg2("libevmz_openvm_crypto_provider.a", .{
        .make_absolute = true,
    });
    build_provider.addFileArg(manifest);
    build_provider.addDirectoryArg2(target_dir, .{ .make_absolute = true });
    for ([_][]const u8{
        "guest/runtime/openvm/provider/Cargo.lock",
        "guest/runtime/openvm/provider/.cargo/config.toml",
        "guest/runtime/openvm/provider/src/lib.rs",
    }) |path| build_provider.addFileInput(b.path(path));
    return archive;
}

fn buildSp1Provider(b: *std.Build) std.Build.LazyPath {
    const builder_manifest = b.path("guest/runtime/sp1/provider-builder/Cargo.toml");
    const provider_dir = b.root.joinString(b.allocator, "guest/runtime/sp1/provider") catch @panic("OOM");
    const builder_target_dir = std.Build.LazyPath.cache_root.path(b, "sp1-provider-builder");
    const provider_target_dir = std.Build.LazyPath.cache_root.path(b, "sp1-provider");
    const build_provider = b.addSystemCommand(&.{
        "cargo",
        "run",
        "--quiet",
        "--release",
        "--locked",
        "--manifest-path",
    });
    build_provider.addFileArg(builder_manifest);
    build_provider.addArg("--target-dir");
    build_provider.addDirectoryArg2(builder_target_dir, .{ .make_absolute = true });
    build_provider.addArgs(&.{ "--", provider_dir });
    const archive = build_provider.addOutputFileArg("libevmz_sp1_provider.a");
    build_provider.addDirectoryArg2(provider_target_dir, .{ .make_absolute = true });
    for ([_][]const u8{
        "guest/runtime/sp1/provider-builder/Cargo.lock",
        "guest/runtime/sp1/provider-builder/src/main.rs",
        "guest/runtime/sp1/provider/Cargo.lock",
        "guest/runtime/sp1/provider/Cargo.toml",
        "guest/runtime/sp1/provider/src/lib.rs",
    }) |path| build_provider.addFileInput(b.path(path));
    return archive;
}

fn addGuestRunner(
    b: *std.Build,
    backend: GuestBackend,
    config: GuestRunnerConfig,
    guest: *std.Build.Step.Compile,
    guest_input_path: ?[]const u8,
    guest_output_path: ?[]const u8,
) void {
    switch (backend) {
        .native, .openvm => unreachable,
        .zisk => {
            const ziskemu = b.option([]const u8, "ziskemu", "Path to ziskemu for guest-zisk-run") orelse "ziskemu";
            const ziskemu_steps = b.option([]const u8, "ziskemu-steps", "Maximum ziskemu steps for guest-zisk-run") orelse "5000000";
            const run = b.addSystemCommand(&.{ ziskemu, "-e" });
            run.addFileArg(guest.getEmittedBin());
            if (guest_input_path) |path| run.addArgs(&.{ "-i", path });
            if (guest_output_path) |path| run.addArgs(&.{ "-o", path });
            run.addArgs(&.{ "-n", ziskemu_steps, "-m", "--steps", "-c" });
            run.has_side_effects = true;

            const run_step = b.step(config.step, config.description);
            run_step.dependOn(&run.step);
        },
        .sp1 => {
            const host_manifest = b.root.joinString(b.allocator, "guest/runtime/Cargo.toml") catch @panic("OOM");
            const host_target = std.Build.LazyPath.cache_root.path(b, "sp1-host");
            const build_host = b.addSystemCommand(&.{
                "cargo",
                "build",
                "--quiet",
                "--release",
                "--locked",
                "--manifest-path",
                host_manifest,
                "--package",
                "evmz-sp1-host",
                "--target-dir",
            });
            build_host.addDirectoryArg2(host_target, .{ .make_absolute = true });
            build_host.has_side_effects = true;

            const run = std.Build.Step.Run.create(b, "run evmz-sp1-host");
            run.addFileArg2(host_target.path(b, "release/evmz-sp1-host"), .{});
            run.addArg("--elf");
            run.step.dependOn(&build_host.step);
            run.addFileArg(guest.getEmittedBin());
            if (guest_input_path) |path| run.addArgs(&.{ "--input", path });
            if (guest_output_path) |path| run.addArgs(&.{ "--output", path });
            run.has_side_effects = true;

            const run_step = b.step(config.step, config.description);
            run_step.dependOn(&run.step);
        },
    }
}

/// Whole-tree hygiene check. It reads the working tree rather than a declared
/// input set, so the run can never be cached.
fn addTidy(b: *std.Build) *std.Build.Step {
    const tidy = b.addExecutable(.{
        .name = "tidy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tidy.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const run = b.addRunArtifact(tidy);
    run.has_side_effects = true;
    run.addDirectoryArg(b.path("."));
    run.addPassthruArgs();

    const step = b.step("tidy", "Report unused private declarations and orphan files");
    step.dependOn(&run.step);
    return step;
}

fn addCheckGuestElf(b: *std.Build) *std.Build.Step {
    const module = b.createModule(.{
        .root_source_file = b.path("tools/check_guest_elf.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const executable = b.addExecutable(.{
        .name = "check-guest-elf",
        .root_module = module,
    });
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step("check-guest-elf", "Validate a zkEVM guest ELF").dependOn(&run.step);

    const tests = b.addTest(.{
        .name = "check-guest-elf-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_guest_elf.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    return &b.addRunArtifact(tests).step;
}

/// LLVM 22 can miscompile a byte swap wider than 64 bits that is not a whole
/// number of 64-bit words on wasm; `tools/check_wasm_bswap.zig` rejects IR
/// that contains one.
fn addCheckWasmBswap(b: *std.Build) *std.Build.Step.Run {
    const module = b.createModule(.{
        .root_source_file = b.path("tools/check_wasm_bswap.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const executable = b.addExecutable(.{
        .name = "check-wasm-bswap",
        .root_module = module,
    });
    return b.addRunArtifact(executable);
}

fn addCheckWasmBswapTests(b: *std.Build) *std.Build.Step {
    const tests = b.addTest(.{
        .name = "check-wasm-bswap-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_wasm_bswap.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    return &b.addRunArtifact(tests).step;
}

fn addCheckZiskFailureStatus(b: *std.Build) *std.Build.Step {
    const module = b.createModule(.{
        .root_source_file = b.path("tools/check_zisk_failure_status.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const executable = b.addExecutable(.{
        .name = "check-zisk-failure-status",
        .root_module = module,
    });
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step(
        "check-zisk-failure-status",
        "Require ZisK to propagate a failure-probe guest return",
    ).dependOn(&run.step);

    const tests = b.addTest(.{
        .name = "check-zisk-failure-status-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_zisk_failure_status.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    return &b.addRunArtifact(tests).step;
}

fn addFmtCheck(b: *std.Build) *std.Build.Step {
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("src"), b.path("pkg"), b.path("guest"), b.path("tools"), b.path("examples"), b.path("eest"), b.path("bench") },
        .exclude_paths = &.{ b.path("pkg/mpt/zig-pkg"), b.path("pkg/rlp/zig-pkg"), b.path("pkg/ssz/zig-pkg"), b.path("pkg/ssz/bench/zig-pkg"), b.path("examples/zig-pkg"), b.path("examples/consumer/zig-pkg"), b.path("eest/zig-pkg"), b.path("bench/zig-pkg") },
        .check = true,
    });
    const step = b.step("fmt-check", "Check Zig source formatting");
    step.dependOn(&fmt.step);
    return step;
}

fn pathExists(b: *std.Build, sub_path: []const u8) bool {
    b.graph.poisonCache();
    b.root.access(b.graph.io, sub_path, .{}) catch return false;
    return true;
}

const NativePrecompileDeps = struct {
    object: *std.Build.Step.Compile,
    /// Only mcl's JIT needs the C++ runtime; the default object references
    /// none of it, so a host links it with a C toolchain alone.
    link_libcpp: bool,
    blst_lib: *std.Build.Step.Compile,
    bindings: *std.Build.Module,
};

fn nativePrecompileDeps(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    pic: ?bool,
    mcl_jit_requested: bool,
) ?NativePrecompileDeps {
    const blst_dep = b.lazyDependency("blst", .{ .target = target, .optimize = optimize }) orelse return null;
    const mcl_dep = b.lazyDependency("mcl", .{}) orelse return null;
    const translate_c = b.lazyDependency("translate_c", .{}) orelse return null;
    const translator: Translator = .init(translate_c, .{
        .name = "precompile",
        .c_source_file = b.addWriteFiles().add(
            "precompile.h",
            "#include <bn254.h>\n#include <bls12.h>\n#include <kzg.h>\n#include <blst.h>\n",
        ),
        .target = target,
        .optimize = optimize,
    });
    translator.addIncludePath(b.path("src/precompile"));
    // `crypto.bls` calls blst directly.
    translator.addIncludePath(blst_dep.path("bindings"));
    // mcl's xbyak JIT generates mulx/adcx/adox field arithmetic at init, about
    // a fifth faster than the LLVM backend. On a CPU without ADX it generates
    // nothing and leaves mcl slower than the LLVM backend, so `-Dmcl-jit` takes
    // effect only when the target guarantees ADX and BMI2. It is off by default
    // because the JIT needs writable-then-executable memory: mcl falls back to
    // the LLVM backend only when mmap or mprotect fails with EPERM. A seccomp
    // policy that kills on mprotect(PROT_EXEC) kills the process, and an
    // ENOMEM from the JIT's mmap or a failing mprotect(READ|EXEC) after its
    // probe crashes it.
    const target_info = target.result;
    const mcl_jit = mcl_jit_requested and target_info.cpu.arch == .x86_64 and
        target_info.os.tag != .windows and
        target_info.cpu.has(.x86, .adx) and target_info.cpu.has(.x86, .bmi2);
    return .{
        .bindings = translator.mod,
        .object = buildNativePrecompileObject(b, target, optimize, blst_dep, mcl_dep, pic, mcl_jit),
        .link_libcpp = mcl_jit,
        .blst_lib = buildBlstLibrary(b, target, optimize, blst_dep, pic),
    };
}

const ChildBuildConfig = struct {
    directory: []const u8,
    step_name: []const u8,
    description: []const u8,
    child_step: []const u8,
    optimize: ?[]const u8 = null,
    bench_optimize: ?[]const u8 = null,
    target: ?std.Build.ResolvedTarget = null,
    example_name: ?[]const u8 = null,
    support_min: ?[]const u8 = null,
    support_max: ?[]const u8 = null,
    micro_filter: ?[]const u8 = null,
    build_args: []const []const u8 = &.{},
    evmz: EvmzBuildConfig,
    aggregate: ?*std.Build.Step = null,
    forward_args: bool = true,
};

fn addChildBuild(b: *std.Build, config: ChildBuildConfig) void {
    const run = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
    });
    if (config.target) |target| {
        run.addArg(b.fmt("-Dtarget={s}", .{target.query.zigTriple(b.allocator) catch @panic("OOM")}));
        run.addArg(b.fmt("-Dcpu={s}", .{target.query.serializeCpuAlloc(b.allocator) catch @panic("OOM")}));
    }
    if (config.optimize) |name| run.addArg(b.fmt("-Doptimize={s}", .{name}));
    if (config.bench_optimize) |name| run.addArg(b.fmt("-Dbench-optimize={s}", .{name}));
    if (config.example_name) |name| run.addArg(b.fmt("-Dexample-name={s}", .{name}));
    if (config.support_min) |revision| run.addArg(b.fmt("-Dbench-support-min={s}", .{revision}));
    if (config.support_max) |revision| run.addArg(b.fmt("-Dbench-support-max={s}", .{revision}));
    if (config.micro_filter) |filter| run.addArg(b.fmt("-Dmicro-filter={s}", .{filter}));
    run.addArgs(config.build_args);
    addEvmzBuildArgs(run, b, config.evmz);
    run.addArg(config.child_step);
    if (config.forward_args) {
        run.addArg("--");
        run.addPassthruArgs();
    }
    run.setCwd(b.path(config.directory));

    const step = b.step(config.step_name, config.description);
    step.dependOn(&run.step);
    if (config.aggregate) |parent| parent.dependOn(step);
}

fn addEestDelegate(
    b: *std.Build,
    step_name: []const u8,
    description: []const u8,
    child_step: []const u8,
    optimize: ?[]const u8,
    bench_optimize: ?[]const u8,
    evmz: EvmzBuildConfig,
    aggregate: ?*std.Build.Step,
) void {
    addChildBuild(b, .{
        .directory = "eest",
        .step_name = step_name,
        .description = description,
        .child_step = child_step,
        .optimize = optimize,
        .bench_optimize = bench_optimize,
        .evmz = evmz,
        .aggregate = aggregate,
    });
}

fn addBenchDelegate(
    b: *std.Build,
    step_name: []const u8,
    description: []const u8,
    child_step: []const u8,
    optimize: ?[]const u8,
    evmz: EvmzBuildConfig,
    aggregate: ?*std.Build.Step,
) void {
    addChildBuild(b, .{
        .directory = "bench",
        .step_name = step_name,
        .description = description,
        .child_step = child_step,
        .optimize = optimize,
        .evmz = evmz,
        .aggregate = aggregate,
    });
}

fn addExamplesDelegate(
    b: *std.Build,
    step_name: []const u8,
    description: []const u8,
    child_step: []const u8,
    example_name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: []const u8,
    evmz: EvmzBuildConfig,
    aggregate: ?*std.Build.Step,
) void {
    addChildBuild(b, .{
        .directory = "examples",
        .step_name = step_name,
        .description = description,
        .child_step = child_step,
        .optimize = optimize,
        .target = target,
        .example_name = example_name,
        .evmz = evmz,
        .aggregate = aggregate,
    });
}

fn addSszBenchDelegate(b: *std.Build, optimize_name: []const u8) void {
    const run = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        b.fmt("-Doptimize={s}", .{optimize_name}),
        "bench",
    });
    run.addArg("--");
    run.addPassthruArgs();
    run.setCwd(b.path("pkg/ssz/bench"));

    const step = b.step("ssz-bench", "Run standalone SSZ codec benchmarks");
    step.dependOn(&run.step);
}

fn addBenchRevisionDelegate(
    b: *std.Build,
    step_name: []const u8,
    description: []const u8,
    child_step: []const u8,
    optimize: []const u8,
    support_min: ?[]const u8,
    support_max: ?[]const u8,
    evmz: EvmzBuildConfig,
) void {
    addChildBuild(b, .{
        .directory = "bench",
        .step_name = step_name,
        .description = description,
        .child_step = child_step,
        .optimize = optimize,
        .support_min = support_min,
        .support_max = support_max,
        .evmz = evmz,
    });
}

fn addBenchMicroDelegate(
    b: *std.Build,
    optimize: []const u8,
    micro_filter: ?[]const u8,
    evmz: EvmzBuildConfig,
) void {
    addChildBuild(b, .{
        .directory = "bench",
        .step_name = "bench-micro",
        .description = "Run focused zBench micro benchmarks",
        .child_step = "micro",
        .optimize = optimize,
        .micro_filter = micro_filter,
        .evmz = evmz,
        .forward_args = false,
    });
}

fn addEvmzBuildArgs(run: *std.Build.Step.Run, b: *std.Build, config: EvmzBuildConfig) void {
    run.addArg(b.fmt("-Dprofile={t}", .{config.profile}));
    run.addArg(b.fmt("-Dnative-keccak={t}", .{config.native_keccak}));
    run.addArg(b.fmt("-Dmcl-jit={}", .{config.mcl_jit}));
}

const XkcpLane = enum {
    x86_64_dispatch,
    aarch64_dispatch,
    generic64,
};

fn buildXkcpObject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    dep: *std.Build.Dependency,
    name: []const u8,
    pic: ?bool,
) *std.Build.Step.Compile {
    const lane: XkcpLane = switch (target.result.cpu.arch) {
        .x86_64 => if (target.result.os.tag == .windows) .generic64 else .x86_64_dispatch,
        .aarch64 => switch (target.result.os.tag) {
            .linux, .macos => .aarch64_dispatch,
            else => .generic64,
        },
        .riscv64 => .generic64,
        else => unreachable,
    };

    const config = switch (lane) {
        .x86_64_dispatch =>
        \\#define XKCP_has_KeccakP1600
        \\#define XKCP_has_x86_64_CPU_detection
        \\
        ,
        .aarch64_dispatch =>
        \\#define XKCP_has_KeccakP1600
        \\#define XKCP_has_aarch64_CPU_detection
        \\
        ,
        .generic64 =>
        \\#define XKCP_has_KeccakP1600
        \\
        ,
    };
    const generated = b.addWriteFiles();
    const config_header = generated.add("xkcp/config.h", config);
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = pic,
    });
    const c_flags = &[_][]const u8{
        "-std=c11",
        "-Wall",
        "-Wextra",
    };

    module.addIncludePath(config_header.dirname());
    module.addIncludePath(dep.path("lib/common"));
    module.addIncludePath(dep.path("lib/high/Keccak"));
    module.addIncludePath(dep.path("lib/low/common"));
    module.addIncludePath(dep.path("lib/low/KeccakP-1600/common"));
    module.addIncludePath(dep.path("lib/low/KeccakP-1600/plain-64bits"));
    module.addCSourceFile(.{
        .file = dep.path("lib/high/Keccak/KeccakSponge.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("src/crypto/xkcp_keccak.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = dep.path("lib/low/KeccakP-1600/plain-64bits/KeccakP-1600-opt64.c"),
        .flags = c_flags,
    });

    switch (lane) {
        .x86_64_dispatch => {
            module.addIncludePath(dep.path("lib/low/x86-64-dispatch"));
            module.addIncludePath(dep.path("lib/low/KeccakP-1600/AVX2"));
            module.addIncludePath(dep.path("lib/low/KeccakP-1600/AVX512"));
            module.addCSourceFile(.{
                .file = dep.path("lib/low/x86-64-dispatch/x86-64-dispatch.c"),
                .flags = c_flags,
            });
            const asm_flags: []const []const u8 = if (target.result.os.tag == .macos)
                &.{ "-Wa,-defsym,old_gas_syntax=1", "-Wa,-defsym,no_plt=1" }
            else
                &.{};
            module.addCSourceFile(.{
                .file = dep.path("lib/low/KeccakP-1600/AVX2/KeccakP-1600-AVX2.s"),
                .flags = asm_flags,
            });
            module.addCSourceFile(.{
                .file = dep.path("lib/low/KeccakP-1600/AVX512/KeccakP-1600-AVX512.s"),
                .flags = asm_flags,
            });
        },
        .aarch64_dispatch => {
            module.addIncludePath(dep.path("lib/low/aarch64-dispatch"));
            module.addIncludePath(dep.path("lib/low/KeccakP-1600/ARMv8A-SHA3"));
            module.addCSourceFile(.{
                .file = dep.path("lib/low/aarch64-dispatch/aarch64-dispatch.c"),
                .flags = c_flags,
            });
            module.addCSourceFile(.{
                .file = dep.path("lib/low/KeccakP-1600/ARMv8A-SHA3/KeccakP-1600-x1-v84a.c"),
                .flags = c_flags,
            });
            module.addCSourceFile(.{
                .file = b.path("src/crypto/xkcp_aarch64.S"),
                .flags = &.{"-D__ARM_FEATURE_SHA3=1"},
            });
        },
        .generic64 => module.addIncludePath(dep.path("lib/low/KeccakP-1600/plain-64bits/SnP")),
    }

    return b.addObject(.{ .name = name, .root_module = module });
}

fn addNativeKeccak(module: *std.Build.Module, xkcp_object: ?*std.Build.Step.Compile) void {
    const object = xkcp_object orelse return;
    module.link_libc = true;
    module.addObject(object);
}

/// Compiles upstream libsecp256k1 into `module` rather than into a separate
/// object: a relocatable object link localizes hidden symbols, which would
/// leave the Zig bindings in `src/crypto/libsecp256k1.zig` nothing to link.
/// Hidden visibility still keeps upstream out of any shared-library export
/// table. The C compiles are content-cached, so the modules that share the
/// dependency do not multiply the work.
fn addNativeSecp256k1(module: *std.Build.Module, dependency: ?*std.Build.Dependency) void {
    const dep = dependency orelse return;
    const b = module.owner;
    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "secp256k1",
        .c_source_file = b.addWriteFiles().add("secp256k1.h", "#include <secp256k1.h>\n#include <secp256k1_ecdh.h>\n#include <secp256k1_preallocated.h>\n#include <secp256k1_recovery.h>\n"),
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
    });
    translator.addIncludePath(dep.path("include"));
    module.addImport("secp256k1_c", translator.mod);
    const target = module.resolved_target.?;
    const common_flags = [_][]const u8{
        // Match upstream's language baseline and keep dependency warnings visible.
        "-std=c90",
        "-Wall",
        "-Wextra",

        // Keep upstream's public C API internal to evmz.
        "-fvisibility=hidden",
        "-DSECP256K1_NO_API_VISIBILITY_ATTRIBUTES=1",

        // Recovery serves ecrecover and node-id recovery; ECDH serves the devp2p
        // ECIES handshake. Both are optional modules upstream.
        "-DENABLE_MODULE_RECOVERY=1",
        "-DENABLE_MODULE_ECDH=1",

        // Upstream's defaults: the 15-bit verification window and the 22 KiB
        // signing table, since `crypto.secp256k1` signs as well as recovers.
        "-DECMULT_WINDOW_SIZE=15",
        "-DCOMB_BLOCKS=11",
        "-DCOMB_TEETH=6",
    };
    const x86_64_flags = common_flags ++ [_][]const u8{
        // Upstream enables this after an assembler capability check. Zig's Clang
        // supports it on the non-Windows x86-64 targets selected below.
        "-DUSE_ASM_X86_64=1",
    };
    const flags: []const []const u8 = if (target.result.cpu.arch == .x86_64 and target.result.os.tag != .windows)
        &x86_64_flags
    else
        &common_flags;

    module.link_libc = true;
    module.addIncludePath(dep.path("include"));
    module.addIncludePath(dep.path("src"));
    module.addCSourceFile(.{ .file = dep.path("src/secp256k1.c"), .flags = flags });
    module.addCSourceFile(.{ .file = dep.path("src/precomputed_ecmult.c"), .flags = flags });
    module.addCSourceFile(.{ .file = dep.path("src/precomputed_ecmult_gen.c"), .flags = flags });
}

fn addPrecompileNative(
    b: *std.Build,
    module: *std.Build.Module,
    deps: NativePrecompileDeps,
) void {
    module.link_libc = true;
    if (deps.link_libcpp) module.link_libcpp = true;
    module.addIncludePath(b.path("src/precompile"));
    module.addImport("precompile_c", deps.bindings);
    if (deps.object.kind == .lib) module.linkLibrary(deps.object) else module.addObject(deps.object);
    module.linkLibrary(deps.blst_lib);
}

fn buildNativePrecompileObject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    blst_dep: *std.Build.Dependency,
    mcl_dep: *std.Build.Dependency,
    pic: ?bool,
    mcl_jit: bool,
) *std.Build.Step.Compile {
    const mcl_common_flags = [_][]const u8{
        "-std=c++20",
        "-Wall",
        "-Wextra",
        "-Wno-missing-field-initializers",
        "-DNDEBUG",
        "-DMCL_FP_BIT=256",
        "-DMCL_FR_BIT=256",
        "-DMCL_USE_LLVM=1",
        "-DMCL_BINT_ASM=1",
        "-DMCL_BINT_ASM_X64=0",
        "-DMCL_MSM=0",
    };
    // Without the JIT, mcl builds in its standalone mode: no exceptions, no
    // std::string, no malloc. With -fno-rtti, no C++ statics needing a
    // guard or __cxa_atexit, and bn254.cpp avoiding the standard library's
    // allocating types, the object references only libc and compiler-rt.
    // -fno-threadsafe-statics is safe: mcl's only guarded statics belong to its
    // random generator, which no precompile calls. The JIT (xbyak) needs
    // std::string and exceptions, so it keeps the C++ runtime.
    const mcl_flags: []const []const u8 = if (mcl_jit)
        &mcl_common_flags
    else
        &(mcl_common_flags ++ [_][]const u8{
            "-DMCL_DONT_USE_XBYAK",
            "-DMCL_STANDALONE",
            "-fno-exceptions",
            "-fno-rtti",
            "-fno-threadsafe-statics",
            "-fno-use-cxa-atexit",
        });
    const c_flags = &[_][]const u8{
        "-Wall",
        "-Wextra",
    };
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // For libc++'s headers; an object links nothing.
        .link_libcpp = true,
        .pic = pic,
    });
    module.addIncludePath(blst_dep.path("bindings"));
    module.addIncludePath(mcl_dep.path("include"));
    module.addIncludePath(mcl_dep.path("src"));
    module.addCSourceFile(.{ .file = b.path("src/precompile/bn254.cpp"), .flags = mcl_flags });
    module.addCSourceFile(.{ .file = mcl_dep.path("src/fp.cpp"), .flags = mcl_flags });
    module.addCSourceFile(.{ .file = mcl_dep.path("src/bn_c256.cpp"), .flags = mcl_flags });
    // mcl's config.hpp switches to 32-bit limbs on wasm, so its IR must match.
    const wasm = target.result.cpu.arch.isWasm();
    module.addCSourceFile(.{ .file = mcl_dep.path(if (wasm) "src/base32.ll" else "src/base64.ll"), .flags = mcl_flags });
    module.addCSourceFile(.{ .file = mcl_dep.path(if (wasm) "src/bint32.ll" else "src/bint64.ll"), .flags = mcl_flags });
    module.addCSourceFile(.{ .file = b.path("src/precompile/bls12.c"), .flags = c_flags });
    module.addCSourceFile(.{ .file = b.path("src/precompile/kzg.c"), .flags = c_flags });
    const name = if (pic == true) "native-precompiles-pic" else "native-precompiles";
    // wasm-ld drops mcl's symbols from a relocatable object, so wasm links
    // the providers as an archive instead.
    if (wasm) return b.addLibrary(.{ .name = name, .linkage = .static, .root_module = module });
    return b.addObject(.{ .name = name, .root_module = module });
}

// BLST must stay a static library: folding assembly.S into the relocatable
// native-precompiles object breaks the optimized Mach-O final link (internal
// assembly labels are discarded/rebased, so add_mod_384 falls through into
// add_mod_384x and corrupts the stack).
fn buildBlstLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    blst_dep: *std.Build.Dependency,
    pic: ?bool,
) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = pic,
    });
    switch (target.result.cpu.arch) {
        .aarch64, .x86_64 => {
            const blst_flags = &[_][]const u8{ "-O2", "-ffreestanding", "-D__BLST_PORTABLE__" };
            module.addCSourceFile(.{ .file = blst_dep.path("src/server.c"), .flags = blst_flags });
            // Match the C feature selection even when the target enables ADX.
            module.addCSourceFile(.{ .file = blst_dep.path("build/assembly.S"), .flags = blst_flags });
        },
        else => {
            const blst_flags = &[_][]const u8{ "-O2", "-ffreestanding", "-D__BLST_PORTABLE__", "-D__BLST_NO_ASM__" };
            module.addCSourceFile(.{ .file = blst_dep.path("src/server.c"), .flags = blst_flags });
        },
    }
    return b.addLibrary(.{
        .name = if (pic == true) "blst-pic" else "blst",
        .linkage = .static,
        .root_module = module,
    });
}
