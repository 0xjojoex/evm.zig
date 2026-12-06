//! BLS signature verification over BLS12-381 as the consensus layer uses it:
//! public keys in G1 (48 bytes compressed), signatures in G2 (96 bytes), the
//! proof-of-possession ciphersuite. Bound directly to blst, the library the
//! EIP-2537 precompiles already link. Native profile only.
//!
//! Three pieces make the consensus layer's `FastAggregateVerify`: validate
//! each key once with `PublicKey.fromCompressed`, sum the signers' keys with
//! `Aggregate`, then `verify` the signature against the sum. Keeping
//! validated keys lets a caller that checks many signatures from one key set
//! (a sync committee signs every slot of a period) decompress each key once.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("precompile_c");

/// The ciphersuite of every consensus-layer signature.
pub const dst = "BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_POP_";

/// A public key that passed `KeyValidate`: on the curve, in the G1 subgroup,
/// not the point at infinity.
pub const PublicKey = struct {
    point: c.blst_p1_affine,

    pub fn fromCompressed(bytes: *const [48]u8) error{InvalidPublicKey}!PublicKey {
        var key: PublicKey = undefined;
        const status = c.blst_p1_uncompress(&key.point, bytes);
        if (status != c.BLST_SUCCESS) return error.InvalidPublicKey;
        if (c.blst_p1_affine_is_inf(&key.point)) return error.InvalidPublicKey;
        if (!c.blst_p1_affine_in_g1(&key.point)) return error.InvalidPublicKey;
        return key;
    }

    /// The 48-byte compressed encoding `fromCompressed` takes: a key kept
    /// decompressed can be stored and read back.
    pub fn toCompressed(key: *const PublicKey) [48]u8 {
        var out: [48]u8 = undefined;
        c.blst_p1_affine_compress(&out, &key.point);
        return out;
    }
};

/// A running sum of public keys, `AggregatePKs` of the consensus specs.
pub const Aggregate = struct {
    /// Jacobian; all zero is the point at infinity, the empty sum.
    sum: c.blst_p1,

    pub const empty: Aggregate = .{ .sum = std.mem.zeroes(c.blst_p1) };

    pub fn add(aggregate: *Aggregate, key: *const PublicKey) void {
        c.blst_p1_add_or_double_affine(&aggregate.sum, &aggregate.sum, &key.point);
    }

    /// The sum as a key, or null for the point at infinity (no keys added, or
    /// keys that cancel), which no signature verifies against.
    pub fn finish(aggregate: *const Aggregate) ?PublicKey {
        var key: PublicKey = undefined;
        c.blst_p1_to_affine(&key.point, &aggregate.sum);
        if (c.blst_p1_affine_is_inf(&key.point)) return null;
        return key;
    }
};

/// `CoreVerify` with the proof-of-possession ciphersuite: `signature` is a
/// valid G2 point in the subgroup and signs `message` under `key`.
pub fn verify(key: *const PublicKey, message: []const u8, signature: *const [96]u8) bool {
    var point: c.blst_p2_affine = undefined;
    if (c.blst_p2_uncompress(&point, signature) != c.BLST_SUCCESS) return false;
    // Checks the signature's subgroup; skips an infinite signature, which then
    // fails the pairing against a key that is not infinity.
    return c.blst_core_verify_pk_in_g1(
        &key.point,
        &point,
        true,
        message.ptr,
        message.len,
        dst,
        dst.len,
        null,
        0,
    ) == c.BLST_SUCCESS;
}

/// A signing key, for tests, simulators, and devnets that play validators
/// against the verification above. Experimental, with no compatibility
/// promise; nothing on a node's verification path uses it.
///
/// A key is a scalar mod r held by value: every copy is another copy of the
/// secret. `format` (`{f}`) prints it redacted, but `{any}` and serializers
/// that walk fields, here or in an enclosing struct, print the scalar. `zero`
/// wipes one copy and leaves the rest to the caller.
pub const SecretKey = struct {
    /// Little-endian, nonzero, below r.
    scalar: c.blst_scalar,

    /// `KeyGen` with empty `key_info` (draft-irtf-cfrg-bls-signature-04, the
    /// same derivation as EIP-2333's `derive_master_SK`). Asserts `ikm` is at
    /// least 32 bytes, below which blst returns the zero key; hash a shorter
    /// seed to 32 bytes first.
    pub fn fromSeed(ikm: []const u8) SecretKey {
        assert(ikm.len >= 32);
        var key: SecretKey = undefined;
        c.blst_keygen(&key.scalar, ikm.ptr, ikm.len, null, 0);
        return key;
    }

    pub fn publicKey(key: *const SecretKey) PublicKey {
        var point: c.blst_p1 = undefined;
        c.blst_sk_to_pk_in_g1(&point, &key.scalar);
        var public: PublicKey = undefined;
        c.blst_p1_to_affine(&public.point, &point);
        return public;
    }

    /// The sum mod r. A sum signs for the sum of its parts' public keys, so
    /// one `sign` with the summed key of a committee's signers gives their
    /// aggregate signature. Asserts the sum is not zero.
    pub fn add(a: *const SecretKey, b: *const SecretKey) SecretKey {
        var sum: SecretKey = undefined;
        const nonzero = c.blst_sk_add_n_check(&sum.scalar, &a.scalar, &b.scalar);
        assert(nonzero);
        return sum;
    }

    /// `CoreSign` with the proof-of-possession ciphersuite: the compressed
    /// signature `verify` accepts for `message` under `publicKey`.
    pub fn sign(key: *const SecretKey, message: []const u8) [96]u8 {
        var hash: c.blst_p2 = undefined;
        c.blst_hash_to_g2(&hash, message.ptr, message.len, dst, dst.len, null, 0);
        var signature: c.blst_p2 = undefined;
        c.blst_sign_pk_in_g1(&signature, &hash, &key.scalar);
        var out: [96]u8 = undefined;
        c.blst_p2_compress(&out, &signature);
        return out;
    }

    /// Overwrites this copy of the key; it is no longer a valid key.
    pub fn zero(key: *SecretKey) void {
        std.crypto.secureZero(u8, &key.scalar.b);
    }

    pub fn format(_: SecretKey, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("bls.SecretKey(redacted)");
    }
};

const testing = std.testing;

fn Vectors(comptime Output: type) type {
    return std.json.ArrayHashMap(struct {
        input: std.json.Value,
        output: ?Output,
    });
}

fn parseVectors(
    comptime Output: type,
    comptime name: []const u8,
) !std.json.Parsed(Vectors(Output)) {
    const json = @embedFile("../test/fixtures/bls/" ++ name ++ ".json");
    return std.json.parseFromSlice(Vectors(Output), testing.allocator, json, .{});
}

/// Hex with or without `0x`, of exactly `N` bytes; null for any other length.
fn hexBytes(comptime N: usize, value: std.json.Value) ?[N]u8 {
    const text = value.string;
    const digits = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
    if (digits.len != 2 * N) return null;
    var out: [N]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, digits) catch return null;
    return out;
}

fn hexAlloc(value: std.json.Value) ![]u8 {
    const digits = value.string[2..];
    const out = try testing.allocator.alloc(u8, digits.len / 2);
    _ = try std.fmt.hexToBytes(out, digits);
    return out;
}

// Vectors from ethereum/bls12-381-tests v0.1.2 (`bls_tests_json.tar.gz`), the
// consensus specs' BLS tests, one JSON object per directory.

test "fromCompressed is deserialization plus KeyValidate" {
    var parsed = try parseVectors(bool, "deserialization_G1");
    defer parsed.deinit();
    for (parsed.value.map.keys(), parsed.value.map.values()) |name, case| {
        // The infinity encoding deserializes, but KeyValidate refuses the point.
        const infinity = std.mem.endsWith(u8, name, "succeeds_infinity_with_true_b_flag");
        const expected = case.output.? and !infinity;
        const bytes = hexBytes(48, case.input.object.get("pubkey").?) orelse {
            try testing.expect(!expected);
            continue;
        };
        const valid = if (PublicKey.fromCompressed(&bytes)) |key| valid: {
            // A valid key compresses back to the bytes it came from.
            try testing.expectEqualSlices(u8, &bytes, &key.toCompressed());
            break :valid true;
        } else |_| false;
        testing.expectEqual(expected, valid) catch |err| {
            std.debug.print("vector {s}\n", .{name});
            return err;
        };
    }
    try testing.expectEqual(@as(usize, 13), parsed.value.map.count());
}

test "verify matches the consensus spec vectors" {
    var parsed = try parseVectors(bool, "verify");
    defer parsed.deinit();
    for (parsed.value.map.keys(), parsed.value.map.values()) |name, case| {
        const input = case.input.object;
        const message = try hexAlloc(input.get("message").?);
        defer testing.allocator.free(message);
        const signature = hexBytes(96, input.get("signature").?).?;
        const valid = if (PublicKey.fromCompressed(&hexBytes(48, input.get("pubkey").?).?)) |key|
            verify(&key, message, &signature)
        else |_|
            false;
        testing.expectEqual(case.output.?, valid) catch |err| {
            std.debug.print("vector {s}\n", .{name});
            return err;
        };
    }
    try testing.expectEqual(@as(usize, 29), parsed.value.map.count());
}

/// `FastAggregateVerify` composed as a caller does it.
fn fastAggregateVerify(
    pubkeys: []const std.json.Value,
    message: []const u8,
    signature: *const [96]u8,
) bool {
    var aggregate: Aggregate = .empty;
    for (pubkeys) |pubkey| {
        const bytes = hexBytes(48, pubkey) orelse return false;
        aggregate.add(&(PublicKey.fromCompressed(&bytes) catch return false));
    }
    const key = aggregate.finish() orelse return false;
    return verify(&key, message, signature);
}

test "Aggregate and verify make FastAggregateVerify" {
    var parsed = try parseVectors(bool, "fast_aggregate_verify");
    defer parsed.deinit();
    for (parsed.value.map.keys(), parsed.value.map.values()) |name, case| {
        const input = case.input.object;
        const message = try hexAlloc(input.get("message").?);
        defer testing.allocator.free(message);
        const signature = hexBytes(96, input.get("signature").?).?;
        const pubkeys = input.get("pubkeys").?.array.items;
        const valid = fastAggregateVerify(pubkeys, message, &signature);
        testing.expectEqual(case.output.?, valid) catch |err| {
            std.debug.print("vector {s}\n", .{name});
            return err;
        };
    }
    try testing.expectEqual(@as(usize, 12), parsed.value.map.count());
}

test "keys that cancel sum to no key" {
    var parsed = try parseVectors(bool, "verify");
    defer parsed.deinit();
    const case = parsed.value.map.get("verify_valid_case_195246ee3bd3b6ec").?;
    var bytes = hexBytes(48, case.input.object.get("pubkey").?).?;
    const key = try PublicKey.fromCompressed(&bytes);
    // Flipping the sign bit of a compressed point gives its negation.
    bytes[0] ^= 0x20;
    const negated = try PublicKey.fromCompressed(&bytes);

    var aggregate: Aggregate = .empty;
    try testing.expectEqual(@as(?PublicKey, null), aggregate.finish());
    aggregate.add(&key);
    try testing.expect(aggregate.finish() != null);
    aggregate.add(&negated);
    try testing.expectEqual(@as(?PublicKey, null), aggregate.finish());
}

test "sign matches the consensus spec vectors" {
    var parsed = try parseVectors([]const u8, "sign");
    defer parsed.deinit();
    for (parsed.value.map.keys(), parsed.value.map.values()) |name, case| {
        const input = case.input.object;
        const message = try hexAlloc(input.get("message").?);
        defer testing.allocator.free(message);
        const privkey = hexBytes(32, input.get("privkey").?).?;
        var key: SecretKey = undefined;
        c.blst_scalar_from_bendian(&key.scalar, &privkey);
        // The zero key is the one the vectors refuse; `SecretKey` never holds it.
        const expected = case.output orelse {
            try testing.expect(!c.blst_sk_check(&key.scalar));
            continue;
        };
        const signature = key.sign(message);
        testing.expectEqualSlices(u8, &hexBytes(96, .{ .string = expected }).?, &signature) catch |err| {
            std.debug.print("vector {s}\n", .{name});
            return err;
        };
        try testing.expect(verify(&key.publicKey(), message, &signature));
    }
    try testing.expectEqual(@as(usize, 10), parsed.value.map.count());
}

test "fromSeed is EIP-2333 derive_master_SK" {
    // EIP-2333 test case 0.
    var seed: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&seed, "c55257c360c07c72029aebc1b53c05ed0362ada38ead3e3e9efa3708e534955" ++
        "31f09a6987599d18264c1e1c92f2cf141630c7a3c4ab7c81b2f001698e7463b04");
    var key = SecretKey.fromSeed(&seed);
    defer key.zero();
    var expected: [32]u8 = undefined;
    std.mem.writeInt(u256, &expected, 6083874454709270928345386274498605044986640685124978867557563392430687146096, .big);
    var actual: [32]u8 = undefined;
    c.blst_bendian_from_scalar(&actual, &key.scalar);
    try testing.expectEqualSlices(u8, &expected, &actual);
}

test "one signature with summed keys verifies against the aggregate" {
    const message = "sync committee signing root";
    var keys: [5]SecretKey = undefined;
    for (&keys, 0..) |*key, i| key.* = .fromSeed(&@as([32]u8, @splat(@intCast(i + 1))));
    defer for (&keys) |*key| key.zero();

    // Signers 0, 2, 3: the sum of their keys against the sum of their public keys.
    var sum = keys[0].add(&keys[2]).add(&keys[3]);
    defer sum.zero();
    var aggregate: Aggregate = .empty;
    for ([_]usize{ 0, 2, 3 }) |i| aggregate.add(&keys[i].publicKey());
    const public = aggregate.finish().?;
    try testing.expectEqualSlices(u8, &sum.publicKey().toCompressed(), &public.toCompressed());

    const signature = sum.sign(message);
    try testing.expect(verify(&public, message, &signature));
    try testing.expect(!verify(&public, "another root", &signature));
    // A signer missing from the aggregate breaks it.
    var partial: Aggregate = .empty;
    for ([_]usize{ 0, 2 }) |i| partial.add(&keys[i].publicKey());
    try testing.expect(!verify(&partial.finish().?, message, &signature));
}

test "a secret key formats redacted and zeroes" {
    var key: SecretKey = .fromSeed(&@as([32]u8, @splat(7)));
    var buffer: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{key});
    try testing.expectEqualStrings("bls.SecretKey(redacted)", text);
    key.zero();
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), &key.scalar.b);
}
