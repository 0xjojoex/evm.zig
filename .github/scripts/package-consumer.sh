#!/usr/bin/env bash
# Fetch one commit the way a package consumer does and build against it.
#
#   package-consumer.sh <commit> <work-dir>
#
# `git archive` produces the same files as GitHub's tag archive, and `zig fetch`
# keeps only the root manifest's `.paths`, so this is the check that the
# allowlist ships everything the exported modules need. A path dependency, as
# `examples/` and `pkg/ssz/bench` use in the checkout, bypasses the allowlist.
#
# Two consumers build from a fresh global cache:
#   - `examples/`, which imports `evmz` with the native profile;
#   - `.github/package-consumer/coreless`, which sets `.core = false`, imports
#     `rlp`, `mpt`, and `ssz`, and must fetch no native dependency.
#
# Writes the package hash, as `zig fetch` records it, to <work-dir>/hash.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <commit> <work-dir>" >&2
  exit 2
fi
commit="$1"
work="$(realpath -m "$2")"
repo="$(git rev-parse --show-toplevel)"

rm -rf "${work}"
mkdir -p "${work}/source"
git -C "${repo}" archive --format=tar.gz --prefix=evmz/ -o "${work}/evmz.tar.gz" "${commit}"
tar -xzf "${work}/evmz.tar.gz" -C "${work}/source"
url="file://${work}/evmz.tar.gz"

# Copies a consumer out of the archived commit and points its `evmz`
# dependency at the archive instead of the checkout. Each consumer gets its own
# global cache: Zig copies every dependency it finds there into `zig-pkg`,
# which would hide what the core-less consumer actually fetches.
prepare() {
  local name="$1" source="$2"
  local dir="${work}/${name}"
  cp -R "${work}/source/evmz/${source}" "${dir}"
  sed -i '/^    \.dependencies = \.{$/,/^    },$/c\    .dependencies = .{},' "${dir}/build.zig.zon"
  (cd "${dir}" && ZIG_GLOBAL_CACHE_DIR="${work}/cache-${name}" zig fetch --save=evmz "${url}")
}

prepare full examples
prepare coreless .github/package-consumer/coreless

hash="$(sed -n 's/^ *\.hash = "\(evmz-[^"]*\)",$/\1/p' "${work}/full/build.zig.zon")"
test -n "${hash}"
test "${hash}" = "$(sed -n 's/^ *\.hash = "\(evmz-[^"]*\)",$/\1/p' "${work}/coreless/build.zig.zon")"

# `safe` builds through LLVM. Zig 0.17.1's self-hosted x86_64 backend crashes
# compiling the examples in `debug`; that is a toolchain issue, not packaging.
(cd "${work}/full" && ZIG_GLOBAL_CACHE_DIR="${work}/cache-full" zig build install test -Doptimize=safe --summary all)
(cd "${work}/coreless" && ZIG_GLOBAL_CACHE_DIR="${work}/cache-coreless" zig build test -Doptimize=safe --summary all)

# A core-less consumer fetches the package and the build-time translate-c
# helper with its `aro` C frontend, never a native provider (blst, mcl,
# libsecp256k1, XKCP). Without `zig-pkg` there would be nothing to check.
test -d "${work}/coreless/zig-pkg" || {
  echo "core-less consumer has no zig-pkg directory to check" >&2
  exit 1
}
unexpected="$(find "${work}/coreless/zig-pkg" -mindepth 1 -maxdepth 1 -printf '%f\n' |
  grep -Ev '^(evmz|translate_c|aro)-' || true)"
if [[ -n "${unexpected}" ]]; then
  echo "core-less consumer fetched native dependencies:" >&2
  echo "${unexpected}" >&2
  exit 1
fi

printf '%s\n' "${hash}" > "${work}/hash"
echo "package hash: ${hash}"
