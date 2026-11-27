//! A package consumer that sets `.core = false` and imports every module that
//! configuration exports.

const std = @import("std");

test {
    std.testing.refAllDecls(@import("rlp"));
    std.testing.refAllDecls(@import("mpt"));
    std.testing.refAllDecls(@import("ssz"));
}
