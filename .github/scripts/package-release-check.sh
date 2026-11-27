#!/usr/bin/env bash
# Check that the checked-out commit is a release commit for <version>, and
# write that version's changelog section to <changelog-out>.
#
#   package-release-check.sh <version> <changelog-out>
#
# Run from the repository root. Fails unless:
#   - <version> is X.Y.Z without a prerelease suffix;
#   - the root `build.zig.zon` `.version` is exactly <version>;
#   - `CHANGELOG.md` has one dated `## [X.Y.Z] - YYYY-MM-DD` section, below
#     an empty `## [Unreleased]` section;
#   - `.minimum_zig_version` is in the Zig minor that `mise.toml` pins.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <version> <changelog-out>" >&2
  exit 2
fi
version="$1"
out="$2"

fail() {
  echo "$1" >&2
  exit 1
}

number='(0|[1-9][0-9]*)'
[[ "${version}" =~ ^${number}\.${number}\.${number}$ ]] ||
  fail "version ${version} is not X.Y.Z"

manifest_version="$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)"
[[ "${manifest_version}" == "${version}" ]] ||
  fail "build.zig.zon .version is ${manifest_version}, not ${version}"

minimum_zig="$(sed -n 's/^    \.minimum_zig_version = "\(.*\)",$/\1/p' build.zig.zon)"
pinned_zig="$(sed -n 's/^zig = "\(.*\)"$/\1/p' mise.toml)"
[[ "${minimum_zig%.*}" == "${pinned_zig%.*}" ]] ||
  fail ".minimum_zig_version ${minimum_zig} is not in the pinned Zig minor ${pinned_zig}"

escaped="${version//./\\.}"
heading="^## \[${escaped}\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$"
[[ "$(grep -cE "${heading}" CHANGELOG.md)" -eq 1 ]] ||
  fail "CHANGELOG.md needs exactly one '## [${version}] - YYYY-MM-DD' section"
unreleased_line="$(grep -nxF '## [Unreleased]' CHANGELOG.md | cut -d: -f1)"
release_line="$(grep -nE "${heading}" CHANGELOG.md | cut -d: -f1)"
[[ -n "${unreleased_line}" && "${unreleased_line}" -lt "${release_line}" ]] ||
  fail "CHANGELOG.md needs a '## [Unreleased]' heading above the ${version} section"
# A commit after the release commit adds unreleased entries, so it cannot be
# tagged as the release by mistake.
# awk decides alone: under pipefail, `grep -q` exiting early would SIGPIPE awk
# and hide the match.
if awk -v from="${unreleased_line}" -v to="${release_line}" '
  NR > from && NR < to && /[^[:space:]]/ { found = 1; exit }
  END { exit !found }
' CHANGELOG.md; then
  fail "CHANGELOG.md [Unreleased] must be empty in a release commit"
fi

awk -v start="${release_line}" '
  NR == start { next }
  NR > start && /^## \[/ { exit }
  NR > start { print }
' CHANGELOG.md | sed -e '/./,$!d' > "${out}"
grep -q '[^[:space:]]' "${out}" || fail "the ${version} changelog section is empty"

echo "release commit for ${version}: changelog section $(wc -l < "${out}") lines"
