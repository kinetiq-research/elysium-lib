# elysium-lib

**[Quickstart](docs/QUICKSTART.md)**
| [**EL1Read**](docs/PRECOMPILES.md)
| [**EL1Write**](docs/EL1WRITE.md)
| [**Fill Streams**](docs/FILL_STREAMS.md)
| [**Token Registry**](docs/CORE_TOKEN_REGISTRY.md)
| [**CoreAccount**](docs/CORE_ACCOUNT.md)
| [**Examples**](examples/)

---

> [!CAUTION]
> **Experimental software — use at your own risk.** `elysium-lib` is experimental, under active development, and has not been formally audited as a standalone library. Interfaces, storage layouts, precompile behavior, and testnet deployments may change without notice. Smart contracts and cross-chain trading integrations carry significant risk, including irreversible loss of funds. This repository is provided **"AS IS"** without warranty of any kind, and neither Kinetiq Research nor any contributors assume any liability for its use. See [Disclaimer](#disclaimer) and [LICENSE](LICENSE).

Solidity toolkit for building smart contracts on Elysium.

- [`EL1Read`](src/libraries/EL1Read.sol) — Typed readers, `try*` variants, and liveness guards for HyperEVM (`0x800`–`0x814`) and Elysium (`0x8EF`–`0x8FF`) precompiles ([docs](docs/PRECOMPILES.md)).
- [`EL1Write`](src/libraries/el1write/) — Precompile lanes (`0x3333`–`0x3335`), 25 typed `EL1Actions` encoders, callback quoting, `VerdictLib` verification, and `FillStreamLib` bookkeeping ([docs](docs/EL1WRITE.md), [fill streams](docs/FILL_STREAMS.md)).
- [`ElysiumTokenLib`](src/libraries/ElysiumTokenLib.sol) & [`CoreTokenRegistry`](src/contracts/CoreTokenRegistry.sol) — Three-layer token resolution (`HyperCore <-> HyperEVM <-> Elysium`), decimal/unit conversions, `1e8` prices, and asset-ID helpers ([docs](docs/CORE_TOKEN_REGISTRY.md)).
- [`CoreAccount`](src/contracts/hyperevm/CoreAccount.sol) & [`ElysiumCoreLinked`](src/contracts/ElysiumCoreLinked.sol) — Same-address `CREATE3` factory pair (`ElysiumAccountFactory` / `CoreAccountFactory`), automated enclave agent rotation, and HyperEVM ↔ HyperCore bridging ([docs](docs/CORE_ACCOUNT.md)).

## Installation

```sh
forge install kinetiq-research/elysium-lib
```

Add the `elysium-lib/` remapping to your project's `remappings.txt`. This is required: because the library has nested submodules, Forge auto-maps `elysium-lib/` to the repo root rather than `src/`.

```txt
elysium-lib/=lib/elysium-lib/src/
```

Then configure `solc = "0.8.28"` and `evm_version = "cancun"` in `foundry.toml`:

```toml
[profile.default]
solc = "0.8.28"
evm_version = "cancun"
optimizer = true
optimizer_runs = 200
```

See [Quickstart](docs/QUICKSTART.md) and [examples/](examples/) for a complete end-to-end guide.

## Documentation

| Guide | Scope |
|---|---|
| [Quickstart](docs/QUICKSTART.md) | Install, `EL1Read` smoke checks, account linking, callback quoting, and reconciliation |
| [Precompiles](docs/PRECOMPILES.md) | `EL1Read` gas schedule, liveness guards, integer scales, and Pure EIP-2930 reads |
| [EL1Write](docs/EL1WRITE.md) | `EL1Write` lanes, 25 `EL1Actions` encoders, callback escrow, and rate limits |
| [Fill Streams](docs/FILL_STREAMS.md) | `FillStreamLib` integration patterns, delivery invariants (R1–R4), and wiring |
| [Core Token Registry](docs/CORE_TOKEN_REGISTRY.md) | `HyperCore <-> HyperEVM <-> Elysium` mapping and token registration |
| [Core Account](docs/CORE_ACCOUNT.md) | `CoreAccount` + `ElysiumCoreLinked` spec, permissions, and bridging |

## Development

```sh
git submodule update --init --recursive
forge build
forge test -vvv

# Optional mainnet fork tests
forge test --fork-url https://rpc.elysium.kinetiq.xyz --match-contract ElysiumTokenLibForkTest -vvv
```

## Security

See [SECURITY.md](SECURITY.md) for private vulnerability disclosure instructions (`security@kinetiq.xyz`) and [audits](https://kinetiq.xyz/docs/audits) for published Kinetiq protocol audits (note that protocol audits cover specific reviewed deployments and do not constitute an audit of `elysium-lib` or third-party integrations).

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).

## Disclaimer

`elysium-lib` is experimental software provided strictly on an **"AS IS"** and **"AS AVAILABLE"** basis, without warranties or conditions of any kind, whether express, implied, or statutory (including, without limitation, any implied warranties of merchantability, fitness for a particular purpose, title, non-infringement, or security).

To the fullest extent permitted by applicable law, Kinetiq Research, its affiliates, and repository contributors shall have **no liability** for any direct, indirect, incidental, special, exemplary, or consequential damages — including any loss of funds, digital assets, profits, data, or trading losses — arising out of or relating to the use of, inability to use, modification of, or integration with any code, examples, or documentation in this repository (including oracle staleness, cross-chain messaging delays, failed or unexecuted callbacks, or third-party protocol behavior).

Nothing in this repository constitutes financial, investment, trading, or legal advice, nor creates any fiduciary duty, support obligation, or maintenance commitment. You are solely responsible for independently reviewing, testing, securing, and auditing any contracts or integrations before deploying them in production. See [LICENSE](LICENSE) for full license terms.

## License

[MIT](LICENSE) (`SPDX-License-Identifier: MIT`).
