# Transaction fixtures

State tests from EVM2's benchmark suite (`data/*.json`, revision
`1f79389deb300aa8b3257ade03c7e773ee865fc3`), licensed MIT OR Apache-2.0, copied
unchanged. Each test is one transaction on one fork with its expected post-state
root; the `precompile-*` files hold several tests each. EVM2's mainnet replay
(`data/*.bin.zst`) is not included. `bench/src/tx_fixture.zig` runs them, one
benchmark per test key; see the lane table in `bench/README.md`.
