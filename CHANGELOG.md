# Changelog

All notable changes to the evmz package — every module it exports, and the
build options it accepts — are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and
the package uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Releases follow [the release policy](https://github.com/0xjojoex/evm.zig/blob/main/RELEASING.md).

`pkg/rlp/CHANGELOG.md` and `pkg/ssz/CHANGELOG.md` are closed records of the
`0.1.0` subtree releases.

## [Unreleased]

### Added

- `wasm32-wasi` with the `tail_call` CPU feature is a supported target, with
  every precompile on its native provider and the C API; CI runs the unit,
  package, and C API tests under wasmtime. Gas results match 64-bit targets.
  Other wasm targets, and wasm32 without `tail_call`, fail at configure time
  unless `core = false`. A wasm32 C API host also links
  `-lnative-precompiles`. wasm modules build without the stack protector,
  which LLVM cannot combine with wasm tail calls. LLVM 22 miscompiles byte
  swaps wider than 64 bits that are not whole 64-bit words on wasm, so
  `uint256.fromBytes` swaps 64-bit words and CI rejects a wasm build whose IR
  contains such a swap. Code a consumer compiles into the same module is not
  covered.
- Full-block replay over a custom spec and chain.
  `stateless.RevisionValidatorFor(revision, spec, Chain, options)` validates a
  block from a witness on `revision`'s header lineage (Prague or Osaka) while
  executing `spec` and `Chain`, such as a chain's `eth.osaka.extend(...)` with
  its own fee routing; `RevisionValidatorWithOptions` calls it with
  `ethereum_chain`. A spec with native contracts takes its instance through
  the `native_contract` field of the validator's `ValidationOptions`
  (`stateless.ValidationOptionsFor(NativeContract)`), where it is required,
  and of `eth.block_stf`'s inputs, where a missing one returns
  `error.MissingNativeContract`. Experimental.
- `VmWithChain(spec, options, Chain)` compiles a VM whose transactions are a
  chain's own, and `ethereum_chain` is the default `VmType` uses.
  `Chain.Transition(Engine, Ethereum)` returns the chain's `transact`; it
  usually calls `Ethereum.prepare`, adjusts the settlement plan (an extra
  upfront fee, a different fee recipient), calls `Ethereum.transactPrepared`,
  and may then credit balances, such as the base fee to a vault, inside the
  same transaction. `Chain.Transaction` may replace `transaction.Transaction`,
  such as with a union of Ethereum transactions and deposits, and
  `Chain.Output` may extend the transaction result, such as with a deposit
  nonce. Such a chain declares `gasLimit`, `blobGasUsed`, and
  `encodeReceipt`, which receives the chain's output.
  `eth.block_stf.Bind` folds its blocks through `applyAssumeDecoded` over
  `eth.block_stf.DecodedFor(Transaction)`, so the chain's transactions and
  receipts reach the transactions root, receipts root, state root, and gas
  used without any chain rule in evmz. Experimental.
- A chain may settle its blocks at their end: `Chain.deferred(tx, env)`
  holds transactions back from the payload fold and its block-gas precheck,
  and `Chain.finalize(context)` runs them in body order through the same fold,
  between state edits such as a balance move or a system contract upgrade,
  before withdrawals and the spec's end-of-block system calls. A system call
  needs no new primitive: the chain's transition opens the transaction and
  runs the call with `beginExecution` and `runPayload`. `eth.block_stf.Status`
  gains `chain_rule_violation` and `deferred_transaction_unconsumed`.
  Experimental.
- `crypto.bls.SecretKey`: BLS signing over blst for tests, simulators, and
  devnets that play validators: `fromSeed` (IETF `KeyGen`, as EIP-2333's
  master key), `publicKey`, `add` (so one `sign` with a committee's summed
  key gives its aggregate signature), `sign`, and `zero`; `format` prints it
  redacted. Native profile only. Experimental, with no compatibility promise;
  verification does not use it.
- A native-contract type may declare `pub fn warm(Address) bool`. An active
  address for which it returns `false` uses the transaction access list like
  any account: cold on first touch, warm afterwards, and journaled across
  reverts. Types that do not declare it keep every native address warm.
  Experimental, like the rest of the native-contract hook.
- `eth.ExecutionHeader.encodeShapeAlloc`, `encodedShapeLen`, and `shapeHash`
  encode and hash a header by its wire shape alone, for chains that share the
  header layout but not Ethereum's header rules. `validateShape`, which they
  run, only requires the set optional fields to be a contiguous prefix of the
  canonical order; it applies no revision surface and no `extra_data` limit,
  so the caller validates the header first. `validate`, `encodeAlloc`,
  `encodedLen`, and `hash` are unchanged and still reject `extra_data` longer
  than 32 bytes. Experimental.
- `eth.ExecutionHeader.decodeShape` decodes the RLP that `encodeShapeAlloc`
  writes: one canonical list of the 15 base fields followed by up to 8
  optional fields, which fill the optional fields in canonical order. It
  rejects non-canonical RLP, a 24th field, and bytes after the list, so
  `encodeShapeAlloc` of the result reproduces the input and `shapeHash` is its
  Keccak-256. It applies no chain rule and borrows `extra_data` from the input;
  the caller runs `validate` or `validateShape` next. Experimental.
- `eth.block_rules.nextBaseFeeWith` derives a child base fee with EIP-1559's
  formula and rounding under an `eth.block_rules.BaseFeeParams` elasticity and
  denominator, for chains that tune them. It returns `null` when either is
  zero. `nextBaseFee` now calls it with `BaseFeeParams.ethereum` and returns
  the same results as before. Experimental.
- `Executor.discardAcceptedKeepingRows` and `State.discardAcceptedKeepingRows`
  discard accepted changes like `discardAccepted`, but keep every row loaded
  from the reader and reset it to its parent value, so the next attempt on the
  same parent skips the reader for those rows. The caller must keep the reader
  serving that same parent state; nothing checks it. Kept rows are never
  evicted, and each discard resets all of them. Worlds without
  `resetRowsToParent`, which `state.OpenWorld` adds, drop their rows as before.
  Experimental.
- `crypto.digestEql` compares two 32-byte digests, and `crypto.DigestContext`
  is a hash-map context for digest keys that uses a digest's first 8 bytes as
  its hash.
- `InMemoryPreparedPool.getOrPrepareAssumeHashed` is `getOrPrepare` for bytes
  the caller already authenticated: safe builds assert that they hash to the
  key, and other builds skip the hash.

### Changed

- `eth.block_stf.Bind` over an engine with native contracts, or over a
  chain with its own transaction or output type, now binds validation only:
  `produce`, `produceAssumeDecoded`, and `BalExecutor` are absent, a chain
  type also has no raw `apply`, and `Bind(...).BlockInput` carries the
  engine's `native_contract` type. Ethereum engines are unchanged.
  Experimental.
- `transactInBlock` and `transactInBlockWithPrelude` on `Vm.Program` types take
  the transaction input as `*const Input` instead of by value, which removes a
  copy of the input on every transaction. Callers pass `&input`.
- `native-keccak` defaults to the new `.auto`, which selects XKCP on `x86_64`
  and macOS `aarch64` and `std` Keccak everywhere else, including Linux
  `aarch64`, where XKCP's SHA3-instruction lane is half as fast as `std` on
  Neoverse-V2. An explicit `.xkcp` or `.std` is always honored; `.xkcp` now
  fails the build on an architecture without an XKCP build instead of
  silently falling back to `std`. `profile = .zkvm` still ignores the option.
- `PreparedCodeBackend.admit` and `admitIndexed` receive bytes that already
  hash to `code_hash`, because the executor passes a `state.CodeView` the
  state layer authenticated, so `eth.BlockPreparedCode` and the executor's
  pool no longer hash code again on admission. Safe builds assert the hash;
  in other builds, a reader that sets `loadCodeValidatesHash` but serves other
  bytes leaves the wrong prepared code cached under that hash. `Reader.loadCode`
  now asserts the hash in safe builds when the flag is set.
- `MemoryStore.reader()` sets `loadCodeValidatesHash`: the store checks code
  against its hash when it is stored, so loading it no longer hashes it again.
- The native BN254 backend no longer needs a C++ runtime: mcl builds in its
  standalone mode, and the pairing check batches 16 pairs on the stack instead
  of allocating. A C API host links `-levmz -lblst` with a C toolchain and
  no longer needs `-lc++`. Native binaries and modules link libc++ only with
  `-Dmcl-jit`, whose JIT still needs it.

### Fixed

- `evmz --version` and `evmz-eest --version` report the package version from
  the root `build.zig.zon` instead of a hard-coded `0.0.0`. The new
  `version-check` step, which `ci` runs, and the EEST runner's tests compare
  both outputs with the manifest.
- Builds for `x86_64-macos` with the default `native-keccak` (or an explicit
  `.xkcp`) no longer fail to assemble XKCP's AVX2 and AVX-512 lanes for Mach-O.

## [0.1.0] - 2026-11-30

The first release of evmz as one Zig package. It exports `evmz`, an EVM
execution engine specialized per fork at compile time. It covers Frontier
through Osaka (`eth.stable`, the `Evm` default) and the Amsterdam devnet fork
(`eth.latest`), and validates blocks statelessly from execution witnesses. The
package also exports `rlp`, `mpt`, and `ssz`, which `-Dcore=false` builds
without native dependencies. It requires Zig 0.17.x.

[`RELEASING.md`](https://github.com/0xjojoex/evm.zig/blob/main/RELEASING.md)
says which declarations and build options are stable. Experimental and subject
to change in any release: the C API (`zig build c-api`, ABI version 3, matched
exactly through `evmz_abi_version()`), forks not yet on mainnet, the MPT
witness lane, block access list validation, and native contracts and custom
precompiles.

The entries below record the changes since the `rlp-v0.1.0` and `ssz-v0.1.0`
subtree releases and for consumers that pinned a commit of `main`.

### Package

- Requires Zig 0.17.x. Mise and CI pin 0.17.1. Optimization modes use
  `debug`, `safe`, `fast`, and `small`; update build commands from `ReleaseFast` to `fast`
  (and the corresponding names for other modes).

- evmz is released as one Zig package at the repository root. `rlp`, `mpt`, and
  `ssz` ship at the package version instead of being split into standalone
  package trees, and unreleased entries from their changelogs move here.
- `-Dcore=false` exports `rlp`, `mpt`, and `ssz` without configuring the EVM
  core, and the native precompile dependencies (ckzg, blst, mcl) are lazy, so a
  module-only consumer fetches no C sources.
- Removed the subtree split script and its workflow. The published
  `rlp-v0.1.0` and `ssz-v0.1.0` tags and their release branches stay reachable.
- Package releases (`vX.Y.Z`) go through the `Package release` workflow, which
  reruns the build and execution-spec workflows, the C API on Linux and macOS,
  and a consumer that fetches the archived commit before it tags `main`'s head.
  Guest releases accept only `guest-<track>@vX.Y.Z[-rc.N]` tags whose version
  matches the fixture release the guest passed, publish through the workflow,
  and are never marked Latest.
- Retained unpublished `0.0.0` package harnesses for focused tests, fuzzers,
  benchmarks, and dependency-boundary checks. Root consumers and releases use
  only the root package identity and version.
- Consolidated guest evidence into the existing `zkevm` command and one
  `evidence.json`, removed the dormant SP1 workflow branches and Python report
  stage, and made guest releases promote one explicit strict-run artifact.
  Fixture roots travel in the resolved corpus manifest, and the `rev8` scan
  joined `check-guest-elf`.
- Updated ERE platform providers and all release images to `v0.20.0`,
  including SP1 verifier exit-code validation and verifier archive linking fixes.
  SP1 now uses upstream `v6.9.0`, which includes the standards-conformance fixes,
  replacing the temporary fork patch. OpenVM retains `v2.1.0-preview` and adopts
  ERE's `openvm-accelerators` provider and matching host revision; ERE's platform
  now exports the guest `read_input`/`write_output` ABI, so the repo-owned bridge
  is gone.
  Updated the ZisK guest and execute-only host to `v1.4.0-alpha` at its exact
  source commit with the `zisk-4.1.0` toolchain. The guest follows ZisK 1.4's
  memory map: ROM at `0x90000000`, and `-Dguest-zisk-ram-bytes` defaults to an
  envelope ending at ZisK's heap top, `0xBFFC0000`, below the library scratch RAM;
  a larger envelope fails to link. The host reports a nonzero guest exit code
  apart from a trap.
  ZisK releases require fresh guest qualification and Blake3 key generation.
  The provider retains unaligned scalar-memory lowering; nonzero guest returns
  propagate through the host protocol.

- Pinned the zkEVM fixture corpus to `tests-zkevm@v21.0.7`. Stateless wire v1
  now merkleizes `NewPayloadRequest` and `StatelessValidationResult` as progressive
  containers and caps `versioned_hashes` at 4096, matching the Gloas/EIP-8025
  consensus types; the serialization is unchanged but `new_payload_request_root`
  and the output root change. Witness trie reads and deletion collapses now reject
  a node that does not fit a 32-byte secured key wherever they reach it.
- Updated the execution fixture corpus to `tests@v21.0.3`.
- `zig build c-api` installs `libevmz.a`, `libblst.a`, and
  `include/evmz/evmz.h`: a C session ABI (version 3) that executes transactions
  and system calls against state the host serves through callbacks, with an
  owned result per execution that the host accepts or discards. It is
  experimental and outside the compatibility surface. `-Dc-api-revisions=recent|all`
  picks the compiled revisions (default `recent`: Cancun, Prague, `.stable`,
  `.latest`). A host links `-levmz -lblst -lc++`; `zig build c-api-test` runs
  its tests, and with `EVMZ_STATE_FIXTURES=<directory>` runs a tree of EEST
  state fixtures through the ABI. CI runs `c-api-test` on Linux and macOS.
- The C API names a hard fork a revision: `EVMZ_REVISION_*`,
  `EVMZ_UNSUPPORTED_REVISION`, `evmz_revision_supported`, and the
  `-Dc-api-revisions` build option replace `EVMZ_FORK_*`,
  `EVMZ_UNSUPPORTED_FORK`, `evmz_fork_supported`, and `-Dc-api-forks`, with the
  same numbers. `EVMZ_REJECTION_TYPE_*_TX_PRE_FORK` keeps its name.
- `evmz_session_execute` returns `EVMZ_INVALID_ARGUMENT` for a typed
  transaction with `has_chain_id == 0`; only a legacy transaction may be
  unprotected.
- Native artifacts keep frame pointers in `debug` and `safe` builds and omit
  them in `fast` and `small`; `safe` builds used to omit them.
  `-Dframe-pointers=<bool>` overrides the default. zkVM guests still omit them
  in every release mode.

### EVM

Added

- `crypto.secp256k1`: keys, RFC 6979 recoverable signing, verification, and
  raw-x ECDH over libsecp256k1 behind a seeded, allocator-backed `Context`,
  so a node built on evmz shares one curve implementation with the EVM
  instead of linking its own. Native profile only.
- `crypto.bls`: consensus-layer BLS verification over blst (validated
  `PublicKey`, an `Aggregate` of keys, and `verify` with the
  proof-of-possession ciphersuite), which together make `FastAggregateVerify`
  for light clients. Native profile only.
- `crypto.bls.PublicKey.toCompressed`: the 48-byte encoding back from a
  validated key, so a light client can store the keys it holds decompressed.
- `state.OverrideReader`: a `state.Reader` that answers some accounts from
  caller overrides and the rest from a parent reader, for simulations with
  `eth_call`-style state overrides: balance, nonce and code by field, storage
  replaced (`state`) or patched (`stateDiff`). Overrides are parent values, so
  the state machine treats them as where execution started. Experimental, with
  no compatibility promise.
- `transaction.signed`: signed EIP-2718 envelopes for every transaction kind
  (legacy with its encoded `v`, access list, dynamic fee, blob without the
  sidecar, and set code with each authorization's signature).
  `Envelope.encode`/`encodeAlloc` write the canonical bytes whose keccak is the
  transaction hash, and `Envelope.decodeAlloc` reads them back with every
  signature kept, which `transaction.raw` drops. Experimental, with no
  compatibility promise.
- `CompileOptions.transaction_journal`: an embedding-owned journal whose
  checkpoints pair with EVM checkpoints, so state kept outside the EVM rolls back
  with it. See `examples/transaction_journal.zig`.
- `TxExecutionResult.frame_halt`: how the root frame halted, or null when no
  root frame ran (a precompile target, or a transaction included without
  executing).
- `TxExecutionResult.cause`: why the execution ended with its status, which
  `frame_halt` cannot say for a create that fails after its frame returned.
- `ResultGas.execution_refund`: the EVM refund counter after the fork's refund
  cap. `returned` remains the unused gas returned to the payer.
- `ResultGas.spent`: the gas spent before refunds and floor rules. When the
  calldata floor sets `used`, `used + execution_refund` is more than this.
- `execution.RootExecutionInit`: per-root entry mode for multi-root sessions.
  `.charge_call_target` charges the target's warm or cold access from the root's
  gas instead of warming sender and recipient, and `is_static` runs the root
  read-only. These are the frame-entry rules of EIP-8141. A charged root whose
  sender cannot fund its value fails in preparation having paid only the
  target's access, before any delegation is resolved, and still records the
  target's access for the block access list.
- Blockchain fixtures on EEST's timestamp transition networks
  (`<From>To<To>AtTime<N>k`, such as `PragueToOsakaAtTime15k`) run: each
  block executes under the fork its timestamp selects, with that fork's blob
  schedule. `fixtures.Network` parses the name, and `fixtures.parseFork` keeps
  EEST's fork spelling.

Changed

- `Evm` is now `Vm(eth.stable)`, the latest fork on Ethereum mainnet
  (Osaka), instead of `Vm(eth.latest)` (Amsterdam). Use `Vm(eth.latest)` for
  the newest fork evmz implements. `eth.stable` is exported next to
  `eth.latest`.
- Removed the root `Interpreter`, `Executed` and `Outcome` aliases, which
  named the latest fork's types; use `Vm(spec).Interpreter`, `.Executed` and
  `.Outcome`, and `execution.Status` for the frame status. `evmz.Transaction`
  is `transaction.Transaction`, which every fork shares.
- `ResultGas.refunded` is `ResultGas.returned`, and the C header's
  `evmz_result_gas.refunded` is `returned`, so the unused gas given back to
  the payer no longer reads like `execution_refund`. The C layout and ABI
  version are unchanged.
- One verb for keeping a result: `Executed.retain` and `.retainResult` are
  `accept` and `acceptResult`, `Executor.retainStateTransition` is
  `acceptStateTransition`, and a transaction journal's `retainTransaction`
  hook is `acceptTransaction`, matching the C ABI's `evmz_session_accept` and
  the Executor's `acceptedChanges`.
- Removed `eth.BlockSTF`; use `eth.block_stf`. `src/Interpreter.zig` is now
  `src/interpreter.zig`; `evmz.interpreter` is unchanged.
- `evmz.t` exists only in test builds, `stateless.testing` is documented as
  internal, and the package no longer exports the `fixtures`, `statetest` and
  `blocktest` modules.
- `RELEASING.md` defines the stable, experimental and internal tiers, the
  public build options, and the patch-versus-minor rules. The native-contract
  hook (`Spec.native_contract`, `execution.NativeContract*`, `NativeContext`)
  and `precompile.Spec.custom` are experimental.
- Program `Context.beginRootSession` takes an `ExecutionScopeInit`, so a
  session's warm set is applied once. `Context.runRoot` takes a
  `RootExecutionInit` in its place and returns the root's `log_range` alongside
  its stage and result; `LogBuffer.View.slice` reads it.
- `execution.FrameHalt.success` is split into `.stop`, `.returned`, and
  `.selfdestruct`. Replace a match on `.success` with all three, or compare
  `halt.status() == .success`.
- `transaction.AuthorizationTuple` is `transaction.RecoveredAuthorization` and
  carries only `chain_id`, `target`, `signer`, and `nonce`. The executor no
  longer re-checks signature scalar ranges, so an edge that builds
  authorizations from raw signatures must call
  `eip7702.authorizationSignatureShapeValid`, drop a failing tuple, and still
  count it in `authorization_count`. The RLP decoder already does.
- `state.OpenWorld` no longer hashes parent code a second time when it first
  caches it. The recheck now runs only in `debug` and `safe` builds: the
  reader, or `seedAccount`, has already checked the hash. `fast` and `small`
  builds used to pay for one keccak of the full code, per contract, on its
  first load in each world.
- A checked system call whose contract has no code fails with the new executor
  error `SystemContractEmpty`, and the block STF reports it as
  `Status.system_contract_empty` instead of `system_contract_failed`, which
  now means only a call that ran and failed. This matches EEST's
  `SYSTEM_CONTRACT_EMPTY` and `SYSTEM_CONTRACT_CALL_FAILED`.
- libsecp256k1 is the only native secp256k1 provider and is always fetched
  for native builds. `-Dnative-secp256k1` is removed; the std recovery path
  survives only as a test oracle. Native builds already compile C for the
  precompiles, so no consumer loses a C-free configuration.
- Native contracts are renamed for the tier, and their code is selected at
  compile time. `Spec.reentrant_native_contract` is `Spec.native_contract`, a type
  that declares `active` and `execute(self, ctx, call)`. `ReentrantNativeContractRuntime`
  and its vtable are gone: the executor option `native_contract` binds an instance
  of that type, and an active address without one fails with `MissingNativeContract`.
  `ReentrantNativeContractCall` is `NativeContractCall` and `NoReentrantNativeContracts`
  is `NoNativeContracts`.
- Native contracts no longer receive a `Host`. `ctx` is the executor's
  `NativeContext`: journaled state, logs, and `addBalance`/`subtractBalance` for
  issuance, with no call. An entry returns a `NativeContractStep`: `.done`, or
  `.call` with one CALL-family child. The executor runs and settles the child, then
  enters the native again, so native recursion no longer uses the Zig stack.
  `ReentrantNativeContractResult` is gone; gas lives in the executor-owned
  `NativeContractLedger`. See `doc/native-contracts.md`.
- Native effects respect static context, and a failed activation unwinds state gas
  and drops refunds like a failed bytecode frame. `@TypeOf(ctx).spec` is the
  executor's own spec, so native pricing follows `Spec.extend` overrides.
- System-call entry rejects native targets with `NativeSystemCallUnsupported`.
- `transaction.blob.BlobSchedule.max_per_transaction` is `?u64`, and null on
  Cancun and Prague, where a transaction may carry as many blobs as the block.
  A runtime `BlobParams.max` above the fork's own now raises the transaction's
  limit with it on those forks; the limit used to stay at 6 and 9. From Osaka
  the EIP-7594 cap is unchanged. A custom spec that set the field to its
  `max` can pass `null`.
- `eth.block_stf.CommitOutput.mpt_nodes` (also `stateless.CommitOutput`) is
  `nodes`, so the field name does not change when another state commitment,
  such as EIP-8297's binary tree, is supported. Its type stays
  `eth.trie.NodeUpdates` for now.
- `stateless.ValidatorWithOptions` and `stateless.RevisionValidatorWithOptions`
  take `stateless.CompileOptions` instead of `executor.CompileOptions`; pass
  `.{ .vm = options }`. Validator-level choices, such as the state commitment,
  can then be added without changing the signature.
- The MPT witness lane is documented as experimental, with no compatibility
  promise: the state-trie parts of `eth.trie`, `eth.commit`,
  `stateless.WitnessReader`, `Backend.fromWitness`, the type of
  `eth.block_stf.CommitOutput.nodes`, the trie-key accessors of
  `eth.bal.ClaimPlan`, and the commit-view contract (`state.checkCommitView`
  and `WorldState.CommitView`: trie order, `accountTrieKey`, `storageTrieKey`,
  `parentAccount`). The ordered roots in `eth.trie` and the stateless
  validator entry points are unaffected.

Removed

- `SelfDestructPolicy.reset_nonce`. SELFDESTRUCT preserves the contract nonce
  until transaction finalization, so reinvoked CREATE uses the correct address
  and a reverted frame restores its nonce increment.
- `error.TraceIndexOverflow` from `executor.errors.Error` and the trace tape.
  Every raising site was unreachable by construction (`pc`, `memory_size`, and
  `stack_len` are EVM-bounded; step counts are memory-bounded), so the
  narrowing is now a plain `@intCast`.
- `eth.trie.Proof`, `eth.trie.proof`, `eth.trie.cachedProof`, and
  `eth.trie.ProofCache`. Nothing in evmz used them, and their arbitrary-key
  lookup reported a malformed secured-trie node as an absent key. Read witness
  state through `eth.trie.WitnessCatalog`, or call `mpt.WitnessIndex.lookup`
  directly for arbitrary keys.

### RLP

Added

- `decodeInto`/`decodeIntoAs` decode a nonallocating value directly into
  caller-owned storage, leaving the destination undefined on failure.
- `listEncodedLen` sizes a list from its payload length, so callers can reserve
  exact output storage before encoding.
- `Optional(InnerCodec)` encodes `null` as the empty byte string, and `?T` now
  infers it whenever the inner codec can never encode that same empty byte
  string. Codecs report the property with `pub const may_encode_empty`, which
  defaults to `true` for codecs that stay silent.
- `Cursor.peek`/`Decoder.peek` parse the next item without consuming it or
  charging the decode budget.

Changed

- Simplified encoding to reduce cycles.

Removed

- `OptionalFixedBytes(N)`. `?[N]u8` infers the same codec, and
  `Optional(FixedBytes(N))` spells it explicitly.

### MPT

First appearance of the module; it had no subtree release.

Added

- Structural Ethereum Merkle Patricia Trie primitives: canonical roots, proof
  verification against a sealed witness, and sparse updates over raw byte keys.
- Caller-owned allocator policy, so guests can use fixed or bump allocation.
- Caller-supplied Keccak-256 execution context for native and zkVM backends,
  with a stdlib default.
- Verified against the official `ethereum/tests/TrieTests` corpus.
- Authenticated witness catalog (`Catalog`, `Trie.catalogBuilder`): immutable
  topology linked once from a sealed witness index, then served without
  hashing, index search, allocation, or RLP decoding. Hashed children absent
  from the witness stay opaque authenticated references.
- Catalog-backed sparse updates (`updateCatalog`, `updateSortedCatalog`, and
  their `Batch`/`WithWorkspace` forms) over a reusable
  `CatalogUpdateWorkspace`.
- Block-local stateless mutation and commit (`updateStatelessCatalog`,
  `StatelessWorkspace`, `StatelessUpdate`): mutable occurrences are created
  only for selected paths, untouched children stay authenticated references,
  and one post-state root is recomputed bottom-up.
- Allocation-free fixed-32-byte-key batch binding (`fixed_key.bindSorted`),
  walking integer links over an authenticated catalog and sharing prefixes
  between sorted state and storage keys.
- `IndexedNodes.allocationBytes` reports bytes retained by an owned index, so
  guests can budget fixed or bump allocation.

Changed

- Lazily materialize hashed branch children.
- Borrow sparse branches during encoding and updates.
- Decode only the selected proof branches.

### SSZ

Added

- Borrowed SSZ views and packed bitfields.
- Borrowed Merkle child roots on the `hash_tree_root` path.

Changed

- Consolidated borrowed decoding onto a single codec surface.
- `Mapped` takes its mapping as a namespace type with `pub fn toWire`/`fromWire`
  instead of a struct of function pointers, so one `WireMapping` declaration now
  serves both `ssz.Mapped` and `rlp.Mapped`.
