#include "bn254.h"

#include <mcl/bn_c256.h>
#include <mcl/bn.hpp>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <span>

namespace
{
constexpr int mcl_io_mode = MCLBN_IO_SERIALIZE | MCLBN_IO_BIG_ENDIAN;

using Bytes64 = std::array<uint8_t, 64>;

bool is_all_zero(std::span<const uint8_t> bytes) noexcept
{
    return std::all_of(bytes.begin(), bytes.end(), [](uint8_t byte) { return byte == 0; });
}

void padded_copy(
    const uint8_t* input, size_t input_size, size_t offset, uint8_t* output, size_t output_size) noexcept
{
    std::fill_n(output, output_size, uint8_t{0});
    if (offset >= input_size)
        return;
    std::copy_n(input + offset, std::min(output_size, input_size - offset), output);
}

bool fp_deserialize(mclBnFp* out, const uint8_t* bytes) noexcept
{
    return mclBnFp_setStr(out, reinterpret_cast<const char*>(bytes), 32, mcl_io_mode) == 0;
}

bool g1_deserialize(mclBnG1* out, const uint8_t* input, size_t input_size, size_t offset) noexcept
{
    Bytes64 bytes{};
    padded_copy(input, input_size, offset, bytes.data(), bytes.size());
    if (is_all_zero(bytes))
    {
        mclBnG1_clear(out);
        return true;
    }

    if (!fp_deserialize(&out->x, bytes.data()) || !fp_deserialize(&out->y, bytes.data() + 32))
        return false;
    mclBnFp_setInt32(&out->z, 1);
    return mclBnG1_isValid(out) != 0;
}

/*
 * P is in the r-torsion subgroup iff [x + 1]P + psi([x]P) + psi^2([x]P) ==
 * psi^3([2x]P), for the BN parameter x (El Housni, Guillevic, Piellard,
 * ePrint 2022/348, sections 3 and 5.1). This is a 63-bit multiplication and
 * three endomorphisms, where mcl's default check multiplies by the 254-bit r.
 * mcl::Frobenius on G2 is psi. mulGeneric, unlike G2::mul, does not split the
 * scalar with GLV, which is only valid for points already in the subgroup.
 * ensure_init installs it as mcl's G2 order check, so every G2 validation
 * mcl performs uses it.
 */
bool g2_in_subgroup(const mcl::G2& p)
{
    // Built per call from a u64: a static needs the C++ runtime's init guard,
    // and mcl's standalone build has no string constructor.
    const uint64_t bn_x_u64 = 4965661367192848881;
    mpz_class bn_x;
    bool ok = false;
    mcl::gmp::setArray(&ok, bn_x, &bn_x_u64, 1);
    mcl::G2 xp, psi1, psi2, psi3, lhs, rhs;
    mcl::G2::mulGeneric(xp, p, bn_x);
    mcl::Frobenius(psi1, xp);
    mcl::Frobenius(psi2, psi1);
    mcl::Frobenius(psi3, psi2);
    mcl::G2::dbl(rhs, psi3);
    mcl::G2::add(lhs, xp, p);
    lhs += psi1;
    lhs += psi2;
    return lhs == rhs;
}

bool g2_deserialize(mclBnG2* out, const uint8_t* input) noexcept
{
    if (is_all_zero(std::span<const uint8_t>{input, 128}))
    {
        mclBnG2_clear(out);
        return true;
    }

    // EIP-197 serializes Fp2 as imaginary limb first, then real limb.
    if (!fp_deserialize(&out->x.d[1], input) || !fp_deserialize(&out->x.d[0], input + 32) ||
        !fp_deserialize(&out->y.d[1], input + 64) || !fp_deserialize(&out->y.d[0], input + 96))
        return false;

    mclBnFp_setInt32(&out->z.d[0], 1);
    mclBnFp_clear(&out->z.d[1]);
    // Checks the curve equation, then the subgroup with g2_in_subgroup.
    return mclBnG2_isValid(out) != 0;
}

bool fp_serialize(uint8_t* out, const mclBnFp* value) noexcept
{
    std::array<uint8_t, 34> bytes{};
    if (mclBnFp_getStr(reinterpret_cast<char*>(bytes.data()), bytes.size(), value, mcl_io_mode) != 32)
        return false;
    std::copy_n(bytes.data(), 32, out);
    return true;
}

bool g1_serialize(uint8_t output[64], mclBnG1* point) noexcept
{
    if (mclBnG1_isZero(point))
    {
        std::fill_n(output, 64, uint8_t{0});
        return true;
    }

    mclBnG1 normalized{};
    mclBnG1_normalize(&normalized, point);
    return fp_serialize(output, &normalized.x) && fp_serialize(output + 32, &normalized.y);
}

// pthread_once instead of a function-local static keeps the C++ runtime's
// init guard out of the object, and blocks other callers while init runs.
pthread_once_t init_once = PTHREAD_ONCE_INIT;
int init_status = -1;

// noexcept: a JIT build's mcl could throw during init, and terminating beats
// unwinding through pthread_once into the caller.
void init_mcl() noexcept
{
    init_status = mclBn_init(MCL_BN_SNARK1, MCLBN_COMPILED_TIME_VAR);
    // mcl keeps verifying G2 orders, with the endomorphism test.
    mcl::G2::setVerifyOrderFunc(g2_in_subgroup);
}

bool ensure_init() noexcept
{
    pthread_once(&init_once, init_mcl);
    return init_status == 0;
}
}  // namespace

int evmz_bn254_add(const uint8_t* input, size_t input_size, uint8_t output[64])
{
    if (!ensure_init())
        return -1;

    mclBnG1 left{};
    mclBnG1 right{};
    if (!g1_deserialize(&left, input, input_size, 0) ||
        !g1_deserialize(&right, input, input_size, 64))
        return -1;

    mclBnG1 result{};
    mclBnG1_add(&result, &left, &right);
    return g1_serialize(output, &result) ? 0 : -1;
}

int evmz_bn254_mul(const uint8_t* input, size_t input_size, uint8_t output[64])
{
    if (!ensure_init())
        return -1;

    mclBnG1 point{};
    if (!g1_deserialize(&point, input, input_size, 0))
        return -1;

    uint8_t scalar_bytes[32]{};
    padded_copy(input, input_size, 64, scalar_bytes, sizeof(scalar_bytes));

    mclBnFr scalar{};
    if (mclBnFr_setBigEndianMod(&scalar, scalar_bytes, sizeof(scalar_bytes)) != 0)
        return -1;

    mclBnG1 result{};
    mclBnG1_mul(&result, &point, &scalar);
    return g1_serialize(output, &result) ? 0 : -1;
}

int evmz_bn254_pairing_check(const uint8_t* input, size_t input_size, uint8_t output[32])
{
    static constexpr size_t pair_size = 192;
    static constexpr size_t output_size = 32;

    if (input_size % pair_size != 0)
        return -1;

    if (!ensure_init())
        return -1;

    const size_t pair_count = input_size / pair_size;
    if (pair_count == 0)
    {
        std::fill_n(output, output_size, uint8_t{0});
        output[output_size - 1] = 1;
        return 0;
    }

    // Batches of 16 pairs on the stack, the batch size mcl's millerLoopVec
    // uses internally, so no input size allocates.
    constexpr size_t batch_size = 16;
    mclBnG1 g1[batch_size];
    mclBnG2 g2[batch_size];
    mclBnGT result{};
    for (size_t start = 0; start < pair_count; start += batch_size)
    {
        const size_t n = std::min(batch_size, pair_count - start);
        for (size_t i = 0; i < n; ++i)
        {
            const auto* pair_input = input + (start + i) * pair_size;
            if (!g1_deserialize(&g1[i], pair_input, 64, 0) || !g2_deserialize(&g2[i], pair_input + 64))
                return -1;
        }
        if (start == 0)
        {
            mclBn_millerLoopVec(&result, g1, g2, n);
        }
        else
        {
            mclBnGT batch{};
            mclBn_millerLoopVec(&batch, g1, g2, n);
            mclBnGT_mul(&result, &result, &batch);
        }
    }
    mclBn_finalExp(&result, &result);

    std::fill_n(output, output_size, uint8_t{0});
    output[output_size - 1] = mclBnGT_isOne(&result) ? 1 : 0;
    return 0;
}
