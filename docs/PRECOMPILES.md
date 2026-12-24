# Elysium Precompiles Reference (`EL1Read`)

## `EL1Read` Semantics & Operational Notes

### Gas Capping & Gas-Starvation Defense
- Default read gas matches HyperEVM mainnet: `1_000 + 33 * (inputBytes + max(32, outputBytes))`.
- A read that HyperCore reverts consumes **all gas forwarded to it**; `EL1Read.tryRead` / `read` (and all typed readers) query live `0xE15.readCost(at, inputLen, maxOutput)` automatically so immutable contracts keep working if the chain owner updates read gas via `setReadGas`.
- Before issuing the `staticcall`, `tryRead` verifies EIP-150's 63/64 forwarding rule (`gasleft() >= 3_000 && ((gasleft() - 3_000) * 63) / 64 >= gasLimit`) and reverts `ReadFailed` if the caller starved gas or `0xE15.readCost` reverted. This prevents an attacker from starving gas to coerce a `try*` reader into returning `ok == false`.
- Large-output reads (`tokenInfo` `0x80C`, `tokenSupply` `0x80D`, `delegations` `0x804`) quote `MAX_OUTPUT = 16_384` (`542,728` gas at default pricing); callers—including `ElysiumTokenLib.{evmToCoreWei,coreWeiToEvm,szToCoreWei,coreWeiToSz,spotPx1e8}`—need ~555k gas remaining to pass the 63/64 guard.
- A read that the block cannot supply (`EL1ReadUnavailable(reason)`) or a value-bearing call (`EL1ReadNoValue()`) charges only the 32-byte answer price and refunds the rest.
- Typed readers enforce exact byte lengths / canonical ABI framing and revert `MalformedReply(at, length)` on truncated, padded, non-canonical, or zero-placeholder replies.

### Freshness, Liveness Guards & Failure Rules
- Typed readers (`markPx`, `l2Book`, `openOrders`, etc.) do **not** call `requireLive` internally: during a HyperCore upgrade halt or stall, precompiles still serve the last pinned snapshot.
- **DeFi contracts reading prices, books, or positions must guard freshness at their entrypoint** using `EL1Read.requireLive(maxCoreAgeMs)` (trading/quoting) or `EL1Read.requireLiveWithGrace(maxCoreAgeMs, gracePeriodSeconds)` (liquidations/borrowing after an outage). Different entrypoints can enforce different `maxCoreAgeMs` tolerances while paying the ~6,400 gas check once per call (and low-level `EL1Read.read(at, input, maxOutput, maxCoreAgeMs)` is also available).
- `requireLiveWithGrace` enforces `status == LIVE`, so its effective age bound is `min(maxCoreAgeMs, statusLag)` (default `statusLag = 2_000 ms`), whereas `0xE15.requireLive(maxCoreAgeMs)` permits `LAGGING` up to `maxCoreAgeMs`.
- **Never** treat a failed read (`ok == false` or `ReadFailed`) as an absent value or zero position. Delayed-inbox, retryable, conditional, and express-lane transactions receive no read supply, so any caller can force reads in their own transaction to fail. Revert or defer and retry later.
- Fill reads (`0x8F2`–`0x8F5`) and order reads (`0x8FB`–`0x8FD`) may trail the block's pinned height by up to 100 heights and report their own `height`.
- **Bounded history retention (`orderByCloid`, `userOrderStatuses`, `userFills`):** Status and fill histories are retained only within each feed's rolling window (`orderStatusesAnchor()` / `fillsAnchor()` report `windowMs`, `maxItems`, and `sinceMs`, e.g. ~1 h / 1,000 statuses and ~24 h / 500 fills per user, and a node restart or failover can shorten history). Once a completed order leaves the status window, `orderByCloid` returns `working == false`, `state == 0` (`ORDER_STATE_UNKNOWN`), `filledSz == 0` — `state == 0` means *"no status known since `completeSinceMs`"*, **never** "unfilled" or "never placed" unless `completeSinceMs <= orderPlacedAtMs`. History pages (`EL1Read.historyPage(seq)`) are absolute (`seq / 10`), the oldest page may be partially evicted (index at `seq - max(first, page * 10)`, not `seq % 10`), and cursors reset to `first == next == 0` when a user's entire retained history expires.
- Range reads (`0x8FE` `priceRange`, `0x8FF` `bboRange`) revert if `[from, to]` includes an intermediate height that HyperBFT skipped (committed only with its child).
- `CoreSnapshot.pinnedBlock` is the Elysium L2 block number (`ArbSys(0x64).arbBlockNumber()`), not Solidity's parent-chain `block.number`.
- `EL1Read.blockTimeMs()` returns this block's sequencer-attested millisecond timestamp (`blockTimeMs() / 1000 == block.timestamp`).

### Integer Scales & Extended Feeds
- `Fill`, `Order`, `OrderStatus`, and `Level` use **HyperEVM integer scales** (not `1e18` fixed-point):
  - Prices: `10^(6 - szDecimals)` for perps, `10^(8 - baseSzDecimals)` for spot and outcome markets (reported by `l2BookInfo` as `uint8 pxDecimals`).
  - Sizes: `10^szDecimals` (`uint8 szDecimals` from `l2BookInfo`).
  - Perp & HIP-3 `Fill` money fields (`closedPnl`, `fee`, `builderFee`, `deployerFee`): USD at `1e6` (`ElysiumTokenLib.PERP_USD_DECIMALS = 6`), with `fee` including `builderFee`. Spot & outcome money fields use the relevant token's `weiDecimals` (`ElysiumTokenLib.{fillFeeDecimals,fillPnlDecimals,fillEndPosition}`).
  - `Funding.rate` (`0x8EF` `fundingRate` / `fundingHistory`): hourly rate at `1e10` (`ElysiumTokenLib.FUNDING_RATE_DECIMALS = 10`, positive when longs pay shorts; convert with `ElysiumTokenLib.fundingRateToYearlyBps`).
- Unified asset-ID encoders/classifiers (`spotAssetId`, `hip3PerpAssetId`, `outcomeSideAssetId`, `isCorePerp`, `isSpot`, `isHip3Perp`, `isPerp`, `isOutcome`, `perpDex`, `perpAsset`, `assetToPerp`, `assetToSpot`, `assetToOutcome`) live in `ElysiumTokenLib` (with `outcomeSideAssetId` enforcing binary sides `0` and `1`).

### Pure EIP-2930 Declared Reads (Access-List Behavior)
- Elysium uses **Pure EIP-2930 declared reads** for on-chain precompile transactions:
  - **Read-only `eth_call`** needs no access-list declaration.
  - **Transactions reading `0x800`–`0x8FF` (except `0x809` `l1BlockNumber`)** must run `eth_createAccessList` on the exact call, check for errors, and keep the returned access list — including chunked keys at `0x0E16` for calldata longer than 32 bytes — through both `eth_estimateGas` and transaction submission.
  - **Warm addresses alone do not supply answers:** omitting a read's declared slot keys fails with `EL1ReadUnavailable(2)` (and `eth_estimateGas` rejects undeclared `EL1Read` calls pre-sign).
  - **Per-transaction limits & read tiers:** 256 access-list slots, 32 distinct fast queries (`0x800`–`0x803`, `0x805`–`0x808`, `0x80A`–`0x80C`, `0x80E`–`0x814`), and 8 distinct heavy queries (`0x804`, `0x80D`, `0x8EF`, `0x8F0`–`0x8FF`). Heavy reads are restricted to EOA senders and subject to a `max-heavy-tx-bytes` cap (47,500 B per tx), above which the sequencer drops the transaction fee-free (`-32003`).
  - **Missing data is unavailable, never zero:** treat failed/unsupplied reads as unavailable and retry later, and leave gas headroom above the tight estimate for `EL1Read.tryRead`'s EIP-150 63/64 guard.

#### RPC without a HyperCore source
`eth_call`, `eth_estimateGas` and `eth_createAccessList` answer `0x800`–`0x8FF` reads only when the RPC node has a HyperCore source configured (Nitro's `--execution.sequencer.el1read.hlcore-url`). On a node without one, every such read reverts `EL1ReadUnavailable(2)` in simulation, even when declared, and `eth_createAccessList` only discovers keys up to the first read that reverts. Transactions still execute normally on chain. Until the node is fixed:
- build the access list yourself: for each read, the precompile address with key `abi.encode(input)` (32-byte inputs; longer inputs use chunked keys at `0x0E16`);
- send with an explicit gas limit instead of `eth_estimateGas`, leaving headroom for `readCost` and the 63/64 guard.
