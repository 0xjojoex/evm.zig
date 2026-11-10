//! Explicit state-capable native-contract extension.
//!
//! Experimental: the protocol below (`Call`, `ChildRequest`, `Ledger`, `Step`,
//! `None`) may change in any release.
//!
//! Ethereum precompiles are terminal call targets and never receive this
//! capability. A specification opts addresses into this separate domain by
//! naming a native type `N`, which declares:
//!
//! - `pub fn active(Address) bool`, the compile-time address set;
//! - `pub fn execute(self: *N, ctx: anytype, call: Call) !Step`, one entry;
//! - optionally `pub fn warm(Address) bool`, asked only for active addresses.
//!   Absent or true, the address is always warm for access accounting. False,
//!   it joins the transaction access list like any account: cold on first
//!   touch, then warm, and a reverted scope makes it cold again.
//!
//! The embedding supplies the `*N` instance, so `N`'s fields carry its state.
//! It must outlive the executor binding or its next reset. `ctx` is the
//! executor's `NativeContext`: journaled state, logs and balances, entry-scoped.
//!
//! A native activation is a suspendable frame. Each entry returns a `Step`: done,
//! or one child call that the executor runs, prices and settles into the ledger
//! before entering the native again. The native never holds the EVM while a child
//! runs, so `ctx` has no call.

const std = @import("std");

const Address = @import("../address.zig").Address;
const Host = @import("../Host.zig");
const execution = @import("../execution.zig");
const accounting = @import("accounting.zig");

/// Default address set for specifications without native code.
pub const None = struct {
    pub fn active(_: Address) bool {
        return false;
    }
};

/// Whether `address` is an active native address of `N` that skips the access
/// list: `N.warm`, or true when `N` does not declare it.
pub inline fn alwaysWarm(comptime N: type, address: Address) bool {
    if (!N.active(address)) return false;
    return if (@hasDecl(N, "warm")) N.warm(address) else true;
}

/// Gas accounting for one activation. The executor owns it, settles children
/// into it and normalizes it once when the activation ends.
pub const Ledger = struct {
    gas_left: i64,
    /// Discarded unless the activation succeeds.
    gas_refund: i64 = 0,
    gas_reservoir: i64,
    state_gas_spent: i64 = 0,
    state_gas_from_gas_left: i64 = 0,
    /// Terminal: the activation ends out of gas whatever the entry returns.
    out_of_gas: bool = false,
    /// False inside an EIP-8141 frame; see `accounting.trackStateGas`.
    state_gas_spills: bool = true,

    pub fn init(message: *const Host.Message, state_gas_spills: bool) Ledger {
        return .{
            .gas_left = message.gas,
            .gas_reservoir = message.gas_reservoir,
            .state_gas_spills = state_gas_spills,
        };
    }

    pub fn stateGasSpills(self: *const Ledger) bool {
        return self.state_gas_spills;
    }

    /// Charge native work using an adapter-selected price. False is terminal.
    pub fn trackGas(self: *Ledger, gas: i64) bool {
        std.debug.assert(!self.out_of_gas);
        if (gas > self.gas_left) {
            self.out_of_gas = true;
            self.gas_left = 0;
            return false;
        }
        self.gas_left -= gas;
        return true;
    }

    pub const trackStateGas = accounting.trackStateGas;
    pub const refillStateGas = accounting.refillStateGas;
};

pub const Step = union(enum) {
    /// End the activation. Invalid and out-of-gas discard output.
    done: Done,
    /// Suspend until the executor has run and settled this child.
    call: ChildRequest,
};

pub const Done = struct {
    status: execution.Status = .success,
    /// Nonempty output must be allocated from `Call.allocator`.
    output_data: []u8 = &.{},
};

/// One CALL-family child. The executor derives depth and staticness, forwards
/// `gas` through `CallSpec.childGas` and adds the value stipend exactly as the
/// CALL opcode does. Access, value and tariff charges stay with the native.
pub const ChildRequest = struct {
    kind: Kind,
    recipient: Address,
    code_address: Address,
    sender: Address,
    value: u256 = 0,
    /// Borrowed until the child returns; allocate from `Call.allocator`.
    input_data: []const u8 = &.{},
    gas: i64,
    /// Returned unchanged in `Call.continuation` on the next entry.
    continuation: ?*anyopaque = null,

    /// CREATE is not a call: it would need address derivation, salt and
    /// creation pricing, so a native that creates gets its own step.
    pub const Kind = enum {
        call,
        staticcall,
        delegatecall,
        callcode,

        pub fn callKind(self: Kind) Host.CallKind {
            return switch (self) {
                .call => .call,
                .staticcall => .staticcall,
                .delegatecall => .delegatecall,
                .callcode => .callcode,
            };
        }
    };
};

/// One entry into a native activation.
pub const Call = struct {
    /// Activation-scoped: valid until the activation ends.
    allocator: std.mem.Allocator,
    message: *const Host.Message,
    ledger: *Ledger,
    /// Null on the first entry, then the settled result of the previous child.
    /// Its output lives in `allocator`, valid until the activation ends.
    child: ?*const Host.Result = null,
    continuation: ?*anyopaque = null,
};
