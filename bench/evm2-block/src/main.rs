//! EVM2 side of the mainnet block replay.
//!
//! Each fixture is one block or one range captured by `evm2 capture` (an EEST
//! blockchain test whose `pre` is the prestate-tracer union of the accounts and
//! slots the blocks touch). This times exactly what EVM2's `blockchain_replay` bench
//! (`crates/cli/benches/evm/mainnet.rs`) times: `execute_blockchain_test_case_on`
//! over a fresh clone of the in-memory pre-state, with the clone outside the
//! timed region. A first untimed run must pass with sender recovery and the
//! receipts-root check on.
//!
//! The defaults match the evmz runner's, so the two compare as run.
//! `--checks receipts` (the default) builds the receipts trie and bloom in the
//! timed run, which the evmz `prestate` lane always does; `--checks none`
//! matches EVM2's bench (no receipts root, no bloom).
//!
//! `--code cold` (the default) rebuilds the pre-state before each repeat
//! (outside timing), so jump analysis runs inside the timed block, like evmz's
//! `--code cold`. `--code warm` is EVM2's bench: every clone of the pre-state
//! shares its `Arc`'d bytecode, whose jump table and hash are `OnceLock`s, so
//! after the first run each repeat sees analyzed code.

use evm2_eest::{
    BlockchainTestExecuteConfig, BlockchainTestNoopHook, blockchain_test_pre_state,
    execute_blockchain_test_case_on,
};
use std::{env, hint::black_box, path::PathBuf, time::Instant};

fn main() -> Result<(), String> {
    let mut repeats = 10usize;
    let mut warmups = 2usize;
    let mut receipts = true;
    let mut cold_code = true;
    let mut paths = Vec::new();
    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--repeats" => repeats = parse(args.next())?,
            "--warmups" => warmups = parse(args.next())?,
            "--code" => match args.next().as_deref() {
                Some("warm") => cold_code = false,
                Some("cold") => cold_code = true,
                other => return Err(format!("--code warm|cold, got {other:?}")),
            },
            "--checks" => match args.next().as_deref() {
                Some("none") => receipts = false,
                Some("receipts") => receipts = true,
                other => return Err(format!("--checks none|receipts, got {other:?}")),
            },
            _ => paths.push(PathBuf::from(arg)),
        }
    }
    if paths.is_empty() || repeats == 0 {
        return Err("usage: evm2-block-replay [--checks none|receipts] [--code warm|cold] [--repeats N] [--warmups N] <capture.json>...".into());
    }

    println!("engine,checks,code,block,txs,gas_used,repeats,min_us,median_us,max_us,mgas_per_s");
    for path in paths {
        let suite = evm2_eest::read_blockchain_fixture(&path)
            .map_err(|err| format!("{}: {err}", path.display()))?;
        let (name, case) = suite.0.first_key_value().ok_or("fixture has no case")?;
        let pre_state = blockchain_test_pre_state(&path, name, case).map_err(|err| err.to_string())?;
        // A multi-block capture replays its blocks in order on one database, so
        // it reports as one row: the range, and its total transactions and gas.
        let mut numbers = Vec::with_capacity(case.blocks.len());
        let (mut gas_used, mut txs) = (0u64, 0usize);
        for block in &case.blocks {
            let header = block.block_header.as_ref().ok_or("block has no header")?;
            numbers.push(header.number.saturating_to::<u64>());
            gas_used += header.gas_used.saturating_to::<u64>();
            txs += block.transactions.as_ref().map_or(0, Vec::len);
        }
        let (first, last) = (numbers.first().ok_or("fixture has no block")?, numbers.last().unwrap());
        let number = if first == last { first.to_string() } else { format!("{first}-{last}") };

        let checked = BlockchainTestExecuteConfig { compare_receipt_root: true, ..Default::default() };
        execute_blockchain_test_case_on(&path, name, case, &mut pre_state.clone(), checked, &mut BlockchainTestNoopHook)
            .map_err(|err| format!("block {number} check run: {err}"))?;

        let timed = BlockchainTestExecuteConfig {
            validate: false,
            compare_receipt_root: receipts,
            ..Default::default()
        };
        let mut samples = Vec::with_capacity(repeats);
        for iteration in 0..warmups + repeats {
            let mut database = if cold_code {
                blockchain_test_pre_state(&path, name, case).map_err(|err| err.to_string())?
            } else {
                pre_state.clone()
            };
            let start = Instant::now();
            black_box(
                execute_blockchain_test_case_on(&path, name, case, &mut database, timed, &mut BlockchainTestNoopHook)
                    .map_err(|err| format!("block {number}: {err}"))?,
            );
            let elapsed = start.elapsed().as_nanos() as u64;
            drop(database);
            if iteration >= warmups {
                samples.push(elapsed);
            }
        }
        samples.sort_unstable();
        let median = samples[samples.len() / 2];
        println!(
            "evm2,{},{},{number},{txs},{gas_used},{repeats},{:.1},{:.1},{:.1},{:.1}",
            if receipts { "receipts" } else { "none" },
            if cold_code { "cold" } else { "warm" },
            samples[0] as f64 / 1e3,
            median as f64 / 1e3,
            samples[samples.len() - 1] as f64 / 1e3,
            gas_used as f64 * 1e3 / median as f64,
        );
    }
    Ok(())
}

fn parse(value: Option<String>) -> Result<usize, String> {
    value.ok_or("missing value")?.parse().map_err(|err| format!("{err}"))
}
