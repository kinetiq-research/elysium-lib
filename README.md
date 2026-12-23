# elysium-lib

**[Quickstart](docs/QUICKSTART.md)**
| [EL1Read](docs/PRECOMPILES.md)
| [EL1Write](docs/EL1WRITE.md)
| [Fill Streams](docs/FILL_STREAMS.md)
| [Token Registry](docs/CORE_TOKEN_REGISTRY.md)
| [CoreAccount](docs/CORE_ACCOUNT.md)
| [Examples](examples/)

---

Solidity toolkit for building smart contracts on Elysium.

- **[`EL1Read`](src/libraries/EL1Read.sol)** — Typed readers, `try*` variants, and liveness guards for HyperEVM (`0x800`–`0x814`) and Elysium (`0x8EF`–`0x8FF`) precompiles ([docs](docs/PRECOMPILES.md)).
- **[`EL1Write`](src/libraries/el1write/)** — Precompile lanes (`0x3333`–`0x3335`), 25 typed `EL1Actions` encoders, callback quoting, `VerdictLib` verification, and `FillStreamLib` bookkeeping ([docs](docs/EL1WRITE.md), [fill streams](docs/FILL_STREAMS.md)).
- **[`ElysiumTokenLib`](src/libraries/ElysiumTokenLib.sol) & [`CoreTokenRegistry`](src/contracts/CoreTokenRegistry.sol)** — Three-layer token resolution (`HyperCore <-> HyperEVM <-> Elysium`), decimal/unit conversions, `1e8` prices, and asset-ID helpers ([docs](docs/CORE_TOKEN_REGISTRY.md)).
- **[`CoreAccount`](src/contracts/hyperevm/CoreAccount.sol) & [`ElysiumCoreLinked`](src/contracts/ElysiumCoreLinked.sol)** — Same-address `CREATE3` factory pair (`ElysiumAccountFactory` / `CoreAccountFactory`), automated enclave agent rotation, and HyperEVM ↔ HyperCore bridging ([docs](docs/CORE_ACCOUNT.md)).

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

See [docs/QUICKSTART.md](docs/QUICKSTART.md) and [examples/](examples/) for a complete end-to-end guide.

## Documentation

| Guide | Scope |
|---|---|
| [docs/QUICKSTART.md](docs/QUICKSTART.md) | Install, `EL1Read` smoke checks, account linking, callback quoting, and reconciliation |
| [docs/PRECOMPILES.md](docs/PRECOMPILES.md) | `EL1Read` gas schedule, liveness guards, integer scales, and Pure EIP-2930 reads |
| [docs/EL1WRITE.md](docs/EL1WRITE.md) | `EL1Write` lanes, 25 `EL1Actions` encoders, callback escrow, and rate limits |
| [docs/FILL_STREAMS.md](docs/FILL_STREAMS.md) | `FillStreamLib` integration patterns, delivery invariants (R1–R4), and wiring |
| [docs/CORE_TOKEN_REGISTRY.md](docs/CORE_TOKEN_REGISTRY.md) | `HyperCore <-> HyperEVM <-> Elysium` mapping and token registration |
| [docs/CORE_ACCOUNT.md](docs/CORE_ACCOUNT.md) | `CoreAccount` + `ElysiumCoreLinked` spec, permissions, and bridging |

## Development

```sh
git submodule update --init --recursive
forge build
forge test -vvv

# Optional mainnet fork tests
forge test --fork-url https://rpc.elysium.kinetiq.xyz --match-contract ElysiumTokenLibForkTest -vvv
```

## Security

See [SECURITY.md](SECURITY.md) for private vulnerability disclosure instructions (`security@kinetiq.xyz`) and [kinetiq.xyz/docs/audits](https://kinetiq.xyz/docs/audits) for published Kinetiq protocol audits. Contracts and libraries in this repository are provided "as is" under the MIT License without warranty of any kind.

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE) (`SPDX-License-Identifier: MIT`).
