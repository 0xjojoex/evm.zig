const std = @import("std");
const evmz = @import("evmz");

const transaction = evmz.transaction;
const transaction_envelope = evmz.transaction.envelope;
const rlp = evmz.rlp;
const ValidationError = evmz.eth.transaction_validation.ValidationError;

pub fn eestExceptionName(error_value: ValidationError) []const u8 {
    return switch (error_value) {
        .intrinsic_gas_too_low => "TransactionException.INTRINSIC_GAS_TOO_LOW",
        .intrinsic_gas_below_floor_gas_cost => "TransactionException.INTRINSIC_GAS_BELOW_FLOOR_GAS_COST",
        .insufficient_account_funds => "TransactionException.INSUFFICIENT_ACCOUNT_FUNDS",
        .insufficient_max_fee_per_gas => "TransactionException.INSUFFICIENT_MAX_FEE_PER_GAS",
        .priority_greater_than_max_fee_per_gas => "TransactionException.PRIORITY_GREATER_THAN_MAX_FEE_PER_GAS",
        .insufficient_max_fee_per_blob_gas => "TransactionException.INSUFFICIENT_MAX_FEE_PER_BLOB_GAS",
        .gas_limit_exceeds_maximum => "TransactionException.GAS_LIMIT_EXCEEDS_MAXIMUM",
        .gas_allowance_exceeded => "TransactionException.GAS_ALLOWANCE_EXCEEDED",
        .nonce_is_max => "TransactionException.NONCE_IS_MAX",
        .nonce_too_low => "TransactionException.NONCE_MISMATCH_TOO_LOW",
        .nonce_too_high => "TransactionException.NONCE_MISMATCH_TOO_HIGH",
        .type_1_tx_pre_fork => "TransactionException.TYPE_1_TX_PRE_FORK",
        .type_2_tx_pre_fork => "TransactionException.TYPE_2_TX_PRE_FORK",
        .type_3_tx_pre_fork => "TransactionException.TYPE_3_TX_PRE_FORK",
        .type_4_tx_pre_fork => "TransactionException.TYPE_4_TX_PRE_FORK",
        .type_3_tx_contract_creation => "TransactionException.TYPE_3_TX_CONTRACT_CREATION",
        .type_3_tx_zero_blobs => "TransactionException.TYPE_3_TX_ZERO_BLOBS",
        .type_3_tx_blob_count_exceeded => "TransactionException.TYPE_3_TX_BLOB_COUNT_EXCEEDED",
        .type_3_tx_max_blob_gas_allowance_exceeded => "TransactionException.TYPE_3_TX_MAX_BLOB_GAS_ALLOWANCE_EXCEEDED",
        .type_3_tx_invalid_blob_versioned_hash => "TransactionException.TYPE_3_TX_INVALID_BLOB_VERSIONED_HASH",
        .initcode_size_exceeded => "TransactionException.INITCODE_SIZE_EXCEEDED",
        .sender_not_eoa => "TransactionException.SENDER_NOT_EOA",
        .type_4_empty_authorization_list => "TransactionException.TYPE_4_EMPTY_AUTHORIZATION_LIST",
        .type_4_tx_contract_creation => "TransactionException.TYPE_4_TX_CONTRACT_CREATION",
        .invalid_chain_id => "TransactionException.INVALID_CHAINID",
        // EEST has no TYPE_6_TX_PRE_FORK (tests-bogota-devnet@v2.0.0).
        .type_6_tx_pre_fork => "TransactionException.TYPE_NOT_SUPPORTED",
        .type_6_invalid_frame_format => "TransactionException.TYPE_6_INVALID_FRAME_FORMAT",
        .type_6_invalid_signature => "TransactionException.TYPE_6_INVALID_SIGNATURE",
        .type_6_invalid_frame_execution => "TransactionException.TYPE_6_INVALID_FRAME_EXECUTION",
    };
}

pub fn validationErrorMatchesEest(error_value: ValidationError, expected: []const u8) bool {
    return exceptionNameMatches(eestExceptionName(error_value), expected);
}

pub fn rawEestExceptionName(error_value: transaction_envelope.RawValidationError) []const u8 {
    return switch (error_value) {
        .unsupported_transaction_type => "TransactionException.UNSUPPORTED_TRANSACTION_TYPE",
        .nonce_overflow => "TransactionException.NONCE_OVERFLOW",
        .type_4_tx_pre_fork => "TransactionException.TYPE_4_TX_PRE_FORK",
        .type_4_empty_authorization_list => "TransactionException.TYPE_4_EMPTY_AUTHORIZATION_LIST",
        .type_4_invalid_authorization_format => "TransactionException.TYPE_4_INVALID_AUTHORIZATION_FORMAT",
        .type_4_invalid_authority_signature => "TransactionException.TYPE_4_INVALID_AUTHORITY_SIGNATURE",
        .type_4_invalid_authority_signature_s_too_high => "TransactionException.TYPE_4_INVALID_AUTHORITY_SIGNATURE_S_TOO_HIGH",
    };
}

pub fn rawValidationErrorMatchesEest(error_value: transaction_envelope.RawValidationError, expected: []const u8) bool {
    return exceptionNameMatches(rawEestExceptionName(error_value), expected);
}

/// A frame envelope the decoder rejected: an overflowing fee has its own
/// name; every other field violation is a frame format error.
pub fn frameDecodeExceptionName(bytes: []const u8) []const u8 {
    const format = "TransactionException.TYPE_6_INVALID_FRAME_FORMAT";
    var cursor = rlp.Cursor.init(bytes[1..]);
    var fields = cursor.nextList() catch return format;
    // A network wrapper, `[tx_payload, wrapper_version, blobs, ...]`, in
    // place of the transaction payload.
    const chain_id = fields.next() catch return format;
    if (chain_id.kind() == .list) return "BlockException.RLP_STRUCTURES_ENCODING";
    const nonce = fields.next() catch return format;
    // EIP-8250 splits the nonce into `nonce_keys` and `nonce_seq`.
    if (nonce.kind() == .list) _ = fields.next() catch return format;
    for (0..3) |_| _ = fields.next() catch return format; // sender, frames, signatures
    var fees = fields.nextList() catch return format;
    _ = fees.nextInt(u256) catch |err|
        return if (err == error.IntTooLarge) "TransactionException.GASPRICE_OVERFLOW" else format;
    _ = fees.nextInt(u256) catch |err|
        return if (err == error.IntTooLarge) "TransactionException.PRIORITY_OVERFLOW" else format;
    return format;
}

/// Whether a frame envelope fails to decode with `expected`, the name EEST
/// gives a field no typed transaction can hold.
pub fn frameEnvelopeExceptionMatches(allocator: std.mem.Allocator, bytes: []const u8, expected: []const u8) !bool {
    var decoded = transaction.raw.decodeRaw(allocator, bytes) catch |err| {
        if (err == error.OutOfMemory) return err;
        return exceptionNameMatches(frameDecodeExceptionName(bytes), expected);
    };
    decoded.deinit(allocator);
    return false;
}

pub fn serializedSignatureExceptionMatches(
    allocator: std.mem.Allocator,
    transaction_bytes: []const u8,
    expected: []const u8,
) bool {
    if (!exceptionNameMatches("TransactionException.INVALID_SIGNATURE_VRS", expected)) return false;
    _ = transaction.recoverSender(allocator, transaction_bytes) catch |err| return switch (err) {
        error.InvalidSignature, error.UnsupportedLegacyV => true,
        else => false,
    };
    return false;
}

pub fn exceptionNameMatches(name: []const u8, expected: []const u8) bool {
    var it = std.mem.splitScalar(u8, expected, '|');
    while (it.next()) |part| {
        if (std.mem.eql(u8, std.mem.trim(u8, part, " \t\r\n"), name)) return true;
    }
    return false;
}

test "EEST tx validation matches pipe-separated expected exceptions" {
    try std.testing.expect(validationErrorMatchesEest(
        .type_3_tx_zero_blobs,
        "TransactionException.INSUFFICIENT_ACCOUNT_FUNDS | TransactionException.TYPE_3_TX_ZERO_BLOBS",
    ));
    try std.testing.expect(!validationErrorMatchesEest(
        .type_3_tx_zero_blobs,
        "TransactionException.INSUFFICIENT_ACCOUNT_FUNDS",
    ));
    try std.testing.expect(rawValidationErrorMatchesEest(
        .type_4_invalid_authority_signature,
        "TransactionException.TYPE_4_INVALID_AUTHORITY_SIGNATURE|TransactionException.TYPE_4_INVALID_AUTHORITY_SIGNATURE_S_TOO_HIGH",
    ));
    try std.testing.expect(validationErrorMatchesEest(
        .nonce_too_low,
        "TransactionException.NONCE_MISMATCH_TOO_LOW",
    ));
    try std.testing.expect(validationErrorMatchesEest(
        .nonce_too_high,
        "TransactionException.NONCE_MISMATCH_TOO_HIGH",
    ));
}

test "EEST intrinsic gas exceptions distinguish standard cost from calldata floor" {
    try std.testing.expect(!validationErrorMatchesEest(
        .intrinsic_gas_below_floor_gas_cost,
        "TransactionException.INTRINSIC_GAS_TOO_LOW",
    ));
    try std.testing.expect(!validationErrorMatchesEest(
        .intrinsic_gas_too_low,
        "TransactionException.INTRINSIC_GAS_BELOW_FLOOR_GAS_COST",
    ));
    inline for (.{ .intrinsic_gas_too_low, .intrinsic_gas_below_floor_gas_cost }) |err| {
        try std.testing.expect(validationErrorMatchesEest(
            err,
            "TransactionException.INTRINSIC_GAS_TOO_LOW|TransactionException.INTRINSIC_GAS_BELOW_FLOOR_GAS_COST",
        ));
    }
}

test "EEST serialized signature validation matches invalid VRS" {
    const hex = "f841800a840100000094f89a03b42ea1412874da2cf1ae48956f73d0603901801b01a07fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a1";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    try std.testing.expect(serializedSignatureExceptionMatches(
        std.testing.allocator,
        &bytes,
        "TransactionException.INVALID_SIGNATURE_VRS",
    ));
}

test "a frame network wrapper is an RLP structure error, not a frame format error" {
    // 0x06 || rlp([[], 0x01]): a wrapper around an empty transaction payload.
    try std.testing.expectEqualStrings(
        "BlockException.RLP_STRUCTURES_ENCODING",
        frameDecodeExceptionName(&.{ 0x06, 0xc2, 0xc0, 0x01 }),
    );
    // 0x06 || rlp([0x01, 0x80]): a truncated payload stays a format error.
    try std.testing.expectEqualStrings(
        "TransactionException.TYPE_6_INVALID_FRAME_FORMAT",
        frameDecodeExceptionName(&.{ 0x06, 0xc2, 0x01, 0x80 }),
    );
}
