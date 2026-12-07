"""Fetch mainnet blocks and their execution witnesses as block-replay fixtures.

Usage:
  python3 -I bench/scripts/fetch_block_fixture.py RPC_URL OUT_DIR FIRST[-LAST]...

Writes OUT_DIR/<number>.json per block. RPC_URL must serve `debug_getRawBlock`
and `debug_executionWitness` (Reth does). A node builds a witness by unwinding
from its tip, so the cost grows with depth: https://ethereum.reth.rs/rpc times
out (HTTP 502) roughly 600 blocks behind its head. Fetch a range within about
an hour of it being produced, and keep the files.

Each fixture keeps the block RLP and witness exactly as the node returns them,
plus the block hash the node reports; the replay checks the RLP against it.
"""

import concurrent.futures
import json
import os
import sys
import time
import urllib.error
import urllib.request


def rpc(url, method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(url, body, {"content-type": "application/json"})
    for attempt in range(5):
        try:
            with urllib.request.urlopen(request, timeout=300) as response:
                reply = json.load(response)
        except (urllib.error.URLError, TimeoutError) as error:
            if attempt == 4:
                raise SystemExit(f"{method} {params}: {error}")
            time.sleep(2 + 3 * attempt)
            continue
        if "error" in reply:
            raise SystemExit(f"{method} {params}: {reply['error']}")
        return reply["result"]


def fetch(url, number, out_dir):
    block_hash = rpc(url, "eth_getBlockByNumber", [hex(number), False])["hash"]
    block_rlp = rpc(url, "debug_getRawBlock", [hex(number)])
    witness = rpc(url, "debug_executionWitness", [hex(number)])
    fixture = {
        "chain_id": 1,
        "number": number,
        "hash": block_hash,
        "block_rlp": block_rlp,
        "witness": {
            "state": witness["state"],
            "codes": witness["codes"],
            "headers": witness["headers"],
        },
    }
    path = os.path.join(out_dir, f"{number}.json")
    with open(path, "w") as file:
        json.dump(fixture, file)
    return f"block {number}: {len(witness['state'])} state nodes, {len(witness['codes'])} codes -> {path}"


def main():
    url, out_dir, *specs = sys.argv[1:]
    numbers = []
    for spec in specs:
        first, _, last = spec.partition("-")
        numbers.extend(range(int(first), int(last or first) + 1))
    os.makedirs(out_dir, exist_ok=True)
    # Oldest first: the deepest blocks are the first to fall out of the node's reach.
    numbers.sort()
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        jobs = [pool.submit(fetch, url, n, out_dir) for n in numbers]
        for job in jobs:
            print(job.result(), flush=True)


if __name__ == "__main__":
    main()
