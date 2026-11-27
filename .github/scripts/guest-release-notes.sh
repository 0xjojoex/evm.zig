#!/usr/bin/env bash
# Write the notes of guest release <tag> from its signed backend slots.
#
#   guest-release-notes.sh <tag> <public-key> <notes-out> <draft|final>
#
# Verifies every signed `backend-<backend>.json` against <public-key> and
# requires one schema and corpus identity across them. `final` also requires
# all three slots. Needs GH_TOKEN and GITHUB_REPOSITORY, and `gh`, `jq`, and
# `minisign` on PATH.
set -euo pipefail

if [[ $# -ne 4 || ( "$4" != draft && "$4" != final ) ]]; then
  echo "usage: $0 <tag> <public-key> <notes-out> <draft|final>" >&2
  exit 2
fi
tag="$1"
public_key="$2"
out="$3"
stage="$4"
repo="${GITHUB_REPOSITORY:?}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
gh release view "${tag}" -R "${repo}" --json assets > "${work}/release.json"
has_asset() {
  jq -e --arg name "$1" '.assets[] | select(.name == $name)' "${work}/release.json" > /dev/null
}

identity=""
first=""
rows=()
for backend in zisk sp1 openvm; do
  manifest="backend-${backend}.json"
  if has_asset "${manifest}" && has_asset "${manifest}.minisig"; then
    dir="${work}/${backend}"
    mkdir -p "${dir}"
    gh release download "${tag}" -R "${repo}" --pattern "${manifest}" --dir "${dir}"
    gh release download "${tag}" -R "${repo}" --pattern "${manifest}.minisig" --dir "${dir}"
    staged="${dir}/${manifest}"
    minisign -Vm "${staged}" -p "${public_key}" -x "${staged}.minisig" > /dev/null
    slot_identity="$(jq -cer '.compatibility | [.stateless_schema, .corpus.id, .corpus.digest, .corpus.fixture_release, .corpus.network, .corpus.expected_fixtures]' "${staged}")"
    if [[ -z "${first}" ]]; then
      first="${staged}"
      identity="${slot_identity}"
    elif [[ "${slot_identity}" != "${identity}" ]]; then
      echo "${manifest} has a different schema or corpus identity" >&2
      exit 1
    fi
    rows+=("| ${backend} | signed | $(jq -er .source_commit "${staged}") | $(jq -er .backend_version "${staged}") | $(jq -er .artifacts.elf.sha256 "${staged}") | $(jq -er .artifacts.vk.sha256 "${staged}") | $(jq -er .qualification_run "${staged}") | $(jq -er .keygen_image "${staged}") |")
  elif [[ "${stage}" == final ]]; then
    echo "${backend} has no signed slot in ${tag}" >&2
    exit 1
  else
    rows+=("| ${backend} | not staged |  |  |  |  |  |  |")
  fi
done
if [[ -z "${first}" ]]; then
  echo "${tag} has no signed backend slot" >&2
  exit 1
fi

{
  echo "Evmz multi-backend stateless validator guest."
  echo ""
  echo "- Spec: $(jq -er .compatibility.corpus.network "${first}")"
  echo "- Fixture release: $(jq -er .compatibility.corpus.fixture_release "${first}")"
  echo "- Corpus: $(jq -er .compatibility.corpus.id "${first}")"
  echo "- Stateless schema: $(jq -er .compatibility.stateless_schema "${first}")"
  echo ""
  echo "| Backend | Status | Source commit | Version | ELF SHA-256 | VK SHA-256 | Qualification | ERE keygen image |"
  echo "| --- | --- | --- | --- | --- | --- | --- | --- |"
  printf '%s\n' "${rows[@]}"
  if [[ "${stage}" == draft ]]; then
    echo ""
    echo "Draft. Once all three backend slots are signed, review them and dispatch Guest release with mode \`publish\`."
  fi
} > "${out}"
