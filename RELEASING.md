# Releasing evmz

This repository has two release lines. They share the Git history and nothing
else: each has its own tags, workflow, gates, version source, and cadence, and
neither tag substitutes for the other.

| | Package release | Guest release |
| --- | --- | --- |
| What it is | the evmz Zig package at the repository root | signed stateless-validator ELFs for ZisK, SP1, and OpenVM |
| Tag | `vX.Y.Z` | `guest-<track>@vX.Y.Z[-rc.N]` |
| Version source | root `build.zig.zon` `.version`, evmz's own semver | the fixture release `tests-<track>@vX.Y.Z` the guest passed |
| Workflow | `Package release` (`release.yml`) | `Guest release` (`guest-release.yml`) |
| Source commit | the head of `main` | any commit; each backend manifest records its own |
| Attachments | none; the notes carry the fetch command and package hash | ELF, VK, evidence, report, and signed manifest per backend |
| GitHub release | full release, marked Latest | `-rc.N`: pre-release; final: full release; never Latest |

Each workflow rejects the other's tag grammar before doing any work, so a guest
dispatch cannot create a package tag and the reverse. Only a package release
is ever marked Latest.

## The package

One repository and one versioned Zig package. `pkg/rlp`, `pkg/mpt`, `pkg/ssz`,
and `pkg/stdx` are directories inside that package, not packages of their own.
`pkg/stdx` is internal and exports no module; the other three do.

Zig versions package roots, not modules: `.version`, `.name`, `.fingerprint`,
and the `.paths` hash all belong to the fetched root, and a dependency is a
whole archive or git ref — the manifest has no way to address a subdirectory.
Independent module versions are not expressible, so evmz does not pretend to
have them.

### Public surface

A package release freezes its exported modules, consumer-visible build options,
and supported configurations together. Renaming or removing a public build
option is a compatibility break exactly like renaming a function.

| Fetch | Options | Modules | Native dependencies fetched |
| --- | --- | --- | --- |
| root | *(none)* | `evmz`, `rlp`, `mpt`, `ssz` | blst, mcl, libsecp256k1, XKCP (on supported architectures) — lazy, on demand |
| root | `core = false` | `rlp`, `mpt`, `ssz` | none |
| root | `profile = .zkvm` | `evmz` (guest) | none |

Build options fall into three groups:

| Group | Options | Rules |
| --- | --- | --- |
| Public | `target`, `optimize`, `core`, `profile`, `native-keccak`, `stateless-schema`, `pic` | part of the compatibility surface |
| Experimental | `c-api-revisions`, `frame-pointers` | may change in any release, like the C header they serve |
| Undocumented | every other option, including `test-forks`, `test-filter`, `micro-filter`, `example-name`, `ziskemu`, `ziskemu-steps`, `ziskos-staticlib`, `sp1-staticlib`, and every `guest-*`, `bench-*`, `eest-*`, and `t8n-*` option | repository development only |

A consumer forwards `target` and `optimize` through
`b.dependency("evmz", .{ .target = target, .optimize = optimize })`. The
exported modules are built at evmz's own `optimize`, so a consumer that does
not forward it gets a `debug` evmz inside its release build. Zig ignores a
dependency argument the package does not declare, so a misspelt option has no
effect and reports no error; kebab-case names need quoting, as in
`.@"native-keccak" = .std`.

The only supported wasm target is `wasm32-wasi` with the `tail_call` CPU
feature, such as `-Dcpu=generic+tail_call`; the `Build` workflow runs the unit,
package, and C API tests for it under wasmtime. The interpreter needs
guaranteed tail calls, and the native providers are C that needs libc, so a
build with `core` on fails at configure time for any other wasm target.
`core = false` builds for any target.

`frame-pointers` applies to the exported Zig `evmz` module as well as the C
library: by default `debug` and `safe` builds keep frame pointers and `fast`
and `small` builds omit them.

Steps (`test`, `ci`, `c-api`, `bench-*`, …) are not part of the surface: they
are development entry points and may change freely.

The dependency table describes configuration by a parent build. A repository
checkout may configure native providers for its test and guest-development
steps even when its selected public module uses the zkVM profile.

The root manifest's `.paths` allowlist is the consumer distribution boundary.
It ships the exported module graph and the sources, headers, licenses, and
documentation needed to use it, plus `tools`, which `build.zig` references.
`examples`, `bench`, `eest`, and `.github` remain in the Git tag but are
excluded from the fetched package and its hash. The release workflow's
consumer gate is what proves the allowlist is complete.

The nested `pkg/*/build.zig.zon` files remain unpublished `0.0.0` development
descriptors. They preserve focused tests, fuzzers, benchmarks, and package
dependency checks without owning versions or release tags. MPT's local harness
resolves RLP through the sibling path; root consumers never execute it.

`include/evmz/evmz.h` declares the C session ABI, built by `zig build c-api`.
It is experimental and outside the compatibility surface until it is promoted:
it may change in any release, and a binding must match `evmz_abi_version()`
exactly. Package releases attach no prebuilt libraries; the header ships in the
package and consumers build `libevmz` from source.

### Stability tiers

Zig cannot hide a `pub` declaration from other packages, so every public
declaration sits in one of three tiers, and only the first is frozen by a
release.

- **Stable:** `Vm`, `Evm` and the fork specifications Ethereum mainnet has
  activated (up to `eth.stable`); `transact` and its `Executed` and `Outcome`
  results; the state readers; `Spec.extend`; the ordered transaction,
  receipt, and withdrawal roots; and the `mpt`, `rlp`, and `ssz` modules.
- **Experimental:** may change in any release, with a changelog entry.
  - The C header and its build options.
  - Fork specifications not yet on mainnet: `eth.latest` while it is ahead of
    `eth.stable`, and every devnet fork.
  - The witness lane: the state-trie parts of `eth.trie`, `eth.commit`,
    `stateless.WitnessReader`, `Backend.fromWitness`, the claim plan's trie
    keys, and the commit-view contract (`state.checkCommitView`,
    `WorldState.CommitView`).
  - `BalVm` and `eth.bal.ClosedWorld`, `debug`, `trace`, the Executor's manual
    scope, and `prepared_code`.
  - Native contracts and custom precompiles: `Spec.native_contract` with
    `execution.NativeContractCall`, `NativeContractChildRequest`,
    `NativeContractLedger`, `NativeContractStep` and `NoNativeContracts`;
    the Executor's `NativeContext`; and `precompile.Spec.custom`.
  - `transaction.signed`, the signed EIP-2718 envelope codec.
  - The shape-only header encoding: `eth.ExecutionHeader.validateShape`,
    `encodeShapeAlloc`, `encodedShapeLen`, and `shapeHash`.
  - The parameterised base fee: `eth.block_rules.BaseFeeParams` and
    `nextBaseFeeWith`.
  - Block validation and replay: `eth.block_stf` (`Exact`, `Bind`, their
    inputs, `Result`, `Status`, `RootChecks`, `HeaderClaims`) and the
    `stateless` validators, `Input`, `ValidationOptions`, and
    `ValidationOptionsFor`.
  - Chains: `VmWithChain`, `ethereum_chain`, `eth.block_stf.DecodedFor`,
    `Engine.Program`, and the `Engine.Context` a chain's transition runs
    against.
- **Internal:** everything else, including `state.sparse_hash_map` and
  `stateless.testing`. Internal declarations may change or disappear in any
  release.

### Versioning

The root `build.zig.zon` `.version` is authoritative and the tag is `vX.Y.Z`
for exactly that string. It is evmz's own semver, not a mirror of Zig's.
Package releases have no release candidates.

While below `1.0.0`:

- the minor bumps for a break in the stable tier, a public build option, or
  observed execution behavior of a stable fork; a new fork; a new tag on a
  public enum; `eth.stable`, `eth.latest`, or `Evm` moving to another fork;
  adopting a new Zig minor; and a C ABI version bump;
- the patch bumps for fixes, new declarations, new struct fields with
  defaults, new modules, any change to the experimental tier, and rule
  changes to a fork that is not on mainnet;
- public enums only grow at the end, and only in a minor: a consumer that
  must keep compiling across minors switches on them with an `else` arm;
- a field added to a public struct, including a `Spec` substructure, has a
  default; a fork's patch is what turns it on;
- every break is spelled out in the changelog with its migration.

`.version` is bumped only in the release commit. There is no `-dev` suffix on
`main`: consumers pin a URL and hash, so the suffix would carry no signal. The
only readers of `.version` are the `--version` lines of the repository's `evmz`
and `evmz-eest` tools. Adopt the suffix if an artifact ever stamps its own
version into an attestation or a result others rely on — a guest built from
`main` claiming a released version is a conformance hazard.

### Zig toolchain

`.minimum_zig_version` pins a *released* Zig, never a dev build, so consumers
can stay on a stable toolchain. Each evmz release line supports one Zig minor;
adopting a new Zig minor is itself a minor bump, and README carries the
compatibility table. The release workflow requires `.minimum_zig_version` to be
in the minor that `mise.toml` and CI pin.

### Changelog

One root `CHANGELOG.md`, one section per version, with module subsections only
where they have entries. Package-wide build, toolchain, and release changes go
in a package-level subsection rather than being repeated under each module.

The RLP and SSZ package changelogs are closed historical records of the subtree
era. Leave their entries and links intact; new entries belong in the root.

### Cutting a package release

Open a pull request with the release commit:

1. set the root `.version`;
2. move every `[Unreleased]` entry into a `## [X.Y.Z] - YYYY-MM-DD` section,
   leaving `[Unreleased]` empty above it;
3. describe every break and its migration;
4. update the README status line.

Merge it, then dispatch `Package release` from `main` with the version:

1. **`qualify`** runs every gate below on the head of `main` and stops. Use it
   to find problems before anything is tagged.
2. **`stage`** runs the same gates, then checks that GitHub's archive of that
   commit hashes to the package hash the consumer gate built against. Only then
   does it create `vX.Y.Z` at that commit and a draft release, and it checks
   the tag archive again. The draft notes carry the fetch
   command, the package hash, the changelog section, and the release record:
   source commit, Zig version, the gates run, and a link to the run that
   passed them.
3. Review the draft, then dispatch **`publish`**. It publishes the draft as the
   Latest release.

Releases are never cut from an unmerged branch or from any commit but the head
of `main`; the workflow refuses both, including when `main` moved while the
gates or the approval were running. A tag that already exists and points
elsewhere is a hard failure — never move it. Rerunning `stage` for the same
commit is safe: it reuses the tag and rewrites the draft. The workflow refuses
to modify a published release.

`stage` and `publish` run in the `release` environment.

### Package release gates

`Package release` runs all of these on the exact commit it tags:

- `Build` and `Execution spec tests`, the same workflows that run on every
  push to `main`. `Build` includes the C API tests on Linux and macOS, where
  the installed archives are also linked with Apple's toolchain, and the
  downstream consumer job, which builds `examples/` through path
  dependencies;
- `zig build ci`, which includes `c-api-test`, and `zig build c-api`;
- `zig build ssz-bench -- --help`, a core-less consumer inside the checkout;
- the `pkg/rlp`, `pkg/mpt`, and `pkg/ssz` harness tests;
- the package consumer gate, `.github/scripts/package-consumer.sh`: it
  archives the commit with `git archive`, fetches it with `zig fetch` into a
  fresh cache, and builds `examples/` and `.github/package-consumer/coreless`
  against it. The core-less consumer must fetch no native provider. A path
  dependency, as the checkout's `examples/` and `pkg/ssz/bench` use, bypasses
  `.paths`, so only this gate checks the allowlist.

To run them before dispatching:

~~~sh
.github/scripts/package-release-check.sh X.Y.Z /tmp/changelog.md
zig build ci -j2 --summary all
zig build c-api ssz-bench --summary all -- --help
(cd pkg/rlp && zig build test)
(cd pkg/mpt && zig build test)
(cd pkg/ssz && zig build test)
.github/scripts/package-consumer.sh HEAD /tmp/evmz-consumer
~~~

Additionally, when the corresponding code changed:

- RLP: `zig build fuzz-rlp`;
- MPT: `zig build fuzz-mpt` and the pinned TrieTests;
- SSZ: pinned consensus SSZ conformance beyond the lane `Execution spec
  tests` runs;
- execution or fork behavior: the applicable full-fork EEST lanes beyond the
  ones `Execution spec tests` runs;
- guest code or guest ABI: a guest release, which has its own gates.

## Guest releases

A guest release is a backend artifact set identified by its bytes, not a Zig
package.

A guest build can compile a router for one or more known stateless schemas. A
released guest pins its accepted schema set explicitly; the current production
policy pins one schema and specification per backend artifact. Each backend's
evidence record, not the tag alone, states what the artifact accepts and what
corpus it passed.

Three identities serve different purposes:

- the accepted **schema ids** select wire decoders, but do not by themselves
  prove the complete input/output contract;
- each backend's **ELF SHA-256** identifies its exact released bytes;
- each backend's **verification key** identifies the corresponding proving
  program and must be generated from those verified bytes.

### Guest tags

~~~
guest-<track>@vX.Y.Z[-rc.N]
      └ track ┘ └ fixture release ┘
~~~

The version is not evmz software semver. It mirrors the complete authoritative
fixture release: `guest-<track>@vX.Y.Z` means the guest passed
`tests-<track>@vX.Y.Z`. The workflow derives that fixture release from the tag
and requires each backend's evidence to record exactly it, so a tag cannot
name fixtures the guest did not pass. An `-rc.N` suffix records artifact
qualification without changing that compatibility coordinate. The fixture
publisher owns all three version components; evmz does not use minor or patch
to number its own iterations. RCs may advance while qualifying one fixture
line, but each tag is immutable and there is only one unsuffixed final tag for
that line.

A guest track offers **no compatibility guarantee at any bump**: upstream
publishes every `tests-*` release as a pre-release because the specification
itself is unstable. The evidence record — not the version — is the
authoritative statement of what a given ELF proves.

This convention does not define future stable guest versioning. Adopt an
evmz-owned artifact version only when a stable compatibility promise requires
one, and update this policy explicitly rather than changing the meaning of the
existing tag syntax.

### Cutting a guest release

`Guest release` maintains a mutable draft. Dispatch the intended tag once per
backend with mode `stage`. ZisK, SP1, and OpenVM qualification, key
generation, and signing may run in parallel. Mode `qualify` runs the same
qualification and fixture check without key generation, signing, or touching
the draft.

Each run first checks the tag grammar, then calls `Guest benchmark` for its
backend and checks that the evidence's fixture release matches the tag. A
`stage` run then verifies the strict evidence and tested ELF hash, generates
the VK, and signs the ELF, VK, and `backend-<backend>.json`. The manifest
records the qualification run, source commit, exact digest-pinned keygen image,
compatibility identity, and SHA-256 of the ELF, VK, evidence, and report. Its
`.minisig` file is the completed-slot marker and covers the evidence and report
through their recorded hashes.

The workflow serializes only the final draft update, so concurrent runs cannot
mutate the release at the same time. The first update uses the requested
remote Git tag, creating it at its qualified source commit if absent, then
creates the draft from that verified tag. The tag is a fixed release anchor;
later backend runs record their own source commits.

Rerunning a backend removes that slot's manifest signature first, replaces its
draft assets, and uploads the new signed manifest last. A failed replacement
therefore leaves the slot visibly incomplete and another run can repair it.
The upload checks every other completed slot's signature and requires the same
schema and corpus identity. It also rebuilds the draft notes with the current
status and provenance of all three slots.

Once all three slots are signed, review the draft, then dispatch the tag with
mode `publish` (the backend input is ignored). It verifies all three signed
manifests against the release key and their shared identity, rewrites the
notes without the draft instructions, and publishes: an `-rc.N` tag as a
pre-release, a final tag as a full release, and either one with Latest left on
the package release. Publication is the immutability boundary. The workflow
refuses to modify a release after publication. Repository-level immutable
releases add server-side enforcement; see [Repository settings](#repository-settings).

Qualification commits may differ because backend integration and release
tooling can advance independently. Each manifest and evidence record still has
to name the commit that produced its exact ELF. None of these commits need
descend from `main`, which permits explicitly dispatched special builds without
weakening artifact provenance. One tag identifies the shared guest
compatibility version, while every backend artifact remains separately
addressable through `ere-guests`' `artifacts[]` entries.

## Historical tags

| Tag | Meaning |
| --- | --- |
| `rlp-v0.1.0`, `ssz-v0.1.0` | subtree-era package releases, with the `release/rlp` and `release/ssz` branches |
| `guest-v0.1.0-rc.0` | first guest release, predating guest tracks |
| `guest-glamsterdam-devnet@v8.1.1-1`, `glamsterdam-devnet@8.1.1-1` | rebuilt guest outside today's grammar |

These tags, their GitHub releases, and the release branches stay reachable for
existing consumers. Never retarget, advance, or delete them, and never create
new package-prefixed tags. The `guest-glamsterdam-devnet@v8.1.x` releases
carried `tests-zkevm@v0.8.x` corpora, before the workflow checked the fixture
release against the tag; their evidence records are authoritative.

## Repository settings

These settings back the workflows and are changed only by the owner:

- required reviewers on the `release` environment, so `stage` and `publish`
  wait for approval;
- a tag ruleset that blocks updating and deleting `v*` and `guest-*` tags;
- immutable releases, deferred until the first package release: enable them
  before `publish` for `v0.1.0`.
