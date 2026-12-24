# Elysium Developer Quickstart

> [!WARNING]
> **Experimental software — use at your own risk.** `elysium-lib` is under active development and has not been formally audited as a standalone library. Provided **"AS IS"** without warranty or liability of any kind; see [README](../README.md#disclaimer) and [LICENSE](../LICENSE).

`elysium-lib` gives Elysium smart contracts four building blocks for interacting with HyperCore: **`EL1Read`** (read HyperCore state onchain), **`EL1Write`** (execute orders and margin actions via an enclave agent), **`CoreAccount`** (the HyperEVM companion contract for bridging and agent rotation), and **`ElysiumTokenLib`** (token/asset ID resolution and price scaling).

This guide walks from a fresh Foundry project to live HyperCore reads, account linking, order execution with callbacks, and safe failure reconciliation.

## 0. Network Reference

| Item | Mainnet (`99901`) | Testnet (`99801`) |
|---|---|---|
| Chain ID | `99901` | `99801` |
| Elysium RPC | `https://rpc.elysium.kinetiq.xyz` *(EL1Read/EL1Write pending)* | `https://testnet-rpc.elysium.kinetiq.xyz` |
| `EL1Read` metadata (`IEL1Read`) | `0x0000000000000000000000000000000000000E15` *(pending)* | `0x0000000000000000000000000000000000000E15` |
| `EL1Read` read precompiles | `0x0000000000000000000000000000000000000800`–`0x00000000000000000000000000000000000008FF` *(pending)* | `0x0000000000000000000000000000000000000800`–`0x00000000000000000000000000000000000008FF` |
| `EL1Write.CANONICAL` | `0x0000000000000000000000000000000000003333` *(pending)* | `0x0000000000000000000000000000000000003333` |
| `EL1Write.ATTESTED` | `0x0000000000000000000000000000000000003334` *(pending)* | `0x0000000000000000000000000000000000003334` |
| `EL1Write.REGISTRY` | `0x0000000000000000000000000000000000003335` *(pending)* | `0x0000000000000000000000000000000000003335` |
| `ElysiumAccountFactory` / `CoreAccountFactory` | Pending | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` (same address on Elysium testnet and HyperEVM testnet `998`) |
| `CoreTokenRegistry` | Pending | `0x1EB4ed82F4997D4f181e9706aeA925AeCbA62B4A` |
| `VerdictDispatcher` | Pending | `0xBE24C17BD7737129602484D028338d8CA3D6dc64` |
| Enclave shard pubkeys (`0`–`31`) | Pending | [config/shards/testnet-99801.json](../config/shards/testnet-99801.json) (`epoch = 0`, `model = 0`) |
| Heavy reads (`0x00000000000000000000000000000000000008F0`–`0x00000000000000000000000000000000000008FF`) | Pending | Enabled |
| Callbacks & escrow refunds | Pending | `0x3335` live (`0.1 gwei` floor); collector pending |

## 1. Install & Compiler Setup

```bash
forge install kinetiq-research/elysium-lib

# If cloning directly:
git submodule update --init --recursive
```

Pinned submodules: `lib/forge-std` (`429be6ed`, `v1.18.0`), `lib/openzeppelin-contracts` (`56a3de2c`), `lib/openzeppelin-contracts-upgradeable` (`c9f48f0d`, `v5.6.0`), `lib/solady` (`017c8fcf`, `v0.1.27`).

Add to your project's `remappings.txt` (required so Forge maps `elysium-lib/` to `src/` instead of the repo root):

```txt
elysium-lib/=lib/elysium-lib/src/
```

Add to `foundry.toml`:

```toml
[profile.default]
solc = "0.8.28"
evm_version = "cancun"
optimizer = true
optimizer_runs = 200
```

## 2. Verify HyperCore Reads (`EL1Read`)

Smoke-check your RPC and HyperCore oracle with read-only `eth_call` (no access list needed for `eth_call`):

```bash
cast chain-id --rpc-url "$ELYSIUM_RPC"

# Oracle liveness on 0x0000000000000000000000000000000000000E15 (status == 0 means LIVE)
cast call 0x0000000000000000000000000000000000000E15 \
  "status()(uint8,uint8,uint64,uint64,uint64,uint64,uint64,uint64)" \
  --rpc-url "$ELYSIUM_RPC"

# Perp 0 markPx on 0x0000000000000000000000000000000000000806 (raw uint32 ABI input, no selector)
cast call 0x0000000000000000000000000000000000000806 \
  "$(cast abi-encode "f(uint32)" 0)" \
  --rpc-url "$ELYSIUM_RPC"
```

If `0x806` reverts `EL1ReadUnavailable(2)` while `status()` succeeds, the RPC node has no HyperCore source configured — see [RPC without a HyperCore source](EL1READ.md#rpc-without-a-hypercore-source).

Two rules to follow whenever your contract reads HyperCore state:

1. **Check freshness at your entrypoint:** Typed `EL1Read` readers do not check oracle liveness internally. Call `EL1Read.requireLive(maxCoreAgeMs)` (trading/quoting) or `EL1Read.requireLiveWithGrace(maxCoreAgeMs, gracePeriodSeconds)` (liquidations/borrowing) before reading.
2. **Attach a Pure EIP-2930 access list on transactions:** For any transaction that reads `0x0800`–`0x08FF` (except `0x0809`), build the access list offline with `@elysium/el1read-sdk` or call `eth_createAccessList`, check for errors, and pass the returned access list (including its `0x0000000000000000000000000000000000000E16` keys) through `eth_estimateGas` and transaction submission. Per-tx caps: **256 slots, 32 distinct reads total (at most 8 heavy)**. (See [RPC without a HyperCore source](EL1READ.md#rpc-without-a-hypercore-source) if `eth_createAccessList` reverts `EL1ReadUnavailable(2)`.)

See [examples/QuickstartReader.sol](../examples/QuickstartReader.sol) and [docs/EL1READ.md](EL1READ.md).

## 3. Fund, Activate & Link

1. **Fund & activate before deploying `CoreAccount`:** Make sure `EL1Read.coreUserExists(coreAccount) == true` on HyperCore and fund your Elysium contract with HYPE for callback escrow. For deterministic `CoreAccount` pairs, predict the `CoreAccount` address offchain and activate it on HyperCore **before** broadcasting deployment transactions so nobody can squat the address as an API wallet (see [docs/CORE_ACCOUNT.md](CORE_ACCOUNT.md#6-deploying-a-coreaccount)).
2. **Approve agent first & rotate periodically:** Approve the derived enclave agent for `(elysiumContract, coreAccount, highestR)` on HyperCore *before* calling `setLink` (linking first causes actions to be refused). HyperCore API-wallet approvals expire (up to ~180 days; observed as short as ~60 days) and are invisible from Elysium — monitor `extraAgents.validUntil` offchain and rotate periodically via `CoreAccount.rotateAndSync` well ahead of expiry.
3. **Link on `EL1WriteRegistry` (`0x0000000000000000000000000000000000003335`):** Call `EL1Write.setLink(epoch, highestR, coreAccount)` (handled automatically if you inherit `ElysiumCoreLinked`).
4. **Verify link & submitter:**

```solidity
(uint32 epoch, uint32 highestR, address core) = EL1Write.linkOf(address(this));
bytes32 submitter = EL1Write.CANONICAL.submitterInForce(address(this));
```

See [docs/EL1WRITE.md](EL1WRITE.md#account-setup).

## 4. Quote, Reserve Escrow & Emit an Order

See [examples/QuickstartTrader.sol](../examples/QuickstartTrader.sol) for the full compiling contract.

1. **Guard freshness & encode the action:**
   ```solidity
   EL1Read.requireLive(2_000);
   uint64 limitPx1e8 = ElysiumTokenLib.markPx1e8(perp); // requires eth_createAccessList
   bytes memory action = EL1Actions.limitOrder(perp, isBuy, limitPx1e8, sz1e8, false, EL1Actions.TIF_GTC, 0);
   ```
   Leaving `cloid == 0` auto-derives `EL1Write.cloidFor(intentId)`.
2. **Pick a callback gas price above the floor** (`quoteCallback` reverts on `0` or below floor; use `1.5x–2x` floor):
   ```solidity
   uint64 recommendedGasPrice = uint64(EL1Write.REGISTRY.minCallbackGasPrice() * 2);
   uint64 gasPrice = callbackGasPrice >= recommendedGasPrice ? callbackGasPrice : recommendedGasPrice;
   ```
3. **Quote and add `1.5x` fee-cap headroom** (clears the deliverer's `9/8` data-fee margin; unused escrow is refunded):
   ```solidity
   (uint256 vCost, uint256 fCost,) = EL1Write.quoteCallback(action, opts);
   opts.maxVerdictFee = (vCost * 3) / 2;
   opts.maxFillFee = (fCost * 3) / 2; // if maxFills > 0
   uint256 totalReserve = opts.maxVerdictFee + opts.maxFillFee * uint256(opts.maxFills);
   ```
   Fund inline via `{value: totalReserve}` or pre-fund via `EL1Write.CANONICAL.fundCallbacks`. Inspect available/withdrawable escrow with `callbackBalanceOf` and outstanding unsettled charges with `callbackRefundableOf`.
4. **Emit, record the emit-time agent & derive `cloid`:**
   ```solidity
   bytes32 intentId = EL1Write.CANONICAL.emitIntentWithOptions{value: totalReserve}(action, opts);
   intentAgents[intentId] = currentAgent;
   uint128 cloid = EL1Write.cloidFor(intentId);
   ```

### Worked Receipt Example

Live GTC `limitOrder` emit and delivered `onVerdict` callback on Elysium Devnet (`99814`):

```text
emitTx:      0x8871e79da21af058b918219e8a25842a1bacdac912257c4481cc8f48e8c290d6 (block 592699)
lane:        0x0000000000000000000000000000000000003333 (CANONICAL)
account:     0x146d7f5ECB9Eb853692657aDBD31b6d898985c5C
intentId:    0x921ed79a944f2f926f0fb5f85743104f3aab27d4d91a960f1be07d34b039fc99
cloid:       0x921ed79a944f2f926f0fb5f85743104f (EL1Write.cloidFor(intentId))
reserved:    2389170000000000 wei (CallbackEscrowReserved, 1.5x headroom)
verdictTx:   0xc3419a402d301db5143e582004d304c8c826738e83698ec1fcecf066fb5549f3 (block 592704, status = 1, gasUsed = 859456)
```

Reserved callback charges are tracked as outstanding in `callbackRefundableOf(account)`; once the collector settles, unused HYPE is credited back to `callbackBalanceOf(account)`, which is what `withdrawCallbacks` withdraws.

## 5. Callbacks & Reconciliation

In your `IEL1WriteCallback` handlers ([examples/QuickstartTrader.sol](../examples/QuickstartTrader.sol), [test/helpers/FillStreamReceiver.sol](../test/helpers/FillStreamReceiver.sol)):

1. **Authenticate by signature against the emit-time agent (never `msg.sender`):** Call `VerdictLib.requireSignedBy(intentAgents[intentId], ...)` for verdicts; for fills, decode `f = VerdictLib.decodeFill(fill)` first and verify against **`intentAgents[f.placedBy]`**. Fill-report fields (`px`, `sz`, `cumSz`, `cumQuote`, `FILL_CROSSED`, `FILL_TERMINAL`, `FILL_STOPPED`) are **host-witnessed** within enclave bounds — never pay out proceeds on fill-report totals alone; cross-check via `EL1Read` ([docs/FILL_STREAMS.md](FILL_STREAMS.md#trust-boundary-host-witnessed-fill-fields)).
2. **Check gas before settling:** Call `VerdictLib.requireGas(VerdictLib.forwardable(REACTION_GAS, OVERHEAD))` before `FillStreamLib.notePlace` / `settle` / `applyFill` so a low-gas relayer cannot starve your post-settle reaction.
3. **Reconcile before retrying on silence, `STATUS_UNKNOWN` (`6`), unfamiliar nonzero verdict statuses, or `FILL_STOPPED` (`8`):** Unfamiliar nonzero verdict statuses verify over the raw wire status and normalize to `STATUS_UNKNOWN`. On fill streams, `VerdictLib.FILL_STOPPED` (`8`) is a fill flag meaning the host stopped watching without confirming the order closed (`FillStreamLib` ends the stream and sets `Rung.needsReconcile`). Only `STATUS_NOT_SUBMITTED` (`4`) is unconditionally retry-safe; otherwise check `EL1Read.orderByCloid`, `EL1Read.openOrders`, and `EL1Read.userFillsInfo` / `userFills` first. **Retention-window caveat:** `orderByCloid` retains completed orders only within `orderStatusesAnchor().windowMs` / `maxItems` (shortened by node restarts); after eviction it returns `working == false`, `state == 0` (`ORDER_STATE_UNKNOWN`), `filledSz == 0`. Never treat `state == 0` as "never placed" or "unfilled" unless the snapshot is in the same `epoch`, `completeSinceMs <= emitCoreMs`, and `height >= requiredHeight` (and wait past expiry before replacing an order).

## 6. Reference Docs

| Topic | Guide |
|---|---|
| Reading HyperCore (`EL1Read`), gas capping, Pure EIP-2930 access lists | [docs/EL1READ.md](EL1READ.md) |
| Writing to HyperCore (`EL1Write`), 25 `EL1Actions`, callback escrow, rate limits | [docs/EL1WRITE.md](EL1WRITE.md) |
| Tracking verdicts & resting-order fills (`FillStreamLib`) | [docs/FILL_STREAMS.md](FILL_STREAMS.md) |
| HyperEVM companion contract (`CoreAccount`), deployment & bridging | [docs/CORE_ACCOUNT.md](CORE_ACCOUNT.md) |
| Three-layer token resolution (`ElysiumTokenLib` & `CoreTokenRegistry`) | [docs/CORE_TOKEN_REGISTRY.md](CORE_TOKEN_REGISTRY.md) |
| Compiling examples | [examples/QuickstartReader.sol](../examples/QuickstartReader.sol), [examples/QuickstartTrader.sol](../examples/QuickstartTrader.sol), [examples/CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol), [examples/DeployCoreAccount.s.sol](../examples/DeployCoreAccount.s.sol), [test/helpers/FillStreamReceiver.sol](../test/helpers/FillStreamReceiver.sol) |
