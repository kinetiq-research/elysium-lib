# Reading HyperCore State (`EL1Read`)

`EL1Read` ([src/libraries/EL1Read.sol](../src/libraries/EL1Read.sol)) gives Elysium smart contracts direct, onchain read access to HyperCore prices, order books, positions, spot balances, fills, order statuses, and funding rates — without external oracles or offchain relays. Every function is `internal`, so it inlines directly into your contract with no extra deployment.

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
    EL1Read.requireLive(2_000);           // revert if HyperCore is halted or > 2s stale
    px1e8 = ElysiumTokenLib.markPx1e8(perp); // scaled to 1e8 for EL1Actions.limitOrder
}
```

## Freshness, Liveness Guards & Failure Rules

### Always check freshness at your entrypoint
Typed readers (`markPx`, `l2Book`, `openOrders`, `ElysiumTokenLib.markPx1e8`, etc.) do **not** check liveness internally so you pay the ~6,400 gas check once per transaction with your own tolerance. During a HyperCore halt or stall, precompiles continue serving the last pinned snapshot.

- **Trading / quoting:** Call `EL1Read.requireLive(maxCoreAgeMs)` — allows `LIVE` or `LAGGING` snapshots up to `maxCoreAgeMs` old.
- **Liquidations / borrowing:** Call `EL1Read.requireLiveWithGrace(maxCoreAgeMs, gracePeriodSeconds)` — requires `status == LIVE` (effective age bound `min(maxCoreAgeMs, statusLag)`, default `statusLag = 2_000 ms`) and waits `gracePeriodSeconds` after any outage recovery so users can top up margin before liquidations resume.
- You can also use the low-level `EL1Read.read(at, input, maxOutput, maxCoreAgeMs)` helper for one-off guarded calls.

### Never treat a failed read as zero
`try*` helpers return `(false, ...)` when a read is unavailable in the current block. A failed read (`ok == false` or `ReadFailed`) is **never** evidence of a zero balance, empty book, or absent position:
- Delayed-inbox, retryable, conditional, and express-lane transactions receive **no read supply**, so any caller can force reads in their own transaction to fail. Revert or defer and retry later.

### History retention, trailing heights & timestamps
- **Trailing heights:** Fill reads (`0x8F2`–`0x8F5`) and order reads (`0x8FB`–`0x8FD`) may trail the block's pinned height by up to 100 heights and return their own `height`.
- **Bounded history retention (`orderByCloid`, `userOrderStatuses`, `userFills`):** Status and fill histories are retained only within each feed's rolling window (`orderStatusesAnchor()` / `fillsAnchor()` report `windowMs`, `maxItems`, and `sinceMs` — e.g. ~1 h / 1,000 statuses and ~24 h / 500 fills per user; a node restart or failover can shorten history).
  - Once a completed order leaves the status window, `orderByCloid` returns `working == false`, `state == 0` (`ORDER_STATE_UNKNOWN`), `filledSz == 0`. Treat `state == 0` as *"no status known since `completeSinceMs`"* — **never** "unfilled" or "never placed" unless `completeSinceMs <= orderPlacedAtMs`.
  - History pages (`EL1Read.historyPage(seq)`) are absolute (`seq / 10`), the oldest retained page can be partially evicted (index an item at `seq - max(first, page * 10)`, not `seq % 10`), and cursors reset to `first == next == 0` when a user's entire retained history expires.
- **Range reads (`0x8FE` `priceRange`, `0x8FF` `bboRange`):** Revert if `[from, to]` contains an intermediate height that HyperBFT skipped.
- **Block numbers & timestamps:** `CoreSnapshot.pinnedBlock` is the Elysium L2 block number (`ArbSys(0x64).arbBlockNumber()`), not Solidity's parent-chain `block.number`. `EL1Read.blockTimeMs()` returns this block's sequencer-attested millisecond timestamp (`blockTimeMs() / 1000 == block.timestamp`).

## Sending Transactions That Read HyperCore (EIP-2930 Access Lists)

- **Read-only `eth_call`:** Works directly — no access list needed.
- **Onchain transactions reading `0x800`–`0x8FF` (except `0x809` `l1BlockNumber`):** Elysium uses **Pure EIP-2930 declared reads**. Before submitting a transaction:
  1. Call `eth_createAccessList` on the exact transaction and check for errors.
  2. Keep the returned `accessList` (including any chunked keys at `0x0000000000000000000000000000000000000E16` for calldata longer than 32 bytes) through both `eth_estimateGas` and transaction submission.
  - Warm addresses alone do not supply data — omitting a read's declared slot keys reverts `EL1ReadUnavailable(2)` (and `eth_estimateGas` rejects undeclared calls pre-sign).
- **Per-transaction limits:**
  - **256** total access-list slots.
  - **32** distinct **fast** queries (`0x800`–`0x803`, `0x805`–`0x808`, `0x80A`–`0x80C`, `0x80E`–`0x814`).
  - **8** distinct **heavy** queries (`0x804`, `0x80D`, `0x8EF`, `0x8F0`–`0x8FF`). Heavy reads are restricted to EOA senders and subject to a `max-heavy-tx-bytes` cap (47,500 B per tx), above which the sequencer drops the transaction fee-free (`-32003`).
- Leave gas headroom above the tight `eth_estimateGas` result so `EL1Read.tryRead`'s EIP-150 63/64 guard passes.

#### RPC without a HyperCore source
`eth_call`, `eth_estimateGas`, and `eth_createAccessList` answer `0x800`–`0x8FF` reads only when the RPC node has a HyperCore source configured (Nitro's `--execution.sequencer.el1read.hlcore-url`). On a node without one, every such read reverts `EL1ReadUnavailable(2)` in simulation even when declared, and `eth_createAccessList` only discovers keys up to the first read that reverts. Onchain transactions still execute normally. Until the node is fixed:
- build the access list yourself: for each read, add the precompile address with key `abi.encode(input)` (32-byte inputs; longer inputs use chunked keys at `0x0000000000000000000000000000000000000E16`);
- send with an explicit gas limit instead of `eth_estimateGas`, leaving headroom for `readCost` and the 63/64 guard.

## Gas Capping & Starvation Protection

`EL1Read` handles precompile gas safety automatically so you don't have to hardcode gas limits:

- **Live gas capping:** A HyperCore-reverted read consumes all gas forwarded to it. Every `EL1Read` call queries `0xE15.readCost(at, inputLen, maxOutput)` first (default formula: `1_000 + 33 * (inputBytes + max(32, outputBytes))`) so immutable contracts keep working if read gas changes. Unavailable (`EL1ReadUnavailable`) or value-bearing (`EL1ReadNoValue`) calls charge only the 32-byte answer price and refund the rest.
- **Gas-starvation defense:** Before `staticcall`, `tryRead` checks EIP-150's 63/64 rule (`gasleft() >= 3_000 && ((gasleft() - 3_000) * 63) / 64 >= gasLimit`) and reverts `ReadFailed` if gas is starved — preventing an attacker from forcing a `try*` reader to return `ok == false`.
- **Large-output reads need ~555k gas:** `tokenInfo` (`0x80C`), `tokenSupply` (`0x80D`), and `delegations` (`0x804`) quote `MAX_OUTPUT = 16_384` (`542,728` gas at default pricing). Any function that reads them — including `ElysiumTokenLib.{evmToCoreWei,coreWeiToEvm,szToCoreWei,coreWeiToSz,spotPx1e8}` — needs ~555k gas remaining to pass the 63/64 guard.
- **Reply validation:** Fixed-size and array/order readers validate exact byte lengths and canonical ABI framing, reverting `MalformedReply(at, length)` on truncated, padded, or malformed responses.

## Integer Scales & Asset IDs

`Fill`, `Order`, `OrderStatus`, and `Level` use **HyperCore / HyperEVM integer scales** (not `1e18` fixed-point):

| Field | Scale | Helper in `ElysiumTokenLib` |
|---|---|---|
| Perp prices (`markPx`, `oraclePx`, `Level.px`, `Order.limitPx`) | `10^(6 - szDecimals)` (also reported as `l2BookInfo().pxDecimals`) | `markPx1e8`, `oraclePx1e8` (lifts to `1e8` for `EL1Actions`) |
| Spot & outcome prices (`spotPx`, `Level.px`) | `10^(8 - baseSzDecimals)` (`l2BookInfo().pxDecimals`) | `spotPx1e8` (lifts to `1e8` for `EL1Actions`) |
| Order & book sizes (`sz`, `origSz`, `filledSz`) | `10^szDecimals` (`l2BookInfo().szDecimals`) | `szToCoreWei`, `coreWeiToSz` |
| Perp & HIP-3 fill money (`closedPnl`, `fee`, `builderFee`, `deployerFee`) | USD at `1e6` (`fee` includes `builderFee`) | `PERP_USD_DECIMALS = 6`, `fillFeeDecimals`, `fillPnlDecimals` |
| Spot & outcome fill money | Relevant token's `weiDecimals` | `fillFeeDecimals`, `fillPnlDecimals`, `fillEndPosition` |
| Hourly funding rate (`0x8EF` `Funding.rate`) | `1e10` (positive when longs pay shorts) | `FUNDING_RATE_DECIMALS = 10`, `fundingRateToYearlyBps` |

Unified asset-ID helpers live in [`ElysiumTokenLib`](../src/libraries/ElysiumTokenLib.sol): `spotAssetId`, `hip3PerpAssetId`, `outcomeSideAssetId` (enforcing binary sides `0`/`1`), `isCorePerp`, `isSpot`, `isHip3Perp`, `isPerp`, `isOutcome`, `perpDex`, `perpAsset`, `assetToPerp`, `assetToSpot`, and `assetToOutcome`.
