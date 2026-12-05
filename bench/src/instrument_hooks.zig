//! Bindings to CodSpeed's `instrument-hooks` C library (`vendor/instrument-hooks`).
//!
//! The library talks to the `codspeed` runner over IPC: it starts and stops the measurement
//! window and reports which benchmark ran. Outside the runner every call is a cheap no-op and
//! `isInstrumented` is false.

pub const Handle = opaque {};

extern fn instrument_hooks_init() ?*Handle;
extern fn instrument_hooks_deinit(hooks: *Handle) void;
extern fn instrument_hooks_is_instrumented(hooks: *Handle) bool;
extern fn instrument_hooks_start_benchmark(hooks: *Handle) u8;
extern fn instrument_hooks_stop_benchmark(hooks: *Handle) u8;
extern fn instrument_hooks_set_executed_benchmark(hooks: *Handle, pid: i32, uri: [*:0]const u8) u8;
extern fn instrument_hooks_set_integration(hooks: *Handle, name: [*:0]const u8, version: [*:0]const u8) u8;
extern fn getpid() i32;

pub const Hooks = struct {
    handle: *Handle,

    pub fn init() !Hooks {
        return .{ .handle = instrument_hooks_init() orelse return error.InstrumentHooksInit };
    }

    pub fn deinit(hooks: Hooks) void {
        instrument_hooks_deinit(hooks.handle);
    }

    pub fn isInstrumented(hooks: Hooks) bool {
        return instrument_hooks_is_instrumented(hooks.handle);
    }

    pub fn setIntegration(hooks: Hooks, name: [*:0]const u8, version: [*:0]const u8) !void {
        if (instrument_hooks_set_integration(hooks.handle, name, version) != 0) {
            return error.InstrumentHooksSetIntegration;
        }
    }

    /// Opens the measurement window. In CPU simulation every instruction until `stop` counts.
    pub fn start(hooks: Hooks) !void {
        if (instrument_hooks_start_benchmark(hooks.handle) != 0) return error.InstrumentHooksStart;
    }

    pub fn stop(hooks: Hooks) !void {
        if (instrument_hooks_stop_benchmark(hooks.handle) != 0) return error.InstrumentHooksStop;
    }

    /// `uri` is `{repository-relative file}::{benchmark name}`, CodSpeed's benchmark identity.
    pub fn setExecutedBenchmark(hooks: Hooks, uri: [*:0]const u8) !void {
        if (instrument_hooks_set_executed_benchmark(hooks.handle, getpid(), uri) != 0) {
            return error.InstrumentHooksSetExecutedBenchmark;
        }
    }
};
