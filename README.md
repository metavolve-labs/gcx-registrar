# GCX Registrar

The GCX Registrar is an AO process on Arweave. For each registered asset id it holds the owner, the provenance record (soulmark, Arweave transaction, collection, schema), an append-only list of amendments, transfers, and a frozen flag. Only the current owner can amend an asset; a frozen asset cannot be amended. Earlier states stay visible in the amendments list.

- Process id: `Rsmb8XO8n7_8VPCSxxsYcyOXNoWxDK4bblZGtptxm3I`
- Scheduler address: `LZu2Sscs_gExrbhVdohYCwPhb9FURrFdlv6WKXCY_UM`
- Registrar Authority address: `C6T6uIhujnVKnIG9stbO2AqXqPuMpWt7AyXKyK8gF2s`
- Genesis bundle: `mDqQK69xByDQMJijuKR5nxTk2Ffb8KhN4FyrDKZNg3A`
- Code data item inside that bundle: `2KrVwx9dNSu2ZyqeaRREScNknFf5_3l4uAI_1vGwu60`
- Public read endpoint: https://register-api-mrxpfmpeia-uw.a.run.app

## Contents

| Path | What it is |
|---|---|
| `registrar/process.lua` | The Lua code of the process, byte-identical to the code item on chain |
| `verify/extract_item.py` | Fetches a bundle, checks an item id equals sha256(signature), writes the item data to a file |
| `verify/merkle.py` | Prints the Arweave data_root and sha256 of local files |
| `verify/unbundle.py` | Lists every bundle signed by the scheduler, unbundles it, checks item ids, and reports slot continuity per process |
| `verify/gql.py` | GraphQL listing of the scheduler's transactions and the Authority's notices on two gateways |
| `verify/tx.py` | Reads transaction headers and status from two gateways |
| `verify/census.py` | Reads every asset of the Authority through the public endpoint and checks each Arweave transaction on chain |

All scripts use Python 3.11+ and the standard library only. They read from `https://arweave.net` and fall back to `https://ar-io.dev`.

## Verify the code against the chain

```sh
python3 verify/extract_item.py mDqQK69xByDQMJijuKR5nxTk2Ffb8KhN4FyrDKZNg3A \
        2KrVwx9dNSu2ZyqeaRREScNknFf5_3l4uAI_1vGwu60 onchain.lua
sha256sum onchain.lua registrar/process.lua
cmp onchain.lua registrar/process.lua && echo identical
```

Expected: both files are 36,569 bytes with sha256 `c9116b0c59588c30c0f99e46a6ce7b39d75ce0cf1969d2ae08394226018c78a5`, and `cmp` prints nothing.

To check the bundle itself, download it and compare its data_root with the one in the transaction header:

```sh
curl -sL https://arweave.net/raw/mDqQK69xByDQMJijuKR5nxTk2Ffb8KhN4FyrDKZNg3A -o genesis.bin
python3 verify/merkle.py genesis.bin
python3 verify/tx.py mDqQK69xByDQMJijuKR5nxTk2Ffb8KhN4FyrDKZNg3A
```

## Check the message log

The scheduler writes each slot's message and signed assignment into ANS-104 bundles. Their tags are lower case, so gateways do not index the items inside; the script fetches and unbundles them directly.

```sh
python3 verify/unbundle.py
```

It prints one line per bundle and, at the end, one `PROCESS` line per process with the number of assignments and whether the slots are gap-free. A bundle that no gateway serves yet is printed as `NOT FETCHED`.

## Run the census

```sh
python3 verify/census.py census_raw.json
```

It lists the Authority's assets through `/assets-of/<address>`, reads `/provenance/<id>` for each, takes the latest Arweave transaction (amendments win over the base record), and asks both gateways for its status. It prints counts by class and writes the raw data to `census_raw.json`.

## Read routes on the public endpoint

```sh
curl https://register-api-mrxpfmpeia-uw.a.run.app/registrar
curl https://register-api-mrxpfmpeia-uw.a.run.app/healthz/
curl https://register-api-mrxpfmpeia-uw.a.run.app/provenance/<asset-id>
curl https://register-api-mrxpfmpeia-uw.a.run.app/amendments/<asset-id>
curl https://register-api-mrxpfmpeia-uw.a.run.app/owner-of/<asset-id>
curl https://register-api-mrxpfmpeia-uw.a.run.app/assets-of/<address>
curl https://register-api-mrxpfmpeia-uw.a.run.app/verify/<soulmark>
```

`/healthz/` needs the trailing slash. These routes answer by AO dry-run against the process; a dry-run does not append a slot. The endpoint's own source is not part of this repository.

## License

Apache License 2.0; see `LICENSE` and `NOTICE`.
