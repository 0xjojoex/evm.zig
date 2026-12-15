const std = @import("std");

const evmz = @import("../evm.zig");
const Spec = @import("../spec.zig").Spec;
const Interpreter = @import("../interpreter.zig");
const Opcode = @import("../opcode.zig").Opcode;
const Stack = @import("../Stack.zig");
const Memory = @import("../Memory.zig");
const uint256 = @import("../uint256.zig");
const instruction = @import("../instruction.zig");
const environment = @import("../instruction/environment.zig");
const immediate = @import("../instruction/immediate.zig");
const storage = @import("../instruction/storage.zig");
const system = @import("../instruction/system.zig");
const trace = @import("../trace.zig");

const CallFrame = Interpreter.CallFrame;

/// Write a stack word as one 32-byte store on x86_64. Results computed in
/// general registers otherwise leave as four 8-byte stores, and the next
/// handler's 32-byte load of the word cannot forward from them.
inline fn storeWord(slot: *u256, value: u256) void {
    if (comptime @import("builtin").cpu.arch == .x86_64) {
        const vector: *align(1) volatile @Vector(4, u64) = @ptrCast(slot);
        vector.* = @bitCast(value);
    } else {
        slot.* = value;
    }
}

/// Whether a 32-byte word is byte-swapped in one vector register. x86_64 needs
/// the SSSE3 byte shuffle for that; without it the swap stays in general
/// registers.
const swap_word_in_vector = @import("builtin").cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(@import("builtin").cpu.features, .ssse3);

/// Read the big-endian word at `bytes` into a stack slot. On x86_64 it leaves
/// as one 32-byte store, for the reason given at `storeWord`.
inline fn storeWordFromBytes(slot: *u256, bytes: *const [32]u8) void {
    if (comptime swap_word_in_vector) {
        const wire: @Vector(32, u8) = bytes.*;
        const vector: *align(1) volatile @Vector(32, u8) = @ptrCast(slot);
        vector.* = std.simd.reverseOrder(wire);
    } else {
        storeWord(slot, uint256.fromBytes32(bytes));
    }
}

/// Read the memory word at `offset` into a stack slot. Asserts that the word
/// lies inside `items`.
inline fn loadMemoryWord(items: []const u8, offset: usize, slot: *u256) void {
    if (comptime @import("builtin").cpu.arch != .x86_64) return Memory.readWordInto(items, offset, slot);
    std.debug.assert(offset + 32 <= items.len);
    storeWordFromBytes(slot, items[offset..][0..32]);
}

/// Write a stack slot to the memory word at `offset`. With a vector byte swap
/// the word leaves as one 32-byte store, so a `loadMemoryWord` of the same
/// offset right after it forwards from that store. Asserts that the word lies
/// inside `items`.
inline fn storeMemoryWord(items: []u8, offset: usize, slot: *const u256) void {
    if (comptime !swap_word_in_vector) return Memory.writeWordFrom(items, offset, slot);
    std.debug.assert(offset + 32 <= items.len);
    const word: @Vector(32, u8) = @bitCast(slot.*);
    const vector: *align(1) volatile @Vector(32, u8) = @ptrCast(items[offset..][0..32]);
    vector.* = std.simd.reverseOrder(word);
}

const handler_cc: std.lang.CallingConvention = switch (@import("builtin").cpu.arch) {
    // No callee-saved registers: a handler that needs scratch registers does not
    // push and pop them on every opcode. Every handler in a tail chain shares it.
    .x86_64 => .{ .x86_64_preserve_none = .{} },
    .aarch64 => .{ .aarch64_preserve_none = .{} },
    else => .auto,
};

const TailStatus = enum(u8) {
    done,
    out_of_gas,
    thrown,
};

const BinaryOp = enum {
    add,
    mul,
    sub,
    div,
    sdiv,
    mod,
    smod,
    lt,
    gt,
    slt,
    sgt,
    eq,
    byte,
    bit_and,
    bit_or,
    bit_xor,
    sign_extend,
};

const UnaryOp = enum {
    iszero,
    bit_not,
    count_leading_zeros,
};

const TernaryOp = enum {
    add_mod,
    mul_mod,
};

const ShiftOp = enum {
    left,
    right,
    arithmetic,
};

const FrameValue = enum {
    address,
    caller,
    call_value,
    calldata_size,
    code_size,
    return_data_size,
};

const ContextValue = enum {
    origin,
    gas_price,
    base_fee,
    coinbase,
    timestamp,
    number,
    slot_number,
    prev_randao,
    gas_limit,
    chain_id,
    blob_base_fee,
};

const HostValue = enum {
    balance,
    code_size,
    code_hash,
    self_balance,
};

const CopySource = enum {
    calldata,
    code,
    return_data,
};

const TerminalStatus = enum {
    success,
    revert,
};

pub const Continuation = enum {
    chain,
    step,
};

/// Tail dispatch for an exact specification.
///
/// traced: whether the dispatch table should include traced handlers.
/// continuation: whether a successful opcode dispatches its successor or
/// returns after spilling the next instruction state.
pub fn Dispatch(comptime spec: Spec, comptime cfg: struct {
    traced: bool,
    continuation: Continuation = .chain,
}) type {
    const traced = cfg.traced;
    const continuation = cfg.continuation;
    if (traced and continuation != .chain) {
        @compileError("traced tail dispatch requires chained continuation");
    }

    return struct {
        const Self = @This();
        const Instructions = instruction.Instruction(spec);
        const Environment = environment.Handlers(spec);
        const Storage = storage.Handlers(spec);
        const System = system.Handlers(spec);
        // ip rides in a register across tail calls; it always points at the NEXT
        // byte to decode (one past the handler's own opcode byte).
        const DispatchTable = struct { entries: [256]*const Handler };
        // Carry the table address across tail calls instead of reconstructing it per opcode.
        const Handler = fn (ip: [*]const u8, sp: [*]u256, next_gas: i64, *Context, *const DispatchTable) callconv(handler_cc) TailStatus;

        const JumpDestMaskInt = std.DynamicBitSetUnmanaged.MaskInt;

        const Context = struct {
            frame: *CallFrame,
            code_base: [*]const u8,
            // Jumpdest state copied from the prepared view so JUMP/JUMPI avoid
            // an extra pointer chase per jump.
            code_len: usize,
            jumpdest_masks: [*]const JumpDestMaskInt,
            stack_base: [*]u256,
            stack_limit: [*]u256,
            /// `frame.msg.is_static`, copied so write-protected builtins test
            /// one byte off `ctx` instead of chasing frame -> msg.
            is_static: bool,
            /// `frame.memory.bytes.items` and the gas already paid for that
            /// size. Refreshed by `refreshMemory` after every path that may
            /// resize memory; handlers never read the frame's view directly.
            mem_ptr: [*]u8 = undefined,
            mem_len: usize = 0,
            mem_cost: i64 = 0,
            final_ip: [*]const u8 = undefined,
            final_sp: [*]u256 = undefined,
            final_gas: i64 = 0,
            err: ?anyerror = null,
            capture: if (traced) *trace.TraceCapture else void = if (traced) undefined else {},

            inline fn pcOf(self: *const Context, ip: [*]const u8) usize {
                return @intFromPtr(ip) - @intFromPtr(self.code_base);
            }

            /// The analyzed mask is the authority: the scanner sets a bit only
            /// for a JUMPDEST byte outside PUSH data. Asserts that a set bit
            /// names a JUMPDEST byte.
            inline fn isValidJumpTarget(self: *const Context, target: usize) bool {
                if (target >= self.code_len) return false;
                const shift: std.math.Log2Int(JumpDestMaskInt) = @truncate(target);
                const mask = self.jumpdest_masks[target / @bitSizeOf(JumpDestMaskInt)];
                if (mask & (@as(JumpDestMaskInt, 1) << shift) == 0) return false;
                std.debug.assert(self.code_base[target] == @backingInt(Opcode.JUMPDEST));
                return true;
            }

            inline fn mem(self: *const Context) []u8 {
                return self.mem_ptr[0..self.mem_len];
            }

            /// Reload the memory view after a path that may have resized it.
            /// The paid cost is recomputed only when the size moved.
            inline fn refreshMemory(self: *Context) void {
                const items = self.frame.memory.bytes.items;
                if (items.len != self.mem_len) self.mem_cost = Memory.costOfSize(items.len);
                self.mem_ptr = items.ptr;
                self.mem_len = items.len;
            }

            inline fn finish(self: *Context, ip: [*]const u8, sp: [*]u256, gas: i64, status: TailStatus) TailStatus {
                self.final_ip = ip;
                self.final_sp = sp;
                self.final_gas = gas;
                return status;
            }

            inline fn spill(self: *Context, ip: [*]const u8, sp: [*]u256, gas: i64) void {
                self.frame.pc = self.pcOf(ip);
                self.frame.gas_left = gas;
                const stack_len = self.stackLen(sp);
                std.debug.assert(stack_len <= Stack.capacity);
                self.frame.stack.len = @intCast(stack_len);
            }

            inline fn reloadSp(self: *Context) [*]u256 {
                return self.stack_base + self.frame.stack.len;
            }

            /// Frame-backed/custom handlers may synchronously re-enter the host
            /// and grow the packed arena. Refresh activation-local pointers before
            /// the tail loop resumes.
            inline fn refreshStackBase(self: *Context) void {
                self.stack_base = self.frame.stack.base;
                self.stack_limit = self.stack_base + Stack.capacity;
            }

            inline fn stackLen(self: *const Context, sp: [*]u256) usize {
                return (@intFromPtr(sp) - @intFromPtr(self.stack_base)) / @sizeOf(u256);
            }

            /// Lowers the stack pointer by `needed` words and compares that
            /// against the base. Measuring the depth first costs every
            /// stack-reading opcode one more instruction on x86_64. Asserts
            /// that `needed` words fit below the address of `sp`.
            inline fn hasStack(self: *const Context, sp: [*]u256, needed: usize) bool {
                return @intFromPtr(sp) - needed * @sizeOf(u256) >= @intFromPtr(self.stack_base);
            }

            inline fn stackSlice(self: *const Context, sp: [*]u256) []const u256 {
                return self.stack_base[0..self.stackLen(sp)];
            }
        };

        // Resolve every byte directly to its exact invalid, custom, or builtin
        // target. Builtins use the source byte's finalized admission metadata.
        const table: DispatchTable = blk: {
            @setEvalBranchQuota(20_000);
            var handlers: [256]*const Handler = undefined;
            for (0..handlers.len) |opcode_index| {
                const opcode_byte: u8 = @intCast(opcode_index);
                handlers[opcode_index] = switch (Instructions.entry(opcode_byte).dispatchTarget()) {
                    .invalid => &tailInvalid,
                    .custom => |Custom| &CustomHandler(opcode_byte, Custom).run,
                    .builtin => &BuiltinHandler(opcode_byte).run,
                };
            }
            break :blk .{ .entries = handlers };
        };

        // Captured rows wrap the selected core handler, then the core handler's
        // tail edge returns to this table. There is no generic one-op loop.
        const traced_table: DispatchTable = if (traced) blk: {
            var handlers: [256]*const Handler = undefined;
            for (0..handlers.len) |opcode_byte| {
                handlers[opcode_byte] = &TracedHandler(@intCast(opcode_byte)).run;
            }
            break :blk .{ .entries = handlers };
        } else undefined;

        fn TracedHandler(comptime opcode_byte: u8) type {
            comptime std.debug.assert(traced);
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const opcode_ip = ip - 1;
                    const pc = ctx.pcOf(opcode_ip);

                    // Prepared bytecode has trailing zero padding. Complete the
                    // real final step at the logical boundary and never record
                    // the padded STOP.
                    if (pc >= ctx.frame.code.len) {
                        ctx.frame.halt(.stop);
                        ctx.capture.finishStep(.{
                            .pc_next = pc,
                            .gas_after = gas,
                            .outcome = tapeStepOutcome(&ctx.frame.state),
                            .stack = ctx.stackSlice(sp),
                            .memory = ctx.frame.memory.readBytes(0, ctx.frame.memory.len()),
                        }) catch |err| {
                            ctx.spill(opcode_ip, sp, gas);
                            ctx.err = err;
                            return .thrown;
                        };
                        return ctx.finish(opcode_ip, sp, gas, .done);
                    }

                    ctx.capture.finishStep(.{
                        .pc_next = pc,
                        .gas_after = gas,
                        .outcome = tapeStepOutcome(&ctx.frame.state),
                        .stack = ctx.stackSlice(sp),
                        .memory = ctx.frame.memory.readBytes(0, ctx.frame.memory.len()),
                    }) catch |err| {
                        ctx.spill(opcode_ip, sp, gas);
                        ctx.err = err;
                        return .thrown;
                    };
                    ctx.capture.beginStep(.{
                        .frame_id = undefined,
                        .pc = pc,
                        .opcode = opcode_byte,
                        .gas_before = gas,
                        .refund_before = ctx.frame.gas_refund,
                        .stack_len = ctx.stackLen(sp),
                        .stack_prefix_len = stackPrefixLen(opcode_byte, ctx.stackLen(sp)),
                        .memory_size = ctx.frame.memory.len(),
                        .memory_write = if (ctx.capture.capturesMemoryWrites())
                            builtinMemoryWritePlan(opcode_byte, ctx.stackSlice(sp))
                        else
                            null,
                    }) catch |err| {
                        ctx.spill(opcode_ip, sp, gas);
                        ctx.err = err;
                        return .thrown;
                    };
                    return @call(.always_tail, table.entries[opcode_byte], .{ ip, sp, gas, ctx, dispatch });
                }
            };
        }

        fn BuiltinHandler(comptime opcode_byte: u8) type {
            const opcode: Opcode = @fromBackingInt(@intCast(opcode_byte));
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const info = spec.instruction.entry(opcode_byte).info;
                    const next_gas = chargeGas(ip, sp, gas, ctx, info.static_gas) orelse return .out_of_gas;
                    if (comptime writeProtectedBuiltin(opcode)) {
                        if (ctx.is_static) return halt(ctx, ip, sp, next_gas, .write_protection);
                    }
                    if (comptime info.stack_in != 0) {
                        if (!ctx.hasStack(sp, info.stack_in)) {
                            @branchHint(.unlikely);
                            return halt(ctx, ip, sp, next_gas, .stack_underflow);
                        }
                    }
                    return @call(.always_tail, builtinBehaviorHandler(opcode), .{ ip, sp, next_gas, ctx, dispatch });
                }
            };
        }

        inline fn writeProtectedBuiltin(comptime target: Opcode) bool {
            return switch (target) {
                .SSTORE,
                .TSTORE,
                .LOG0,
                .LOG1,
                .LOG2,
                .LOG3,
                .LOG4,
                .CREATE,
                .CREATE2,
                .SELFDESTRUCT,
                => true,
                else => false,
            };
        }

        inline fn builtinBehaviorHandler(comptime opcode: Opcode) *const Handler {
            return switch (opcode) {
                .STOP => &tailStop,
                .ADD => &BinaryHandler(.add).run,
                .MUL => &BinaryHandler(.mul).run,
                .SUB => &BinaryHandler(.sub).run,
                .DIV => &BinaryHandler(.div).run,
                .SDIV => &BinaryHandler(.sdiv).run,
                .MOD => &BinaryHandler(.mod).run,
                .SMOD => &BinaryHandler(.smod).run,
                .ADDMOD => &TernaryHandler(.add_mod).run,
                .MULMOD => &TernaryHandler(.mul_mod).run,
                .EXP => &tailExp,
                .SIGNEXTEND => &BinaryHandler(.sign_extend).run,
                .LT => &BinaryHandler(.lt).run,
                .GT => &BinaryHandler(.gt).run,
                .SLT => &BinaryHandler(.slt).run,
                .SGT => &BinaryHandler(.sgt).run,
                .EQ => &BinaryHandler(.eq).run,
                .ISZERO => &UnaryHandler(.iszero).run,
                .AND => &BinaryHandler(.bit_and).run,
                .OR => &BinaryHandler(.bit_or).run,
                .XOR => &BinaryHandler(.bit_xor).run,
                .NOT => &UnaryHandler(.bit_not).run,
                .BYTE => &BinaryHandler(.byte).run,
                .SHL => &ShiftHandler(.left).run,
                .SHR => &ShiftHandler(.right).run,
                .SAR => &ShiftHandler(.arithmetic).run,
                .CLZ => &UnaryHandler(.count_leading_zeros).run,
                .KECCAK256 => &tailKeccak256,
                .ADDRESS => &FrameValueHandler(.address).run,
                .BALANCE => &HostValueHandler(.balance).run,
                .ORIGIN => &ContextValueHandler(.origin).run,
                .CALLER => &FrameValueHandler(.caller).run,
                .CALLVALUE => &FrameValueHandler(.call_value).run,
                .CALLDATALOAD => &tailCalldataLoad,
                .CALLDATASIZE => &FrameValueHandler(.calldata_size).run,
                .CALLDATACOPY => &CopyHandler(.calldata).run,
                .CODESIZE => &FrameValueHandler(.code_size).run,
                .CODECOPY => &CopyHandler(.code).run,
                .GASPRICE => &ContextValueHandler(.gas_price).run,
                .EXTCODESIZE => &HostValueHandler(.code_size).run,
                .EXTCODECOPY => &tailExtcodecopy,
                .RETURNDATASIZE => &FrameValueHandler(.return_data_size).run,
                .RETURNDATACOPY => &CopyHandler(.return_data).run,
                .EXTCODEHASH => &HostValueHandler(.code_hash).run,
                .BLOCKHASH => &tailBlockhash,
                .COINBASE => &ContextValueHandler(.coinbase).run,
                .TIMESTAMP => &ContextValueHandler(.timestamp).run,
                .NUMBER => &ContextValueHandler(.number).run,
                .PREVRANDAO => &ContextValueHandler(.prev_randao).run,
                .GASLIMIT => &ContextValueHandler(.gas_limit).run,
                .CHAINID => &ContextValueHandler(.chain_id).run,
                .SELFBALANCE => &HostValueHandler(.self_balance).run,
                .BASEFEE => &ContextValueHandler(.base_fee).run,
                .BLOBHASH => &tailBlobhash,
                .BLOBBASEFEE => &ContextValueHandler(.blob_base_fee).run,
                .SLOTNUM => &ContextValueHandler(.slot_number).run,
                .POP => &tailPop,
                .MLOAD => &tailMload,
                .MSTORE => &tailMstore,
                .MSTORE8 => &tailMstore8,
                .SLOAD => &tailSload,
                .SSTORE => &tailSstore,
                .JUMP => &tailJump,
                .JUMPI => &tailJumpi,
                .PC => &tailPc,
                .MSIZE => &tailMsize,
                .GAS => &tailGas,
                .JUMPDEST => &tailJumpdest,
                .TLOAD => &tailTload,
                .TSTORE => &tailTstore,
                .MCOPY => &tailMcopy,
                .PUSH0 => &tailPush0,
                .PUSH1, .PUSH2, .PUSH3, .PUSH4, .PUSH5, .PUSH6, .PUSH7, .PUSH8, .PUSH9, .PUSH10, .PUSH11, .PUSH12, .PUSH13, .PUSH14, .PUSH15, .PUSH16, .PUSH17, .PUSH18, .PUSH19, .PUSH20, .PUSH21, .PUSH22, .PUSH23, .PUSH24, .PUSH25, .PUSH26, .PUSH27, .PUSH28, .PUSH29, .PUSH30, .PUSH31, .PUSH32 => &PushHandler(opcode).run,
                .DUP1, .DUP2, .DUP3, .DUP4, .DUP5, .DUP6, .DUP7, .DUP8, .DUP9, .DUP10, .DUP11, .DUP12, .DUP13, .DUP14, .DUP15, .DUP16 => &DupHandler(opcode).run,
                .SWAP1, .SWAP2, .SWAP3, .SWAP4, .SWAP5, .SWAP6, .SWAP7, .SWAP8, .SWAP9, .SWAP10, .SWAP11, .SWAP12, .SWAP13, .SWAP14, .SWAP15, .SWAP16 => &SwapHandler(opcode).run,
                .LOG0 => &LogHandler(0).run,
                .LOG1 => &LogHandler(1).run,
                .LOG2 => &LogHandler(2).run,
                .LOG3 => &LogHandler(3).run,
                .LOG4 => &LogHandler(4).run,
                .DUPN, .SWAPN, .EXCHANGE => &ExtendedStackHandler(opcode).run,
                .CREATE, .CALL, .CALLCODE, .DELEGATECALL, .CREATE2, .STATICCALL, .SELFDESTRUCT => &SystemHandler(opcode).run,
                .RETURN => &TerminalHandler(.success).run,
                .REVERT => &TerminalHandler(.revert).run,
                .INVALID => &tailInvalid,
                else => @compileError("missing tail handler for builtin " ++ @tagName(opcode)),
            };
        }

        pub fn execute(frame: *CallFrame) anyerror!void {
            comptime {
                std.debug.assert(!traced);
                std.debug.assert(continuation == .chain);
            }
            return executeAt(frame, frame.code.ptr);
        }

        pub fn executeInstruction(frame: *CallFrame) anyerror!void {
            comptime {
                std.debug.assert(!traced);
                std.debug.assert(continuation == .step);
            }
            return executeAt(frame, frame.code.ptr);
        }

        fn executeAt(frame: *CallFrame, code_base: [*]const u8) anyerror!void {
            const stack_base = frame.stack.base;
            var ctx = Context{
                .frame = frame,
                .code_base = code_base,
                .code_len = frame.code.len,
                .jumpdest_masks = frame.jumpdest_masks,
                .stack_base = stack_base,
                .stack_limit = stack_base + Stack.capacity,
                .is_static = frame.msg.is_static,
            };
            ctx.refreshMemory();

            const ip = code_base + frame.pc;
            const status = dispatchFirst(ip, stack_base + frame.stack.len, frame.gas_left, &ctx, &table);
            switch (status) {
                .done => ctx.spill(ctx.final_ip, ctx.final_sp, ctx.final_gas),
                .out_of_gas => {
                    ctx.spill(ctx.final_ip, ctx.final_sp, ctx.final_gas);
                    frame.halt(.out_of_gas);
                },
                .thrown => return ctx.err.?,
            }
        }

        inline fn dispatchFirst(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) TailStatus {
            if (comptime continuation == .step) {
                @setEvalBranchQuota(30_000);
                return switch (ip[0]) {
                    inline 0...255 => |opcode_byte| table.entries[opcode_byte](ip + 1, sp, gas, ctx, dispatch),
                };
            }
            return dispatch.entries[ip[0]](ip + 1, sp, gas, ctx, dispatch);
        }

        pub fn executeTraced(capture: *trace.TraceCapture, frame: *CallFrame) anyerror!void {
            if (comptime !traced) @compileError("executeTraced requires tail_dispatch.bindTrace");

            // A resumed CALL/CREATE completes its parent step before its next
            // opcode begins. Suspended frames retain the pending step until the
            // runtime applies the child result.
            if (!frame.isSuspended()) {
                try capture.finishStep(.{
                    .pc_next = frame.pc,
                    .gas_after = frame.gas_left,
                    .outcome = tapeStepOutcome(&frame.state),
                    .stack = frame.stack.asSlice(),
                    .memory = frame.memory.readBytes(0, frame.memory.len()),
                });
            }
            if (!frame.isRunning()) return;
            if (frame.pc >= frame.code.len) {
                frame.halt(.stop);
                return;
            }

            const code_base = frame.code.ptr;
            const stack_base = frame.stack.base;
            var ctx = Context{
                .frame = frame,
                .code_base = code_base,
                .code_len = frame.code.len,
                .jumpdest_masks = frame.jumpdest_masks,
                .stack_base = stack_base,
                .stack_limit = stack_base + Stack.capacity,
                .is_static = frame.msg.is_static,
                .capture = capture,
            };
            ctx.refreshMemory();

            const ip = code_base + frame.pc;
            const status = traced_table.entries[ip[0]](ip + 1, stack_base + frame.stack.len, frame.gas_left, &ctx, &traced_table);
            switch (status) {
                .done => ctx.spill(ctx.final_ip, ctx.final_sp, ctx.final_gas),
                .out_of_gas => {
                    ctx.spill(ctx.final_ip, ctx.final_sp, ctx.final_gas);
                    frame.halt(.out_of_gas);
                },
                .thrown => return ctx.err.?,
            }

            if (!frame.isSuspended()) {
                try capture.finishStep(.{
                    .pc_next = frame.pc,
                    .gas_after = frame.gas_left,
                    .outcome = tapeStepOutcome(&frame.state),
                    .stack = frame.stack.asSlice(),
                    .memory = frame.memory.readBytes(0, frame.memory.len()),
                });
            }
        }

        // Zig requires .always_tail caller/callee signatures to match, so call this
        // only from opcode handlers with the Handler signature. `ip` must point at
        // the opcode byte to execute next.
        inline fn tailNext(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) TailStatus {
            if (comptime continuation == .step) return ctx.finish(ip, sp, gas, .done);
            return @call(.always_tail, dispatch.entries[ip[0]], .{ ip + 1, sp, gas, ctx, dispatch });
        }

        /// Whether a subtraction's borrow is a branch condition for free. It is
        /// where the subtraction sets a carry flag. RISC-V has no flags, so the
        /// borrow costs a register copy there and comparing first is shorter.
        const charge_by_borrow = switch (@import("builtin").cpu.arch) {
            .x86_64, .aarch64 => true,
            else => false,
        };

        /// Asserts that `gas` and `cost` are not negative.
        inline fn chargeGas(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, cost: i64) ?i64 {
            std.debug.assert(gas >= 0 and cost >= 0);
            if (comptime !charge_by_borrow) {
                if (cost > gas) {
                    @branchHint(.unlikely);
                    _ = ctx.finish(ip, sp, gas, .out_of_gas);
                    return null;
                }
                return gas - cost;
            }
            // Subtract first and branch on the borrow: comparing first costs every
            // opcode a second instruction. Neither operand is negative, so the
            // unsigned borrow is exactly `cost > gas`.
            const next_gas, const borrow = @subWithOverflow(@as(u64, @intCast(gas)), @as(u64, @intCast(cost)));
            if (borrow != 0) {
                @branchHint(.unlikely);
                // An out-of-gas halt zeroes the frame's gas, so the gas left
                // before the charge is not kept alive for this path.
                _ = ctx.finish(ip, sp, 0, .out_of_gas);
                return null;
            }
            return @bitCast(next_gas);
        }

        inline fn halt(ctx: *Context, ip: [*]const u8, sp: [*]u256, gas: i64, reason: Interpreter.FrameHalt) TailStatus {
            _ = gas;
            ctx.frame.halt(reason);
            return ctx.finish(ip, sp, 0, .done);
        }

        noinline fn recordError(ctx: *Context, ip: [*]const u8, sp: [*]u256, gas: i64, err: anyerror) void {
            @branchHint(.cold);
            ctx.spill(ip, sp, gas);
            ctx.err = err;
        }

        fn tailStop(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            _ = dispatch;
            ctx.frame.halt(.stop);
            return ctx.finish(ip, sp, gas, .done);
        }

        fn tailInvalid(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            _ = dispatch;
            return halt(ctx, ip, sp, gas, .invalid_opcode);
        }

        fn CustomHandler(comptime opcode_byte: u8, comptime Custom: type) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const info = spec.instruction.entry(opcode_byte).info;
                    const next_gas = chargeGas(ip, sp, gas, ctx, info.static_gas) orelse return .out_of_gas;
                    if (!ctx.hasStack(sp, info.stack_in)) return halt(ctx, ip, sp, next_gas, .stack_underflow);
                    ctx.spill(ip, sp, next_gas);
                    Custom.execute(spec, ctx.frame) catch |err| {
                        ctx.err = err;
                        return .thrown;
                    };
                    ctx.refreshStackBase();
                    if (!ctx.frame.isRunning()) {
                        return ctx.finish(ctx.code_base + ctx.frame.pc, ctx.reloadSp(), ctx.frame.gas_left, .done);
                    }
                    // A suspended or halted frame leaves this activation, so
                    // only a continuing one needs its memory view again.
                    ctx.refreshMemory();
                    return tailNext(ctx.code_base + ctx.frame.pc, ctx.reloadSp(), ctx.frame.gas_left, ctx, dispatch);
                }
            };
        }

        fn tailSload(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const key_slot = sp - 1;
            ctx.frame.gas_left = gas;
            const value = Storage.sloadAfterPop(ctx.frame, key_slot[0]) catch |err| {
                recordError(ctx, ip, key_slot, ctx.frame.gas_left, err);
                return .thrown;
            };
            const loaded = value orelse return ctx.finish(ip, key_slot, ctx.frame.gas_left, .done);
            storeWord(&key_slot[0], loaded);
            return tailNext(ip, sp, ctx.frame.gas_left, ctx, dispatch);
        }

        fn tailSstore(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const next_sp = sp - 2;
            const key = (sp - 1)[0];
            const value = next_sp[0];
            ctx.frame.gas_left = gas;
            Storage.sstoreAfterPop(ctx.frame, key, value) catch |err| {
                ctx.spill(ip, next_sp, ctx.frame.gas_left);
                ctx.err = err;
                return .thrown;
            };
            if (!ctx.frame.isRunning()) {
                return ctx.finish(ip, next_sp, ctx.frame.gas_left, .done);
            }
            return tailNext(ip, next_sp, ctx.frame.gas_left, ctx, dispatch);
        }

        fn tailTload(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const slot = sp - 1;
            const recipient: evmz.AddressWord = .fromAddress(ctx.frame.msg.recipient);
            const value = ctx.frame.host.getTransientStorage(recipient, slot[0]) catch |err| {
                recordError(ctx, ip, slot, gas, err);
                return .thrown;
            };
            storeWord(&slot[0], value);
            return tailNext(ip, sp, gas, ctx, dispatch);
        }

        fn tailTstore(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const nsp = sp - 2;
            const key = (sp - 1)[0];
            const recipient: evmz.AddressWord = .fromAddress(ctx.frame.msg.recipient);
            ctx.frame.host.setTransientStorage(recipient, key, nsp[0]) catch |err| {
                recordError(ctx, ip, nsp, gas, err);
                return .thrown;
            };
            return tailNext(ip, nsp, gas, ctx, dispatch);
        }

        fn tailMcopy(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const nsp = sp - 3;
            const dest_word = (sp - 1)[0];
            const source_word = (sp - 2)[0];
            const size_word = nsp[0];
            if (size_word == 0) return tailNext(ip, nsp, gas, ctx, dispatch);

            const dest = wordToUsizeOrOog(dest_word, ip, nsp, gas, ctx) orelse return .done;
            const source = wordToUsizeOrOog(source_word, ip, nsp, gas, ctx) orelse return .done;
            const size = wordToUsizeOrOog(size_word, ip, nsp, gas, ctx) orelse return .done;

            // Canonical MCOPY expands the source range before the destination.
            const source_gas = expandMemory(source, size, ip, nsp, gas, ctx) orelse return memoryFailureStatus(ctx);
            const dest_gas = expandMemory(dest, size, ip, nsp, source_gas, ctx) orelse return memoryFailureStatus(ctx);
            const copy_gas = copyWordGas(size, ip, nsp, dest_gas, ctx) orelse return .done;
            const final_gas = chargeGas(ip, nsp, dest_gas, ctx, copy_gas) orelse return .out_of_gas;

            ctx.frame.memory.copy(dest, source, size);
            return tailNext(ip, nsp, final_gas, ctx, dispatch);
        }

        fn tailExp(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const base = (sp - 1)[0];
            const exponent = (sp - 2)[0];
            const nsp = sp - 1;
            const byte_gas = spec.instruction.exp_byte_gas;
            const dynamic_gas = byte_gas * uint256.countSignificantBytesSize(exponent);
            const final_gas = chargeGas(ip, nsp - 1, gas, ctx, dynamic_gas) orelse return .out_of_gas;
            storeWord(&(nsp - 1)[0], @call(.always_inline, uint256.wrapExp, .{ base, exponent }));
            return tailNext(ip, nsp, final_gas, ctx, dispatch);
        }

        fn BinaryHandler(comptime op: BinaryOp) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const a = (sp - 1)[0];
                    const b = (sp - 2)[0];
                    const nsp = sp - 1;
                    const result: u256 = switch (op) {
                        .add => a +% b,
                        .mul => a *% b,
                        .sub => a -% b,
                        .lt => @intFromBool(a < b),
                        .gt => @intFromBool(a > b),
                        .slt => @intFromBool(@as(i256, @bitCast(a)) < @as(i256, @bitCast(b))),
                        .sgt => @intFromBool(@as(i256, @bitCast(a)) > @as(i256, @bitCast(b))),
                        .eq => @intFromBool(a == b),
                        .byte => if (a >= 32) 0 else (b >> ((31 - @as(u8, @intCast(a))) * 8)) & 0xff,
                        .bit_and => a & b,
                        .bit_or => a | b,
                        .bit_xor => a ^ b,
                        .div => @call(.always_inline, uint256.div, .{ a, b }),
                        .sdiv => @call(.always_inline, uint256.sdiv, .{ a, b }),
                        .mod => @call(.always_inline, uint256.mod, .{ a, b }),
                        .smod => @call(.always_inline, uint256.smod, .{ a, b }),
                        .sign_extend => blk: {
                            if (a >= 32) break :blk b;
                            const sign_bit: u8 = @as(u8, @intCast(a)) * 8 + 7;
                            const mask = std.math.shl(u256, 1, sign_bit) - 1;
                            break :blk if (((b >> sign_bit) & 1) != 0) b | ~mask else b & mask;
                        },
                    };
                    storeWord(&(nsp - 1)[0], result);
                    return tailNext(ip, nsp, gas, ctx, dispatch);
                }
            };
        }

        fn TernaryHandler(comptime op: TernaryOp) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const a = (sp - 1)[0];
                    const b = (sp - 2)[0];
                    const result_slot = sp - 3;
                    const result: u256 = switch (op) {
                        .add_mod => uint256.addMod(a, b, result_slot[0]),
                        .mul_mod => uint256.mulMod(a, b, result_slot[0]),
                    };
                    storeWord(&result_slot[0], result);
                    return tailNext(ip, sp - 2, gas, ctx, dispatch);
                }
            };
        }

        fn FrameValueHandler(comptime value: FrameValue) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
                    storeWord(&sp[0], switch (value) {
                        .address => ctx.frame.msg.recipient.toU256(),
                        .caller => ctx.frame.msg.sender.toU256(),
                        .call_value => ctx.frame.msg.value,
                        .calldata_size => @intCast(ctx.frame.msg.input_data.len),
                        .code_size => @intCast(ctx.frame.code.len),
                        .return_data_size => @intCast(ctx.frame.return_data.len),
                    });
                    return tailNext(ip, sp + 1, gas, ctx, dispatch);
                }
            };
        }

        fn ContextValueHandler(comptime value: ContextValue) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
                    const execution_context = ctx.frame.execution_context;
                    storeWord(&sp[0], switch (value) {
                        .origin => execution_context.transaction.origin.toU256(),
                        .gas_price => execution_context.transaction.gas_price,
                        .base_fee => execution_context.block.base_fee,
                        .coinbase => execution_context.block.coinbase.toU256(),
                        .timestamp => execution_context.block.timestamp,
                        .number => execution_context.block.number,
                        .slot_number => execution_context.block.slot_number,
                        .prev_randao => execution_context.block.difficulty_or_prev_randao,
                        .gas_limit => execution_context.block.gas_limit,
                        .chain_id => execution_context.chain.chain_id,
                        .blob_base_fee => execution_context.block.blob_base_fee,
                    });
                    return tailNext(ip, sp + 1, gas, ctx, dispatch);
                }
            };
        }

        fn HostValueHandler(comptime value: HostValue) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    if (comptime value == .self_balance) {
                        if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
                        const result = ctx.frame.host.getBalance(.fromAddress(ctx.frame.msg.recipient)) catch |err| {
                            recordError(ctx, ip, sp, gas, err);
                            return .thrown;
                        };
                        storeWord(&sp[0], result);
                        return tailNext(ip, sp + 1, gas, ctx, dispatch);
                    }

                    const slot = sp - 1;
                    const target_address: evmz.AddressWord = .fromU256(slot[0]);
                    ctx.frame.gas_left = gas;
                    const result = Environment.readAccountValue(ctx.frame, target_address, switch (value) {
                        .balance => .balance,
                        .code_size => .code_size,
                        .code_hash => .code_hash,
                        .self_balance => unreachable,
                    }) catch |err| {
                        recordError(ctx, ip, slot, ctx.frame.gas_left, err);
                        return .thrown;
                    };
                    storeWord(&slot[0], result orelse return ctx.finish(ip, slot, ctx.frame.gas_left, .done));
                    return tailNext(ip, sp, ctx.frame.gas_left, ctx, dispatch);
                }
            };
        }

        fn tailExtcodecopy(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const nsp = sp - 4;
            const target_address: evmz.AddressWord = .fromU256((sp - 1)[0]);
            const dest_offset_word = (sp - 2)[0];
            const source_offset_word = (sp - 3)[0];
            const size = wordToUsizeOrOog(nsp[0], ip, nsp, gas, ctx) orelse return .done;
            const dest_offset = memoryOffsetToUsizeOrOog(dest_offset_word, size, ip, nsp, gas, ctx) orelse return .done;

            ctx.frame.gas_left = gas;
            const access_ok = Environment.trackCodeAccountAccessGas(ctx.frame, target_address) catch |err| {
                recordError(ctx, ip, nsp, ctx.frame.gas_left, err);
                return .thrown;
            };
            if (!access_ok) return ctx.finish(ip, nsp, ctx.frame.gas_left, .done);

            const memory_gas = expandMemory(dest_offset, size, ip, nsp, ctx.frame.gas_left, ctx) orelse return memoryFailureStatus(ctx);
            const copy_gas = copyWordGas(size, ip, nsp, memory_gas, ctx) orelse return .done;
            const final_gas = chargeGas(ip, nsp, memory_gas, ctx, copy_gas) orelse return .out_of_gas;
            ctx.frame.traceAccountAccess(target_address) catch |err| {
                recordError(ctx, ip, nsp, final_gas, err);
                return .thrown;
            };

            const dest = ctx.frame.memory.writeSlice(dest_offset, size);
            const code = ctx.frame.host.getCode(target_address) catch |err| {
                recordError(ctx, ip, nsp, final_gas, err);
                return .thrown;
            };
            var copied: usize = 0;
            if (std.math.cast(usize, source_offset_word)) |source_offset| {
                if (source_offset < code.len) {
                    copied = @min(dest.len, code.len - source_offset);
                    @memcpy(dest[0..copied], code[source_offset..][0..copied]);
                }
            }
            if (copied < dest.len) @memset(dest[copied..], 0);
            return tailNext(ip, nsp, final_gas, ctx, dispatch);
        }

        fn tailBlockhash(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const slot = sp - 1;
            const execution_context = ctx.frame.execution_context;
            const current_number: u256 = execution_context.block.number;
            const oldest_hashable = if (current_number > 256) current_number - 256 else 0;
            storeWord(&slot[0], if (slot[0] < current_number and slot[0] >= oldest_hashable)
                ctx.frame.host.getBlockHash(slot[0]) catch |err| {
                    recordError(ctx, ip, sp, gas, err);
                    return .thrown;
                }
            else
                0);
            return tailNext(ip, sp, gas, ctx, dispatch);
        }

        fn tailBlobhash(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const slot = sp - 1;
            const execution_context = ctx.frame.execution_context;
            const index = std.math.cast(usize, slot[0]);
            storeWord(&slot[0], if (index) |i|
                if (i < execution_context.transaction.blob_hashes.len) execution_context.transaction.blob_hashes[i] else 0
            else
                0);
            return tailNext(ip, sp, gas, ctx, dispatch);
        }

        fn ExtendedStackHandler(comptime opcode: Opcode) type {
            comptime std.debug.assert(opcode == .DUPN or opcode == .SWAPN or opcode == .EXCHANGE);
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    if (comptime opcode == .EXCHANGE) {
                        const n, const m = immediate.decodeExchangeImmediate(ip[0]) orelse
                            return halt(ctx, ip, sp, gas, .invalid_opcode);
                        if (!ctx.hasStack(sp, @max(n, m) + 1)) return halt(ctx, ip, sp, gas, .stack_underflow);
                        const top = sp - 1;
                        const tmp = (top - n)[0];
                        (top - n)[0] = (top - m)[0];
                        (top - m)[0] = tmp;
                        return tailNext(ip + 1, sp, gas, ctx, dispatch);
                    }

                    const depth = immediate.decodeDepthImmediate(ip[0]) orelse
                        return halt(ctx, ip, sp, gas, .invalid_opcode);
                    if (comptime opcode == .DUPN) {
                        if (!ctx.hasStack(sp, depth)) return halt(ctx, ip, sp, gas, .stack_underflow);
                        if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
                        sp[0] = (sp - depth)[0];
                        return tailNext(ip + 1, sp + 1, gas, ctx, dispatch);
                    }

                    if (!ctx.hasStack(sp, depth + 1)) return halt(ctx, ip, sp, gas, .stack_underflow);
                    const top = sp - 1;
                    const target = top - depth;
                    const tmp = target[0];
                    target[0] = top[0];
                    top[0] = tmp;
                    return tailNext(ip + 1, sp, gas, ctx, dispatch);
                }
            };
        }

        fn SystemHandler(comptime opcode: Opcode) type {
            comptime std.debug.assert(opcode == .CREATE or opcode == .CALL or opcode == .CALLCODE or
                opcode == .DELEGATECALL or opcode == .CREATE2 or opcode == .STATICCALL or
                opcode == .SELFDESTRUCT);
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    ctx.spill(ip, sp, gas);
                    (switch (opcode) {
                        .CREATE => System.create(ctx.frame),
                        .CALL, .CALLCODE, .DELEGATECALL, .STATICCALL => System.callByOp(ctx.frame, opcode),
                        .CREATE2 => System.create2(ctx.frame),
                        .SELFDESTRUCT => System.selfdestruct(ctx.frame),
                        else => unreachable,
                    }) catch |err| {
                        ctx.err = err;
                        return .thrown;
                    };
                    ctx.refreshStackBase();
                    if (!ctx.frame.isRunning()) {
                        return ctx.finish(ctx.code_base + ctx.frame.pc, ctx.reloadSp(), ctx.frame.gas_left, .done);
                    }
                    // A suspended or halted frame leaves this activation, so
                    // only a continuing one needs its memory view again.
                    ctx.refreshMemory();
                    return tailNext(ctx.code_base + ctx.frame.pc, ctx.reloadSp(), ctx.frame.gas_left, ctx, dispatch);
                }
            };
        }

        fn CopyHandler(comptime source_kind: CopySource) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const nsp = sp - 3;
                    const dest_offset_word = (sp - 1)[0];
                    const source_offset_word = (sp - 2)[0];
                    const size_word = nsp[0];
                    const size = wordToUsizeOrOog(size_word, ip, nsp, gas, ctx) orelse return .done;
                    const dest_offset = memoryOffsetToUsizeOrOog(dest_offset_word, size, ip, nsp, gas, ctx) orelse return .done;
                    const memory_gas = expandMemory(dest_offset, size, ip, nsp, gas, ctx) orelse return memoryFailureStatus(ctx);
                    const copy_gas = copyWordGas(size, ip, nsp, memory_gas, ctx) orelse return .done;
                    const final_gas = chargeGas(ip, nsp, memory_gas, ctx, copy_gas) orelse return .out_of_gas;

                    switch (source_kind) {
                        .calldata => ctx.frame.memory.writePaddedBytes(
                            dest_offset,
                            size,
                            sourceFromOffset(ctx.frame.msg.input_data, source_offset_word),
                        ),
                        .code => ctx.frame.memory.writePaddedBytes(
                            dest_offset,
                            size,
                            sourceFromOffset(ctx.frame.code, source_offset_word),
                        ),
                        .return_data => {
                            const source_offset = std.math.cast(usize, source_offset_word) orelse
                                return halt(ctx, ip, nsp, final_gas, .return_data_out_of_bounds);
                            if (source_offset > ctx.frame.return_data.len or size > ctx.frame.return_data.len - source_offset) {
                                return halt(ctx, ip, nsp, final_gas, .return_data_out_of_bounds);
                            }
                            ctx.frame.memory.writeBytes(
                                dest_offset,
                                ctx.frame.return_data[source_offset .. source_offset + size],
                            );
                        },
                    }
                    return tailNext(ip, nsp, final_gas, ctx, dispatch);
                }
            };
        }

        fn TerminalHandler(comptime terminal_status: TerminalStatus) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    _ = dispatch;
                    const nsp = sp - 2;
                    const offset_word = (sp - 1)[0];
                    const size_word = nsp[0];
                    const size = wordToUsizeOrOog(size_word, ip, nsp, gas, ctx) orelse return .done;
                    const offset = memoryOffsetToUsizeOrOog(offset_word, size, ip, nsp, gas, ctx) orelse return .done;
                    const final_gas = expandMemory(offset, size, ip, nsp, gas, ctx) orelse return memoryFailureStatus(ctx);
                    ctx.frame.setOutputRange(offset, size);
                    ctx.frame.halt(switch (terminal_status) {
                        .success => .returned,
                        .revert => .revert,
                    });
                    return ctx.finish(ip, nsp, final_gas, .done);
                }
            };
        }

        fn LogHandler(comptime topic_count: usize) type {
            if (topic_count > 4) @compileError("LOG supports at most four topics");
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    // Canonical logging pops offset/size before dynamic gas, then
                    // topics only after memory and data gas have succeeded.
                    const args_sp = sp - 2;
                    const offset_word = (sp - 1)[0];
                    const size_word = args_sp[0];
                    const size = wordToUsizeOrOog(size_word, ip, args_sp, gas, ctx) orelse return .done;
                    const offset = memoryOffsetToUsizeOrOog(offset_word, size, ip, args_sp, gas, ctx) orelse return .done;
                    const memory_gas = expandMemory(offset, size, ip, args_sp, gas, ctx) orelse return memoryFailureStatus(ctx);
                    const data_gas = logDataGas(size, ip, args_sp, memory_gas, ctx) orelse return .done;
                    const final_gas = chargeGas(ip, args_sp, memory_gas, ctx, data_gas) orelse return .out_of_gas;

                    var topics: [topic_count]u256 = undefined;
                    inline for (0..topic_count) |index| {
                        topics[index] = (args_sp - 1 - index)[0];
                    }
                    const nsp = args_sp - topic_count;
                    ctx.frame.gas_left = final_gas;
                    ctx.frame.host.emitLog(.{
                        .address = ctx.frame.msg.recipient,
                        .topics = topics[0..],
                        .data = ctx.mem()[offset..][0..size],
                    }) catch |err| {
                        ctx.spill(ip, nsp, ctx.frame.gas_left);
                        ctx.err = err;
                        return .thrown;
                    };
                    return tailNext(ip, nsp, ctx.frame.gas_left, ctx, dispatch);
                }
            };
        }

        fn UnaryHandler(comptime op: UnaryOp) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const slot = sp - 1;
                    const result: u256 = switch (op) {
                        .iszero => @intFromBool(slot[0] == 0),
                        .bit_not => ~slot[0],
                        .count_leading_zeros => @clz(slot[0]),
                    };
                    storeWord(&slot[0], result);
                    return tailNext(ip, sp, gas, ctx, dispatch);
                }
            };
        }

        fn tailPop(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            return tailNext(ip, sp - 1, gas, ctx, dispatch);
        }

        fn tailPush0(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
            sp[0] = 0;
            return tailNext(ip, sp + 1, gas, ctx, dispatch);
        }

        fn PushHandler(comptime opcode: Opcode) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
                    const immediate_len: usize = @backingInt(opcode) - @backingInt(Opcode.PUSH0);
                    // `code_base` carries Bytecode.zero_padding_len (33) trailing zero
                    // bytes, so a full-width big-endian load is always in bounds and
                    // preserves truncated-push zero-fill semantics.
                    const immediate_bytes: *const [immediate_len]u8 = @ptrCast(ip);
                    storeWord(&sp[0], evmz.uint256.fromBytes(immediate_bytes));
                    return tailNext(ip + immediate_len, sp + 1, gas, ctx, dispatch);
                }
            };
        }

        fn DupHandler(comptime opcode: Opcode) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const depth = @backingInt(opcode) - @backingInt(Opcode.DUP1) + 1;
                    if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
                    sp[0] = (sp - depth)[0];
                    return tailNext(ip, sp + 1, gas, ctx, dispatch);
                }
            };
        }

        fn SwapHandler(comptime opcode: Opcode) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const depth = @backingInt(opcode) - @backingInt(Opcode.SWAP1) + 1;
                    const top = sp - 1;
                    const target = top - depth;
                    const tmp = target[0];
                    target[0] = top[0];
                    top[0] = tmp;
                    return tailNext(ip, sp, gas, ctx, dispatch);
                }
            };
        }

        fn ShiftHandler(comptime op: ShiftOp) type {
            return struct {
                fn run(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
                    const shift = (sp - 1)[0];
                    const value = (sp - 2)[0];
                    const nsp = sp - 1;
                    const result: u256 = switch (op) {
                        .left => if (shift > std.math.maxInt(u8)) 0 else uint256.shl(value, @as(u8, @intCast(shift))),
                        .right => if (shift > std.math.maxInt(u8)) 0 else value >> @as(u8, @intCast(shift)),
                        .arithmetic => arithmeticShiftRight(value, shift),
                    };
                    storeWord(&(nsp - 1)[0], result);
                    return tailNext(ip, nsp, gas, ctx, dispatch);
                }
            };
        }

        inline fn arithmeticShiftRight(value: u256, shift: u256) u256 {
            const signed: i256 = @bitCast(value);
            if (shift >= std.math.maxInt(u8)) {
                return if (signed < 0) std.math.maxInt(u256) else 0;
            }
            return @bitCast(signed >> @as(u8, @intCast(shift)));
        }

        fn tailJump(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const nsp = sp - 1;
            const target = std.math.cast(usize, nsp[0]) orelse return halt(ctx, ip, nsp, gas, .invalid_jump);
            if (!ctx.isValidJumpTarget(target)) return halt(ctx, ip, nsp, gas, .invalid_jump);
            return tailJumpTo(target, nsp, gas, ctx, dispatch);
        }

        fn tailJumpi(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const nsp = sp - 2;
            if (nsp[0] == 0) return tailNext(ip, nsp, gas, ctx, dispatch);
            const target = std.math.cast(usize, (nsp + 1)[0]) orelse return halt(ctx, ip, nsp, gas, .invalid_jump);
            if (!ctx.isValidJumpTarget(target)) return halt(ctx, ip, nsp, gas, .invalid_jump);
            return tailJumpTo(target, nsp, gas, ctx, dispatch);
        }

        /// Continue at a validated jump target. The byte there is JUMPDEST, so
        /// its handler is known without a table load: chained untraced
        /// dispatch enters it directly. Traced dispatch must route through
        /// its own table, and step dispatch must return at the boundary.
        inline fn tailJumpTo(target: usize, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) TailStatus {
            const ip = ctx.code_base + target;
            if (comptime traced or continuation != .chain) return tailNext(ip, sp, gas, ctx, dispatch);
            const jumpdest = comptime table.entries[@backingInt(Opcode.JUMPDEST)];
            return @call(.always_tail, jumpdest, .{ ip + 1, sp, gas, ctx, dispatch });
        }

        fn tailPc(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
            storeWord(&sp[0], ctx.pcOf(ip) - 1);
            return tailNext(ip, sp + 1, gas, ctx, dispatch);
        }

        fn tailMsize(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
            storeWord(&sp[0], ctx.mem_len);
            return tailNext(ip, sp + 1, gas, ctx, dispatch);
        }

        fn tailGas(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            if (sp == ctx.stack_limit) return halt(ctx, ip, sp, gas, .stack_overflow);
            storeWord(&sp[0], @intCast(gas));
            return tailNext(ip, sp + 1, gas, ctx, dispatch);
        }

        fn tailJumpdest(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            return tailNext(ip, sp, gas, ctx, dispatch);
        }

        fn tailCalldataLoad(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const offset_word = (sp - 1)[0];
            var buffer: [32]u8 = @splat(0);
            if (std.math.cast(usize, offset_word)) |offset| {
                const input = ctx.frame.msg.input_data;
                if (input.len >= 32 and offset <= input.len - 32) {
                    // A whole word of calldata needs no zero-padded copy.
                    storeWordFromBytes(&(sp - 1)[0], input[offset..][0..32]);
                    return tailNext(ip, sp, gas, ctx, dispatch);
                }
                if (offset < input.len) {
                    const source = input[offset..];
                    const available = @min(buffer.len, source.len);
                    @memcpy(buffer[0..available], source[0..available]);
                }
            }
            storeWord(&(sp - 1)[0], evmz.uint256.fromBytes32(&buffer));
            return tailNext(ip, sp, gas, ctx, dispatch);
        }

        fn tailMload(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const offset = wordToUsizeOrOog((sp - 1)[0], ip, sp, gas, ctx) orelse return .done;
            const memory_len = ctx.mem_len;
            if (memory_len < 32 or offset > memory_len - 32)
                return @call(.always_tail, tailMloadGrow, .{ ip, sp, gas, ctx, dispatch });
            loadMemoryWord(ctx.mem(), offset, &(sp - 1)[0]);
            return tailNext(ip, sp, gas, ctx, dispatch);
        }

        fn tailMloadGrow(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            @branchHint(.cold);
            // The body validated the offset and admission already charged static gas.
            const offset: usize = @truncate((sp - 1)[0]);
            const mem_gas = expandMemory(offset, 32, ip, sp, gas, ctx) orelse return memoryFailureStatus(ctx);
            return @call(.always_tail, tailMload, .{ ip, sp, mem_gas, ctx, dispatch });
        }

        fn tailMstore(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const offset = wordToUsizeOrOog((sp - 1)[0], ip, sp, gas, ctx) orelse return .done;
            const memory_len = ctx.mem_len;
            if (memory_len < 32 or offset > memory_len - 32)
                return @call(.always_tail, tailMstoreGrow, .{ ip, sp, gas, ctx, dispatch });
            const nsp = sp - 2;
            storeMemoryWord(ctx.mem(), offset, &nsp[0]);
            return tailNext(ip, nsp, gas, ctx, dispatch);
        }

        fn tailMstoreGrow(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            @branchHint(.cold);
            // The body validated the offset and admission already charged static gas.
            const offset: usize = @truncate((sp - 1)[0]);
            const mem_gas = expandMemory(offset, 32, ip, sp, gas, ctx) orelse return memoryFailureStatus(ctx);
            return @call(.always_tail, tailMstore, .{ ip, sp, mem_gas, ctx, dispatch });
        }

        fn tailMstore8(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const offset = wordToUsizeOrOog((sp - 1)[0], ip, sp, gas, ctx) orelse return .done;
            const mem_gas = expandMemory(offset, 1, ip, sp, gas, ctx) orelse return memoryFailureStatus(ctx);
            const nsp = sp - 2;
            ctx.mem()[offset] = @truncate(nsp[0]);
            return tailNext(ip, nsp, mem_gas, ctx, dispatch);
        }

        fn tailKeccak256(ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context, dispatch: *const DispatchTable) callconv(handler_cc) TailStatus {
            const offset_word = (sp - 1)[0];
            const size_word = (sp - 2)[0];
            const size = wordToUsizeOrOog(size_word, ip, sp, gas, ctx) orelse return .done;
            const offset = memoryOffsetToUsizeOrOog(offset_word, size, ip, sp, gas, ctx) orelse return .done;
            const mem_gas = expandMemory(offset, size, ip, sp, gas, ctx) orelse return memoryFailureStatus(ctx);
            const word_gas = keccakWordGas(size, ip, sp, mem_gas, ctx) orelse return .done;
            const final_gas = chargeGas(ip, sp, mem_gas, ctx, word_gas) orelse return .out_of_gas;
            const input = ctx.mem()[offset..][0..size];
            var result: [32]u8 align(8) = undefined;
            if (input.len == 0)
                result = evmz.crypto.keccak256_empty
            else
                evmz.crypto.keccak256Into(input, &result);
            const nsp = sp - 1;
            if (comptime @import("builtin").cpu.arch == .x86_64) {
                // The provider picks the widths the digest is written with, so
                // it is read back as limbs, which forward from limb-sized or
                // wider stores. Only the stack word leaves as one store.
                storeWord(&(nsp - 1)[0], evmz.uint256.fromBytes32(&result));
            } else {
                evmz.uint256.readAlignedBytes32Into(&result, &(nsp - 1)[0]);
            }
            return tailNext(ip, nsp, final_gas, ctx, dispatch);
        }

        inline fn wordToUsizeOrOog(value: u256, ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context) ?usize {
            return std.math.cast(usize, value) orelse {
                _ = halt(ctx, ip, sp, gas, .out_of_gas);
                return null;
            };
        }

        inline fn memoryOffsetToUsizeOrOog(offset: u256, byte_size: usize, ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context) ?usize {
            if (byte_size == 0) return 0;
            return wordToUsizeOrOog(offset, ip, sp, gas, ctx);
        }

        inline fn memoryFailureStatus(ctx: *const Context) TailStatus {
            if (ctx.err != null) return .thrown;
            return if (ctx.frame.isRunning()) .out_of_gas else .done;
        }

        inline fn expandMemory(offset: usize, byte_size: usize, ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context) ?i64 {
            if (byte_size == 0) return gas;
            const end = std.math.add(usize, offset, byte_size) catch {
                _ = halt(ctx, ip, sp, gas, .out_of_gas);
                return null;
            };
            if (end <= ctx.mem_len) return gas;
            const expansion = Memory.planExpansionFrom(ctx.mem_len, ctx.mem_cost, offset, byte_size) orelse {
                _ = halt(ctx, ip, sp, gas, .out_of_gas);
                return null;
            };
            const next_gas = chargeGas(ip, sp, gas, ctx, expansion.cost) orelse return null;
            ctx.frame.memory.applyExpansion(expansion) catch |err| switch (err) {
                error.OutOfMemory => {
                    recordError(ctx, ip, sp, next_gas, err);
                    return null;
                },
            };
            const items = ctx.frame.memory.bytes.items;
            ctx.mem_ptr = items.ptr;
            ctx.mem_len = items.len;
            ctx.mem_cost += expansion.cost;
            return next_gas;
        }

        /// Largest byte size whose per-word and per-byte gas below stays in
        /// `i64` with plain arithmetic: `size + 31` fits, and `8 * size` fits.
        /// Anything above it cannot be paid for, so it halts out of gas the
        /// same way the checked arithmetic did. It is a `u64` so the cutoff,
        /// and with it every gas result, is the same on every target; a
        /// 32-bit `usize` never reaches it.
        const max_word_gas_size: u64 = @divFloor(std.math.maxInt(i64), 8) - 31;

        inline fn sizeGas(comptime per_word: i64, comptime per_byte: i64, size: usize, ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context) ?i64 {
            if (size > max_word_gas_size) {
                @branchHint(.unlikely);
                _ = halt(ctx, ip, sp, gas, .out_of_gas);
                return null;
            }
            const words: i64 = @intCast((@as(u64, size) + 31) / 32);
            return per_word * words + per_byte * @as(i64, @intCast(size));
        }

        inline fn keccakWordGas(size: usize, ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context) ?i64 {
            return sizeGas(6, 0, size, ip, sp, gas, ctx);
        }

        inline fn copyWordGas(size: usize, ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context) ?i64 {
            return sizeGas(3, 0, size, ip, sp, gas, ctx);
        }

        inline fn logDataGas(size: usize, ip: [*]const u8, sp: [*]u256, gas: i64, ctx: *Context) ?i64 {
            return sizeGas(0, 8, size, ip, sp, gas, ctx);
        }

        inline fn sourceFromOffset(source: []const u8, offset_word: u256) []const u8 {
            const offset = std.math.cast(usize, offset_word) orelse return &.{};
            if (offset >= source.len) return &.{};
            return source[offset..];
        }

        fn stackPrefixLen(comptime opcode_byte: u8, before_len: usize) usize {
            const entry = comptime spec.instruction.entry(opcode_byte);
            if (!entry.defined() or before_len < entry.info.stack_in) return 0;

            if (opcode_byte >= @backingInt(Opcode.DUP1) and
                opcode_byte <= @backingInt(Opcode.DUP16))
            {
                return before_len;
            }

            // These instructions encode their affected suffix in an
            // immediate byte. Fall back to a full post-stack until
            // prepared-code metadata exposes that depth.
            if (opcode_byte == @backingInt(Opcode.DUPN) or
                opcode_byte == @backingInt(Opcode.SWAPN) or
                opcode_byte == @backingInt(Opcode.EXCHANGE))
            {
                return 0;
            }
            return before_len - entry.info.stack_in;
        }
    };
}

fn tapeStepOutcome(state: *const Interpreter.FrameState) trace.TraceStepOutcome {
    return switch (state.*) {
        .running, .suspended => .success,
        .halted => |reason| switch (reason) {
            .stop, .returned, .selfdestruct => .success,
            .revert => .revert,
            .out_of_gas => .out_of_gas,
            .invalid_opcode,
            .stack_underflow,
            .stack_overflow,
            .invalid_jump,
            .write_protection,
            .return_data_out_of_bounds,
            => .invalid,
        },
    };
}

fn builtinMemoryWritePlan(opcode_byte: u8, stack: []const u256) ?trace.tape.MemoryWritePlan {
    const op = std.enums.fromInt(Opcode, opcode_byte) orelse return null;
    return switch (op) {
        .MSTORE => memoryRangeFromStack(stack, 1, null, 32),
        .MSTORE8 => memoryRangeFromStack(stack, 1, null, 1),
        .CALLDATACOPY, .CODECOPY, .RETURNDATACOPY, .MCOPY => memoryRangeFromStack(stack, 1, 3, null),
        .EXTCODECOPY => memoryRangeFromStack(stack, 2, 4, null),
        .CALL, .CALLCODE => memoryRangeFromStack(stack, 6, 7, null),
        .DELEGATECALL, .STATICCALL => memoryRangeFromStack(stack, 5, 6, null),
        else => null,
    };
}

fn memoryRangeFromStack(
    stack: []const u256,
    offset_depth: usize,
    size_depth: ?usize,
    fixed_size: ?usize,
) ?trace.tape.MemoryWritePlan {
    const required = @max(offset_depth, size_depth orelse 0);
    if (required == 0 or stack.len < required) return null;
    const offset = std.math.cast(usize, stack[stack.len - offset_depth]) orelse return null;
    const size = fixed_size orelse std.math.cast(usize, stack[stack.len - size_depth.?]) orelse return null;
    if (size == 0) return null;
    _ = std.math.add(usize, offset, size) catch return null;
    return .{ .offset = offset, .size = size };
}

test "captured memory plans use each opcode's destination operands" {
    try std.testing.expectEqual(
        trace.tape.MemoryWritePlan{ .offset = 3, .size = 5 },
        builtinMemoryWritePlan(@backingInt(Opcode.CALLDATACOPY), &.{ 5, 11, 3 }).?,
    );
    try std.testing.expectEqual(
        trace.tape.MemoryWritePlan{ .offset = 7, .size = 9 },
        builtinMemoryWritePlan(@backingInt(Opcode.EXTCODECOPY), &.{ 9, 11, 7, 13 }).?,
    );
    try std.testing.expectEqual(
        trace.tape.MemoryWritePlan{ .offset = 17, .size = 19 },
        builtinMemoryWritePlan(@backingInt(Opcode.CALL), &.{ 19, 17, 0, 0, 0, 0x1234, 100_000 }).?,
    );
    try std.testing.expectEqual(
        trace.tape.MemoryWritePlan{ .offset = 23, .size = 29 },
        builtinMemoryWritePlan(@backingInt(Opcode.STATICCALL), &.{ 29, 23, 0, 0, 0x1234, 100_000 }).?,
    );
    try std.testing.expect(builtinMemoryWritePlan(@backingInt(Opcode.MLOAD), &.{0}) == null);
}

test {
    _ = @import("./tail_dispatch_test.zig");
}
