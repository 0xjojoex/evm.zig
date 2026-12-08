//! Exact-spec EVM compiler.
//!
//! `Vm(spec)` closes every semantic choice at comptime. Runtime fork selection
//! belongs to the caller; no revision state enters the generated VM.

const std = @import("std");

const block_hash_source = @import("./block/HashSource.zig");
const block_lifecycle = @import("./block/lifecycle.zig");
const engine_spec = @import("./spec.zig");
const ethereum_block_execution = @import("./vm/block_execution.zig");
const executor_module = @import("./executor.zig");
const execution = @import("./execution.zig");
const Host = @import("./Host.zig");
const interpreter = @import("./interpreter.zig");
const OpenWorld = @import("./state/OpenWorld.zig");
const ClosedWorld = @import("./eth/bal/ClosedWorld.zig");
const transaction = @import("./transaction.zig");
const transaction_result = @import("./transaction/result.zig");

pub const StateReader = executor_module.state_io.StateReader;
pub const BlockHashSource = block_hash_source;
pub const Committer = executor_module.state_io.Committer;
pub const Log = Host.Log;

/// Block/environment values supplied by the caller.
///
/// The engine has exactly one of these. Transaction preparation reads the same
/// type the caller fills in, so there is nothing to copy between the two.
pub const Env = transaction.Env;

/// Terminal status of a transaction that reached execution.
pub const TxStatus = execution.Status;

/// Complete `Vm.transact` error surface, declared concretely so tooling can
/// resolve `Vm.Error` without evaluating the program binder.
pub const TransactError = executor_module.errors.Error || error{Overflow};

/// Caller input for one transaction of type `Transaction`. Memoized per type,
/// so every Ethereum VM shares one `TransactInput`.
fn TransactInputFor(comptime Transaction: type) type {
    return struct {
        env: Env,
        tx: Transaction,
        progress: transaction.PreparationBlockProgress = .{},
    };
}

pub const TxExecutionResult = transaction_result.Execution;
pub const TxReceiptView = transaction_result.Receipt;

pub const BlockResult = ethereum_block_execution.Result;

/// Read-only account view borrowed from an Executor overlay/state-reader cache.
pub const AccountView = struct {
    nonce: u64,
    balance: u256,
    code: []const u8 = &.{},
};

pub const Call = executor_module.Call;
pub const Create = executor_module.Create;
pub const Result = executor_module.Result;
pub const CompileOptions = executor_module.CompileOptions;

pub const AfterTransactionContext = block_lifecycle.AfterTransactionContext;
pub const FinalizeBlockContext = block_lifecycle.FinalizeBlockContext;

/// Compile one complete exact specification into its concrete VM type.
/// Runtime fork selection belongs outside this boundary.
pub fn Vm(comptime spec: engine_spec.Spec) type {
    return VmWithOptions(spec, .{});
}

/// Compile the exact execution engine used to author a transaction family.
/// `Vm(spec)` adds Ethereum's transaction program and runtime storage.
pub fn Engine(comptime spec: engine_spec.Spec) type {
    return EngineWithOptions(spec, .{});
}

pub fn EngineWithOptions(
    comptime spec: engine_spec.Spec,
    comptime options_value: CompileOptions,
) type {
    return EngineType(spec, OpenWorld, options_value);
}

pub fn VmWithOptions(comptime spec: engine_spec.Spec, comptime options_value: CompileOptions) type {
    return VmType(spec, OpenWorld, options_value);
}

/// `Vm(spec)` over `eth.bal.ClosedWorld`: state is declared up front by the
/// block access list. Both this and `Vm` run from a witness. Requires a spec
/// with `block.block_access_list` and admitted state at initialization.
pub fn BalVm(comptime spec: engine_spec.Spec) type {
    return BalVmWithOptions(spec, .{});
}

pub fn BalEngine(comptime spec: engine_spec.Spec) type {
    return BalEngineWithOptions(spec, .{});
}

pub fn BalEngineWithOptions(
    comptime spec: engine_spec.Spec,
    comptime options_value: CompileOptions,
) type {
    return EngineType(spec, ClosedWorld, options_value);
}

pub fn BalVmWithOptions(
    comptime spec: engine_spec.Spec,
    comptime options_value: CompileOptions,
) type {
    return VmType(spec, ClosedWorld, options_value);
}

pub fn VmType(
    comptime specification: engine_spec.Spec,
    comptime WorldType: type,
    comptime options_value: CompileOptions,
) type {
    return VmTypeWithChain(specification, WorldType, options_value, ethereum_chain);
}

/// The default chain: Ethereum's transactions and transition, unchanged.
pub const ethereum_chain = struct {
    pub const Transaction = transaction.Transaction;

    pub fn Transition(comptime ExactEngine: type, comptime Ethereum: type) type {
        _ = ExactEngine;
        return Ethereum;
    }
};

/// `VmWithOptions(spec, options)` whose transactions are a chain's own.
/// Experimental.
///
/// `Chain` is a namespace. It declares `Transition(Engine, Ethereum)`, which
/// returns a type with `transact(*Engine.Context(Ethereum.Input), Transaction)
/// TransactError!TransitionOutcomeType(Output, Rejection)`, where `Output` is
/// `Chain.Output` or, by default, `TxExecutionResult`.
/// `Ethereum` is the default transition over the same input: a chain usually
/// calls `Ethereum.prepare`, adjusts the settlement plan (an extra upfront fee,
/// a different fee recipient), calls `Ethereum.transactPrepared`, and may then
/// move balances through the context, such as a base-fee credit. The
/// transaction stays open until `transact` returns, so those writes join its
/// journal, receipt, and block. A transaction the chain runs itself, such as
/// a deposit, must call `context.beginTransaction()` and then
/// `context.runPrelude()` before any write and before returning `.completed`,
/// so the block's before-transaction system calls run inside it, as they do
/// for Ethereum's. Completing without an open transaction is asserted: a
/// panic in safe builds, unchecked illegal behavior in unsafe ones.
///
/// `Chain.Transaction` and `Chain.Output` are optional and default to
/// `transaction.Transaction` and `TxExecutionResult`. A chain `Output` embeds
/// the Ethereum result as `execution: TxExecutionResult` and adds what its
/// receipts need, such as an OP deposit's nonce. A chain that declares either
/// also declares what the block driver needs to fold it:
/// - `gasLimit(*const Transaction) u64`;
/// - `blobGasUsed(*const Transaction) !u64`, or a plain `u64`;
/// - `encodeReceipt(allocator, *const Transaction, *const Output, receipt,
///   *const [256]u8 logs bloom) ![]u8`.
///
/// A chain whose blocks settle at their end, such as BSC's Parlia, declares
/// `deferred(*const Transaction, Env) bool` and `finalize(context) !void`.
/// Deferred transactions skip the block-gas precheck and the in-order fold;
/// after every other payload transaction, and before withdrawals and the
/// spec's end-of-block system calls, `finalize` runs them in body order with
/// `context.transactNext()`, inspecting each with `context.next()`, and may
/// edit state between them (`balance`, `nonce`, `addBalance`,
/// `subtractBalance`, `setCode`). It returns `error.ChainRuleViolation` for a
/// block that breaks the chain's rules and propagates `error.BlockTerminated`.
/// Each must run exactly once. Such a chain binds validation only.
///
/// `eth.block_stf.Bind` runs a chain VM like any other; the chain's rules stay
/// in `Chain`.
pub fn VmWithChain(
    comptime spec: engine_spec.Spec,
    comptime options_value: CompileOptions,
    comptime Chain: type,
) type {
    return VmTypeWithChain(spec, OpenWorld, options_value, Chain);
}

fn VmTypeWithChain(
    comptime specification: engine_spec.Spec,
    comptime WorldType: type,
    comptime options_value: CompileOptions,
    comptime ChainType: type,
) type {
    return struct {
        const Self = @This();
        pub const spec = specification;
        pub const compile_options = options_value;
        /// The chain this VM's transactions and block folding follow.
        pub const Chain = ChainType;

        const ChainTransaction = if (@hasDecl(ChainType, "Transaction"))
            ChainType.Transaction
        else
            transaction.Transaction;
        const ChainOutput = if (@hasDecl(ChainType, "Output"))
            ChainType.Output
        else
            TxExecutionResult;
        const Input = TransactInputFor(ChainTransaction);
        const ExactEngine = EngineType(spec, WorldType, options_value);
        const Family = ChainType.Transition(ExactEngine, ExactEngine.EthereumTransition(Input));
        const Program = ExactEngine.Program(
            Input,
            ChainOutput,
            transaction.validation.ValidationError,
            TransactError,
            Family,
        );
        const BlockExecutionType = ethereum_block_execution.ExecutionType(Program);
        pub const World = WorldType;
        pub const Executor = ExactEngine.Executor;
        pub const Init = Executor.Init;
        pub const Interpreter = interpreter.Interpreter(spec);
        pub const Transaction = ChainTransaction;
        pub const TransactInput = Input;
        pub const Output = ChainOutput;
        pub const Rejection = transaction.validation.ValidationError;
        pub const Executed = Executor.Executed(ChainOutput);
        pub const Outcome = transaction.program.TransactOutcomeType(Executed, Rejection);
        pub const Error = TransactError;
        pub const BlockExecution = BlockExecutionType;

        /// Executor-level entry points for callers that manage the Executor
        /// themselves (BlockSTF, differential lanes). Same ownership contract
        /// as the method forms below.
        pub const Advanced = struct {
            pub const transact = Program.transact;
            pub const observe = Program.observe;
            pub const capture = Program.capture;
        };

        executor: Executor,

        pub fn init(allocator: std.mem.Allocator, options: Init) Self {
            return .{ .executor = Executor.init(allocator, options) };
        }

        pub fn deinit(self: *Self) void {
            self.executor.deinit();
        }

        /// Execute one Ethereum transaction.
        ///
        /// Rejection changes no state. Completion returns the sole
        /// rollback-armed `Executed` owner, which the caller must retain or
        /// discard before reusing this VM.
        pub fn transact(self: *Self, input: TransactInput) Error!Outcome {
            return Program.transact(&self.executor, input);
        }

        /// Borrow a transaction facade that records state observations.
        pub fn observe(self: *Self) Program.Instrumented {
            return Program.observe(&self.executor);
        }

        /// Borrow a transaction facade bound to caller-owned capture storage.
        pub fn capture(
            self: *Self,
            context: *executor_module.CaptureContext,
        ) Program.Instrumented {
            return Program.capture(&self.executor, context);
        }
    };
}

/// Compile one exact execution engine. Every transaction-layer type derives
/// from this root instead of accepting the same dependency in several forms.
pub fn EngineType(
    comptime spec: engine_spec.Spec,
    comptime World: type,
    comptime compile_options: CompileOptions,
) type {
    return struct {
        pub const Executor = executor_module.ExecutorType(spec, World, compile_options);

        pub fn Context(comptime Input: type) type {
            return transaction.program.ContextType(
                spec,
                World,
                compile_options,
                Input,
            );
        }

        pub fn EthereumTransition(comptime Input: type) type {
            return transaction.transition.ImplType(
                spec,
                World,
                compile_options,
                Input,
            );
        }

        pub fn Program(
            comptime Input: type,
            comptime Output: type,
            comptime Rejection: type,
            comptime Error: type,
            comptime Family: type,
        ) type {
            return transaction.program.ProgramType(
                spec,
                World,
                compile_options,
                Input,
                Output,
                Rejection,
                Error,
                Family,
            );
        }
    };
}
