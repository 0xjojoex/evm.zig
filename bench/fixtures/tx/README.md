# Transaction fixtures

State tests from EVM2's benchmark suite (`data/*.json`, revision
`bba1378716f8721fb5b490b8598de42c7b3f865b`), licensed MIT OR Apache-2.0. Each
file holds one transaction on one fork with its expected post-state root.
`bench/src/tx_fixture.zig` runs them; see the lane table in `bench/README.md`.

The files are copied unchanged, except that the `"currentChainID": "0x1",` env
line is removed where present: evmz's state-test parser rejects that key, and
`0x1` is already its chain ID.
