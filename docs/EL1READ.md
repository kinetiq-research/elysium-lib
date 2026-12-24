# Reading HyperCore State (`EL1Read`)

`EL1Read` ([src/libraries/EL1Read.sol](../src/libraries/EL1Read.sol)) gives Elysium smart contracts direct, onchain read access to HyperCore prices, order books, positions, spot balances, fills, order statuses, and funding rates. Every function is `internal`, so it inlines directly into your contract with no extra deployment.

> **Trust model:** Elysium's sequencer attests to HyperCore snapshots, timestamps, and outage reports. Freshness checks (`requireLive`, `status`) verify the age and health of the pinned snapshot — they do not independently cryptographically prove HyperCore state.

## Precompile Map

| Address Range | Constant(s) | What It Exposes |
|---|---|---|
| `0x0000000000000000000000000000000000000E15` | `EL1Read.CORE` (`IEL1Read`) | Oracle liveness (`status`, `requireLive`), pinned snapshots (`coreBlock`, `coreBlockAt`), live read gas pricing (`readCost`), and block millisecond time (`blockTimeMs`). |
| `0x0000000000000000000000000000000000000800`–`0x0000000000000000000000000000000000000814` | `MARK_PX`, `ORACLE_PX`, `SPOT_PX`, `BBO`, `POSITION2`, `SPOT_BALANCE`, `TOKEN_INFO`, … | HyperEVM-compatible HyperCore reads (prices, BBO, positions, balances, token/market metadata, borrow/lend, HIP-4 outcomes). |
| `0x00000000000000000000000000000000000008EF` | `EL1Read.DISPATCHER` (`IElysiumDispatcher`) | Historical snapshot reads (`at`, `markPxAt`, `bboAt`, …) and perp funding rate / history. |
| `0x00000000000000000000000000000000000008F0`–`0x00000000000000000000000000000000000008FF` | `L2_BOOK`, `USER_FILLS`, `ORDER_BY_CLOID`, `OPEN_ORDERS`, `PRICE_RANGE`, … | Elysium extended feeds: L2 order books, fill histories, order statuses, open orders, and height ranges. |

## Quick Usage

Guard oracle freshness **once at your entrypoint**, then read as many fields as you need (see [examples/QuickstartReader.sol](../examples/QuickstartReader.sol)):

```solidity
import {EL1Read} from "elysium-lib/libraries/EL1Read.sol";
import {ElysiumTokenLib} from "elysium-lib/libraries/ElysiumTokenLib.sol";

function quote(uint32 perp) external view returns (uint64 px1e8) {
    EL1Read.requireLive(2_000);              // revert if HyperCore is halted or > 2s stale
    px1e8 = ElysiumTokenLib.markPx1e8(perp); // scaled to 1e8 for EL1Actions.limitOrder
}
```

For a live testnet walkthrough of `EL1Read` in action, see [Quickstart §2 (Verify HyperCore Reads & EIP-2930 access lists)](QUICKSTART.md#2-verify-hypercore-reads-el1read), [§5.3 (onchain `markPx` read + `EL1Write` order with `cast send --access-list`)](QUICKSTART.md#53-action-2--read-live-markpx-onchain--place-a-resting-gtc-limit-order-el1read--el1write), and [§6.2 (`EL1Read.orderByCloid` verification)](QUICKSTART.md#62-verify-the-live-resting-order-on-hypercore-el1read--info-api).

## Freshness, Liveness Guards & Failure Rules

### Always check freshness at your entrypoint
Typed readers (`markPx`, `l2Book`, `openOrders`, `ElysiumTokenLib.markPx1e8`, etc.) do **not** check liveness internally so you pay the ~6,400 gas check once per transaction with your own tolerance. During a HyperCore halt or stall, precompiles continue serving the last pinned snapshot.

- **Trading / quoting:** Call `EL1Read.requireLive(maxCoreAgeMs)` — allows `LIVE` or `LAGGING` snapshots up to `maxCoreAgeMs` old.
- **Liquidations / borrowing:** Call `EL1Read.requireLiveWithGrace(maxCoreAgeMs, gracePeriodSeconds)` — requires `status == LIVE` (effective age bound `min(maxCoreAgeMs, statusLag)`, default `statusLag = 2_000 ms`) and waits `gracePeriodSeconds` after any outage recovery (`since`) so users can top up margin before liquidations resume. Note that `since` updates only when `reason` changes (reported outage or recovery), **not** on age-only `LAGGING → LIVE` transitions.
- You can also use the low-level `EL1Read.read(at, input, maxOutput, maxCoreAgeMs)` helper for one-off guarded calls.

### Never treat a failed read as zero
`try*` helpers return `(false, ...)` when a read is unavailable in the current block. A failed read (`ok == false` or `ReadFailed`) is **never** evidence of a zero balance, empty book, or absent position:
- Delayed-inbox, retryable, conditional, and express-lane transactions receive **no read supply**, so any caller can force reads in their own transaction to fail. Revert or defer and retry later.

### Snapshot epochs, history retention & edge cases
- **Snapshot epochs (`epoch`):** `status()`, `coreBlock()`, and `coreBlockAt()` return an opaque `epoch`. A chain-owner `resetPins` starts a new epoch and invalidates earlier snapshot references (a forced reset can even allow a lower HyperCore height). Always compare HyperCore heights and timestamps **only within the same `epoch`**, and store `epoch` alongside any saved height/timestamp.
- **Trailing heights:** Fill reads (`0x8F2`–`0x8F5`) and order reads (`0x8FB`–`0x8FD`) may trail the block's pinned height by up to 100 heights and return their own observation `height`.
- **Bounded history retention (`orderByCloid`, `userOrderStatuses`, `userFills`):** Status and fill histories are retained only within each feed's rolling window (`orderStatusesAnchor()` / `fillsAnchor()` report `windowMs`, `maxItems`, and `sinceMs` — e.g. ~1 h / 1,000 statuses and ~24 h / 500 fills per user; a node restart or failover can shorten history).
  - Once a completed order leaves the status window, `orderByCloid` returns `working == false`, `state == 0` (`ORDER_STATE_UNKNOWN`), `filledSz == 0`. Treat `state == 0` as *"no status known since `completeSinceMs`"* — **never** "unfilled" or "never placed" unless you verify the same `epoch`, `completeSinceMs <= emitCoreMs`, and `height >= requiredHeight` (and wait past expiry / reconcile before replacing an order, since an unconfirmed order may still land).
  - Querying a `cloid` whose latest status belongs to a **different asset** is a HyperCore revert (consumes forwarded gas), whereas an asset with no book reverts `EL1ReadUnavailable` (refunds unused gas).
  - `orderByCloid` with `cloid == 0` always returns `working == false`, `state == 0` even when un-cloided orders are resting. For orders without a `cloid`, scan `openOrders` (`truncated == false`) or page `userOpenOrders` (`start += orders.length` until `start == total`, restarting from `0` if `height` changes).
  - History pages (`EL1Read.historyPage(seq)`) are absolute (`seq / 10`), the oldest retained page can be partially evicted (index an item at `seq - max(first, page * 10)`, not `seq % 10`), and cursors reset to `first == next == 0` when a user's entire retained history expires.
- **Paid funding hours only (`0x8EF`):** `fundingRate` and `fundingHistory` include only hours in which the perp actually paid funding (non-zero open interest). Missing hours are omitted rather than zero, and `fundingRate` returns all zeros (`height == 0`) when no payment is in the window — check `height != 0` before using `rate`.
- **Range reads (`0x8FE` `priceRange`, `0x8FF` `bboRange`):** Revert if `[from, to]` contains an intermediate height that HyperBFT skipped.
- **Block numbers & timestamps:** `CoreSnapshot.pinnedBlock` is the Elysium L2 block number (`ArbSys(0x64).arbBlockNumber()`), not Solidity's parent-chain `block.number`. `EL1Read.blockTimeMs()` returns this block's sequencer-attested millisecond timestamp (`blockTimeMs() / 1000 == block.timestamp`).

## Sending Transactions That Read HyperCore (EIP-2930 Access Lists)

- **Read-only `eth_call` vs. transactions:**
  - Near-head `eth_call` (within 4 blocks of head) needs no access list and returns **live** HyperCore answers, which can differ from the selected block's pinned snapshot (and two concurrent `eth_call`s can observe different heights).
  - Historical `eth_call` (**more than 4 blocks behind head**) reverts on `0x800`–`0x8FF` except `0x809` (`l1BlockNumber`); `0xE15` views remain readable historically.
- **Onchain transactions reading `0x800`–`0x8FF` (except `0x809`):** Elysium uses **Pure EIP-2930 declared reads**:
  - **RPC discovery (`eth_createAccessList`):** Call `eth_createAccessList` on the exact transaction (or pass `--access-list` with Foundry `cast send`), check for errors, and keep the returned `accessList` (including any chunked keys at `0x0000000000000000000000000000000000000E16` for calldata longer than 32 bytes) through `eth_estimateGas` and submission. Note that `eth_createAccessList` only discovers reads along the simulated execution path.
  - **Manual / offline declarations (32-byte inputs):** Target the precompile address with storage key `abi.encode(input)` (and chunked keys at `0x0000000000000000000000000000000000000E16` for other lengths).
  - Warm addresses alone do not supply data — omitting a read's declared slot keys reverts `EL1ReadUnavailable(2)` (and `eth_estimateGas` rejects undeclared calls pre-sign).
- **Per-transaction limits:**
  - **256** total access-list slots.
  - **32** distinct declared reads **total** (`0x800`–`0x814` excluding `0x809`, plus `0x8EF`–`0x8FF`), including **at most 8 heavy reads** (`0x804` `delegations`, `0x80D` `tokenSupply`, `0x8EF`–`0x8FF`).
  - **Heavy-read admission rules:** Sender must be a **plain EOA with no code** (no EIP-7702 delegated EOA, and the tx itself cannot be an EIP-7702 SetCode tx; fast reads still work for delegated EOAs), gas limit `<= 2^49`, and total heavy-tx size `<= 47,500 B`. Heavy reads may also be disabled per environment (`-32003`).
- **Sequencer retries & sender cooldown (`-32003` drops):**
  - Temporary read misses are retried across blocks for **2 s** (default) before dropping pre-execution fee-free (`-32003`, nonce unused).
  - A pre-execution drop triggers a **1.5 s sender cooldown** for new transactions needing fresh reads (even with a different nonce or higher gas price). Wait at least 1.5 s with jitter before retrying; on an RPC timeout or disconnect, check the original tx hash and sender nonce before sending a replacement.
- Leave gas headroom above the tight `eth_estimateGas` result so `EL1Read.tryRead`'s EIP-150 63/64 guard passes.

#### RPC without a HyperCore source
`eth_call`, `eth_estimateGas`, and `eth_createAccessList` answer `0x800`–`0x8FF` reads only when the RPC node has a HyperCore source configured (Nitro's `--execution.sequencer.el1read.hlcore-url`). On a node without one, every such read reverts `EL1ReadUnavailable(2)` in simulation even when declared, and `eth_createAccessList` only discovers keys up to the first read that reverts. Onchain transactions still execute normally. Until the node is fixed:
- build the access list manually (target the precompile address with key `abi.encode(input)` for 32-byte inputs, and chunked keys at `0x0000000000000000000000000000000000000E16` for other lengths);
- send with an explicit gas limit instead of `eth_estimateGas`, leaving headroom for `readCost` and the 63/64 guard.

## Gas Capping & Starvation Protection

`EL1Read` handles precompile gas safety automatically so you don't have to hardcode gas limits:

- **Live gas capping:** A HyperCore-reverted read consumes all gas forwarded to it. Every `EL1Read` call queries `0xE15.readCost(at, inputLen, maxOutput)` first (default formula: `1_000 + 33 * (inputBytes + max(32, outputBytes))`) so immutable contracts keep working if read gas changes. Unavailable (`EL1ReadUnavailable`) or value-bearing (`EL1ReadNoValue`) calls charge only the 32-byte answer price and refund the rest.
- **Gas-starvation defense:** Before `staticcall`, `tryRead` checks EIP-150's 63/64 rule (`gasleft() >= 3_000 && ((gasleft() - 3_000) * 63) / 64 >= gasLimit`) and reverts `ReadFailed` if gas is starved — preventing an attacker from forcing a `try*` reader to return `ok == false`.
- **Large-output reads need ~555k gas:** `tokenInfo` (`0x80C`), `tokenSupply` (`0x80D`), and `delegations` (`0x804`) quote `MAX_OUTPUT = 16_384` (`542,728` gas at default pricing). Any function that reads them — including `ElysiumTokenLib.{evmToCoreWei,coreWeiToEvm,szToCoreWei,coreWeiToSz,spotPx1e8}` — needs ~555k gas remaining to pass the 63/64 guard.
- **Reply validation:** Fixed-size and array/order readers validate exact byte lengths and canonical ABI framing, reverting `MalformedReply(at, length)` on truncated, padded, or malformed responses.

## Integer Scales & Asset IDs

### Two numbering spaces (common pitfall)
HyperCore uses **two distinct numbering spaces** — for example, `10001` means **spot market 1** as a unified asset ID, but means **HIP-3 perp 1 on DEX 1** as a market index:

| Market Type | Market Index (`markPx`, `oraclePx`, `perpAssetInfo`, `position2`, `funding*` / `spotPx`, `spotInfo`) | Unified Asset ID (`bbo`, `l2Book`, `l2BookInfo`, `orderByCloid`, `openOrders`, `Fill.asset`, `OrderStatus.asset`) |
|---|---|---|
| Core perp (e.g. BTC = `0`) | `index` (`0..9_999`) | `index` (`0..9_999`) |
| Spot market | `spotIndex` (`0..89_999`) | `10_000 + spotIndex` (`10_000..99_999`) |
| HIP-3 perp (`dex >= 1`) | `dex * 10_000 + index` (e.g. `10_001`) | `100_000 + dex * 10_000 + index` (e.g. `110_001`) |
| Outcome side (`side` `0` or `1`) | `outcome` (`outcomeStatus`) or unified ID (`spotPx` / `spotBalance`) | `100_000_000 + outcome * 10 + side` |

- Use `position2` (`0x813`) instead of `position` (`0x800`) when supporting HIP-3 perp indices above `65,535`.
- Use [`ElysiumTokenLib`](../src/libraries/ElysiumTokenLib.sol) to convert safely between spaces: `spotAssetId`, `hip3PerpAssetId`, `outcomeSideAssetId` (enforcing binary sides `0`/`1`), `isCorePerp`, `isSpot`, `isHip3Perp`, `isPerp`, `isOutcome`, `perpDex`, `perpAsset`, `assetToPerp`, `assetToSpot`, and `assetToOutcome`.

### Integer scales
`Fill`, `Order`, `OrderStatus`, and `Level` use **HyperCore / HyperEVM integer scales** (not `1e18` fixed-point):

| Field | Scale | Helper in `ElysiumTokenLib` |
|---|---|---|
| Perp prices (`markPx`, `oraclePx`, `Level.px`, `Order.limitPx`) | `10^(6 - szDecimals)` (also reported as `l2BookInfo().pxDecimals`) | `markPx1e8`, `oraclePx1e8` (lifts to `1e8` for `EL1Actions`) |
| Spot & outcome prices (`spotPx`, `Level.px`) | `10^(8 - baseSzDecimals)` (`10^8` for outcomes, where `szDecimals = 0`) | `spotPx1e8` (lifts to `1e8` for `EL1Actions`) |
| Order & book sizes (`sz`, `origSz`, `filledSz`) | `10^szDecimals` (`l2BookInfo().szDecimals`) | `szToCoreWei`, `coreWeiToSz` |
| Perp & HIP-3 fill money (`closedPnl`, `fee`, `builderFee`, `deployerFee`) | USD at `1e6` (`fee` includes `builderFee`; negative = rebate) | `PERP_USD_DECIMALS = 6`, `fillFeeDecimals`, `fillPnlDecimals` |
| Spot & outcome fill money | Relevant token's `weiDecimals` (`10^5` for outcomes) | `fillFeeDecimals`, `fillPnlDecimals`, `fillEndPosition` |
| Hourly funding rate (`0x8EF` `Funding.rate`) | `1e10` (positive when longs pay shorts) | `FUNDING_RATE_DECIMALS = 10`, `fundingRateToYearlyBps` |
| Outcome settlement value (`OutcomeStatus.settledValue`) | `1e8` (`1e8` = `1.0`) | — |
