# Elysium CoreWriter Reference (`EL1Write`)

## Precompiles & Storage Scope

Elysium exposes **three** `EL1Write` precompiles (none is HyperEVM's `0x3333333333333333333333333333333333333333`):

| Precompile | Constant | Address | Role |
|---|---|---|---|
| Canonical lane | `EL1Write.CANONICAL` | `0x0000000000000000000000000000000000003333` | Sequencer-feed proof lane |
| Attested lane | `EL1Write.ATTESTED` | `0x0000000000000000000000000000000000003334` | DVN-attested proof lane |
| Shared registry | `EL1Write.REGISTRY` | `0x0000000000000000000000000000000000003335` | Shared account links, callback cost quotes, pricing params, `lanes()` / `isLane()` |

- **Shared on `0x3335` (`REGISTRY`):** HyperCore account links (`EL1Write.setLink`, `advanceHighestR`, `linkOf`, `coreAccountOf`), callback pricing parameters, and `callbackCost` / `callbackCostOf` / `fillCallbackCost`.
- **Per-lane on `0x3333` / `0x3334`:** submitter leases (`declareSubmitter` / `followOperator`), callback escrow (`fundCallbacks`, `withdrawCallbacks`, `callbackBalanceOf`, `callbackRefundableOf`), `intentId` derivation (`elysium-intent-id/v1`), and `Intent` emission logs.

## Account Setup

1. **Link a HyperCore account (on `0x3335`):** call `EL1Write.setLink(epoch, highestR, coreAccount)` from your contract, and approve the enclave's derived agent on HyperCore for `coreAccount`.
   - `epoch` and `highestR` are `uint32` (224-bit link word; wider words revert `LinkEpochOutOfRange`, zero `core` reverts `LinkCoreAccountZero`).
   - `highestR` can never decrease; changing `coreAccount` requires strictly increasing `highestR` (`IndexNotMonotonic`).
2. **Submitter lease:** accounts default to following the lane's operator (`FOLLOW_OPERATOR`) unless pinned or revoked via `declareSubmitter(instance, notBeforeParent)` (using parent-chain `block.number`, strictly in the future).

## Supported Actions (`EL1Actions`)

Every encoder produces `version(1) || uint24 id (BE) || abi.encode(params)` using dense action numbering:

| Category | Encoder | Action ID | Words | Notes |
|---|---|---|---|---|
| Orders & lending | `limitOrder` | `1` | 7 | `limitPx` & `sz` are `1e8` (see `ElysiumTokenLib`); `tif` ∈ `{1=ALO, 2=GTC, 3=IOC}`; `cloid == 0` auto-filled with `EL1Write.cloidFor(intentId)` |
| | `cancelByOid` | `10` | 2 | |
| | `cancelByCloid` | `11` | 2 | `cloid == 0` is a no-op on HyperCore |
| | `borrowLend` | `15` | 3 | `0 = supply`, `1 = withdraw` |
| | `modifyOrder` | `0x010000` | 9 | Replaces `targetCloid`; replacement `cloid == 0` auto-filled; `expiresAfter` Unix ms (`0` = none) |
| Batches (1–39, IP weight 1) | `batchCancelByCloid` | `0x010100` | `1 + 2n` | |
| | `batchCancelByOid` | `0x010101` | `1 + 2n` | |
| | `batchLimitOrder` | `0x010102` | `1 + 7n` | Zero element cloids become `EL1Write.batchCloid(intentId, i)` |
| | `batchModify` | `0x010103` | `1 + 8n` | 8-word `IEL1Write.ModifyElem` (no per-element deadline) |
| | `batchLimitOrderDeadline` | `0x010104` | `2 + 7n` | One non-zero `uint64 expiresAfter` (Unix ms) for the whole batch |
| | `batchModifyDeadline` | `0x010105` | `2 + 8n` | One non-zero `uint64 expiresAfter` (Unix ms) for the whole batch |
| Transfers & margin | `usdClassTransfer` | `7` | 2 | `ntl` in USD `1e6` (`ElysiumTokenLib.usdcWeiToPerp`); enclave signs as `agentSendAsset` |
| | `setAbstraction` | `16` | 2 | `1 = disabled`, `2 = unifiedAccount`, `3 = portfolioMargin` (`agentSetAbstraction`) |
| | `updateLeverage` | `0x010001` | 3 | Enclave rejects `leverage == 0` |
| | `updateIsolatedMargin` | `0x010002` | 4 | `ntli` in USD `1e6` |
| | `subAccountTransfer` | `0x010004` | 3 | `usd` in USD `1e6` |
| | `subAccountSpotTransfer` | `0x010005` | 4 | Spot `wei` |
| | `agentSendAsset` | `0x01000a` | 6 | Perp dex = `0`, spot dex = `type(uint32).max` |
| HIP-4 outcomes | `splitOutcome`, `mergeOutcome`, `mergeQuestion`, `negateOutcome` | `17` | 4 | Trade outcome sides via `ElysiumTokenLib.outcomeSideAssetId(outcome, side)` |
| Account config | `scheduleCancel` / `unsetScheduledCancel` | `0x010003` | 1 | `timeMs` Unix ms (`0` = unset) |
| | `createSubAccount` | `0x010006` | 1 | 1–32 printable ASCII (`0x21`–`0x7e`) |
| | `claimRewards` | `0x010007` | 0 | 4-byte envelope only |
| | `setReferrer` | `0x010008` | 1 | 1–32 printable ASCII (`0x21`–`0x7e`) |
| | `toggleBigBlocks` | `0x010009` | 1 | |
| | `requestEvmContract` | `0x01000b` | 3 | `int8 evmExtraWeiDecimals` sign-extended |

## Emit Tiers & Callback Escrow

- **Fire-and-forget:** `lane.emitIntent(action)` or fused batch helpers (`batchPlace`, `batchModify`, `batchPlaceWithDeadline`, `batchModifyWithDeadline`, `batchCancelByCloid`, `batchCancelByOid`).
- **With confirmations (`0..64`):** `lane.emitIntentWithConfirmations(action, confirmations)`.
- **Full options (confirmations, barrier, verdict & fill callbacks):** `lane.emitIntentWithOptions{value: ...}(action, opts)` (selector `0x06972d5e`).

### Quoting, Reserving & Refunds
- **`callbackTo` must be `address(this)` (the emitting contract) or `address(0)`** — any other address reverts `CallbackNotToCaller`.
- **Set a positive `opts.callbackGasPrice` (`>= REGISTRY.minCallbackGasPrice()`) before quoting:** quoting with `0` or a price below the floor reverts `CallbackGasPriceBelowFloor` (matching the lane emit check).
- Quote exact on-chain minimums in the same frame via `EL1Write.quoteCallback(action, opts)`:
  - Calls `REGISTRY.callbackCostOf(action, callbackGasLimit, gasPrice)` (exact for scalar `324B` and `n`-element batch `548 + 128n` verdicts) and `REGISTRY.fillCallbackCost(fillGasLimit, gasPrice)` (`388B` fill reports).
  - Reserves `opts.maxVerdictFee + opts.maxFillFee * fillCopies` from escrow (`CallbackEscrowReserved`). Underpriced caps revert (`VerdictFeeTooLow` / `FillFeeTooLow`).
- **Recommended headroom (integrator-chosen):** `EL1Write.quoteCallback` returns the bare `1.0x` on-chain protocol minimum, whereas the off-chain deliverer sizes delivery transactions with a `9/8` (`1.125x`) L1 poster-price margin and holds any callback whose worst-case delivery cost exceeds `maxVerdictFee` or `maxFillFee` (batch verdicts are especially sensitive because L1 data gas is a larger share of their quote).
  - Set `opts.callbackGasPrice` to at least **`1.5x–2x` `REGISTRY.minCallbackGasPrice()`** (or live base fee + priority buffer).
  - Set `opts.maxVerdictFee` and `opts.maxFillFee` to **`1.5x`** the quoted `vCost` / `fCost` (strictly `> 1.125x` to clear the deliverer's `9/8` poster margin plus any L1 data-price jitter between emit and delivery), and reserve `opts.maxVerdictFee + opts.maxFillFee * fillCopies`.
  - After delivery, the collector bills actual gas used and refunds all unused reserve back to your escrow (`CallbackEscrowRefunded`, tracked in `callbackRefundableOf`), so headroom only temporarily locks extra escrow without increasing settled cost.

## Sealed Callbacks (`IEL1WriteCallback`, `VerdictLib`, `ElysiumCoreLinked`, `FillStreamLib`)

Implement `IEL1WriteCallback` (or individual `IEL1WriteVerdictReceiver`, `IEL1WriteBatchVerdictReceiver`, `IEL1WriteFillReceiver`). Each rule below closes a way an honest verdict is refused, lost, or applied twice. The README has a complete receiver.

**1. Verify the signature, never `msg.sender`.** Anyone may relay a signed verdict; deliveries usually come from `VerdictDispatcher`, which batches many. For relay authentication, the signature is the only check that means anything:
- `VerdictLib.requireSignedBy(agent, intentId, status, coreHeight, filledSz, signature)` (or `VerdictLib.recover(...)`)
- `VerdictLib.requireBatchSignedBy(agent, intentId, status, coreHeight, statuses, keys, oids, filledSzs, signature)` (or `VerdictLib.recoverBatch(...)`)
- `VerdictLib.decodeFill(fill)` + `VerdictLib.requireFillSignedBy(agent, intentId, fill, signature)` (or `VerdictLib.recoverFill(...)`)

Unfamiliar nonzero statuses (scalar, batch, or element) are signature-verified over the **raw wire status** first and then treated as `Unknown` (`STATUS_UNKNOWN` / `EL_UNKNOWN` via `VerdictLib.statusOrUnknown`, `batchStatusOrUnknown`, `elementStatusOrUnknown`, or `FillStreamLib.settle` / `note*Batch`). Zero is always rejected.

> **Host-witnessed fill reports (`onFillVerdict`):** Unlike HyperCore-attested `EL1Read` state, every field of a signed fill report (`VerdictLib.Fill`, including `px`, `sz`, `cumSz`, `cumQuote`, `FILL_CROSSED`, and `FILL_TERMINAL`) is **the executor host's word**, bounded by the enclave only against the order chain it subscribed (price checked on the limit side only; `cumSz` bounded by the chain's additive `cum_bound`, which widens across modifies). Do **not** pay out proceeds or release value from fill-report totals alone, and cross-check with `EL1Read.orderByCloid` / `openOrders` / `userFills` before settling proceeds or assuming `TERMINAL` means nothing rests (see [FILL_STREAMS.md](FILL_STREAMS.md#trust-boundary-host-witnessed-fill-fields)).

**2. Record the agent at emit, use `placedBy` for fills, and rotate ahead of expiry.**
- The enclave signs every verdict of an intent with the agent of the link word the lane copied into its `Intent` log at emission (`epoch << 192 | highestR << 160 | core`). A rotation, an epoch migration or a relink changes the agent for later intents only. Verdicts of earlier intents, and fill reports of orders placed before the change, keep arriving under the earlier agent for as long as the orders rest.
- **HyperCore agent approvals expire** (up to ~180 days from approval; remaining validity observed as short as ~60 days) and are also dropped if the HyperCore account balance hits zero. Because neither Elysium nor the enclave can observe `validUntil`, an expired agent fails silently on HyperCore until rotated — monitor `extraAgents.validUntil` offchain and rotate periodically via `CoreAccount.rotateAndSync` ahead of expiry (see [CORE_ACCOUNT.md](CORE_ACCOUNT.md#42-enclave-agent-rotation--elysium-sync)).
- `ElysiumCoreLinked.onAgentRotated` updates `currentAgent` and records each rotated agent in `knownAgents` automatically when the HyperEVM `CoreAccount` rotation sync lands.
- In the emitting transaction, record the active agent for every place and modify intent with `_recordIntentAgent(intentId)`.
- In `onVerdict` and `onBatchVerdict`, verify against `_activeIntentAgent(intentId)` (or `VerdictLib.recover*` + `_requireIntentAgent(intentId, signer)`). This binds each intent strictly to its emit-time agent and rejects unemitted intent IDs.
- In `onFillVerdict`, decode `fill` first (`VerdictLib.decodeFill(fill)`) and verify against `_activeIntentAgent(f.placedBy)` — **not `intentId`** — because a fill report is signed by the agent of the intent (`f.placedBy`) that placed the resting order (which may be a post-rotation modify).
- If an old agent key ever needs to be invalidated, remove it via `_revokeAgent(agent)` from a gated admin function (stale rotation tickets cannot resurrect a revoked agent, and `_activeIntentAgent` immediately stops returning it).

**3. Apply each delivery once (`FillStreamLib`).** A signed verdict is public calldata, and its signature binds only `(chainId, receiver, intentId, fields)`, so anyone can deliver it again. [FILL_STREAMS.md](FILL_STREAMS.md) explains the library, when you need all of it, and how to wire it.
- **Settle each intent once.** A scalar `STATUS_UNKNOWN` (or a verified unfamiliar nonzero scalar status) may be replaced once, and only by `STATUS_ACCEPTED` or `STATUS_REJECTED`. `FillStreamLib.settle`, `notePlace`, `noteModify`, `notePlaceBatch` and `noteModifyBatch` enforce this and revert `AlreadySettled` on anything else.
- **A batch's `Refused`, `Shed`, `NotSubmitted` and `Unknown` arrive through scalar `onVerdict`**, not `onBatchVerdict`, so a contract that emits batches needs both callbacks. A batch's `Unknown` is final in practice: the enclave never replaces it, so reconcile each element by cloid.
- **Apply each fill report once per `(intentId, seq)`.** `FillStreamLib.applyFill` (or `onFill`) reverts `FillAlreadySeen` on a repeated `seq`. It also applies the stream rules R2–R4 (position is a running max, reports on never-rested elements are ignored, `TERMINAL` ends the stream), and needs `expectModify(placeId, element, modifyId)` in the transaction that emits each modify. Indexers listening for fill events should subscribe to `FillAccepted` and `FillIgnored`.

**4. Check gas before you settle.** The signature does not bind the gas a relayer offers. If you settle and then run your reaction in a `try`, a relayer can offer just enough gas for the settle and let the reaction run out of gas. The verdict is then settled with its reaction lost, and your replay guard refuses the honest delivery that follows. Call `VerdictLib.requireGas(VerdictLib.forwardable(reactionGas, overhead))` before settling. Measure `overhead` (everything between the check and the reaction's first statement on the costliest branch); don't estimate it.

**5. Keep a timeout on every pending intent.**
- On silence, `STATUS_UNKNOWN` (`6`), or `STOPPED` (`8`, verified as an unfamiliar nonzero status and treated as `STATUS_UNKNOWN`), check open orders and fills through `EL1Read` before retrying. `STATUS_NOT_SUBMITTED` (`4`) is retry-safe under the sealed enclave.
- Some intents get no verdict at all, and a delivery that is mined and reverts is terminal: it is not resent. The two are distinguishable onchain. `VerdictDispatcher` logs `Delivered(index, ok = false, ...)` for a call that reverted, and `Unattempted(index)` for an item it skipped and will resend in a later batch. The reverted verdict stays public in the delivery's calldata, so once your receiver is fixed you can relay it yourself.

## HyperCore Request Budget & Batching

Every HyperCore account has an address-based request cap of `10,000 + floor(cumulative_volume_usd) + reserved_weight` (see [Hyperliquid rate limits](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/rate-limits-and-user-limits)). Exceeding it throttles the address to **1 request per 10 seconds**.

- **Batching (`batchLimitOrder*`, `batchModify*`, `batchCancel*`):** 1–39 orders in one batch cost **1 unit of exchange IP weight**, while each order still counts toward the address request cap (e.g. 39 batched orders cost **1 IP weight** and **39 address requests**).
- **Prefer `modifyOrder` / `batchModify*` over cancel + place:** cuts address request burn in half on every requote.
- **`reserveRequestWeight` (`0.0005 USDC/req`):** cannot be called by an enclave agent key or HyperEVM CoreWriter, so a contract cannot self-fund request weight onchain — however, any external EOA with Perps USDC can top up an existing contract's HyperCore address offchain via `reserveRequestWeight` with `"destination": "<coreAccount>"`.
