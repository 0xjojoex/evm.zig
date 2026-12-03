// Compile the upstream inline-asm helper as C; translate-c cannot translate its body.
#include "zkvm_evm.h"

zkvm_status evmz_zisk_jumpdest_bitmap(const uint8_t *code, size_t size, uint64_t *bitmap) {
    return zkvm_evm_jumpdest_bitmap(code, size, bitmap);
}
