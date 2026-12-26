# Writing to HyperCore (`EL1Write`)

`EL1Write` lets an Elysium smart contract place orders, manage margin, and run account actions directly on HyperCore — without holding a private key.

## How It Works

1. **Link your HyperCore account:** Your Elysium contract registers which HyperCore account it controls (`coreAccount`), and that HyperCore account approves an enclave-derived API wallet ("agent") to sign actions on its behalf.
2. **Emit an action:** Your contract encodes a HyperCore action with `EL1Actions` and calls an `EL1Write` precompile on Elysium (`EL1Write.CANONICAL`).
3. **Enclave executes on HyperCore:** The Elysium signing enclave watches emitted intents, signs the action with your approved API agent, and submits it to HyperCore.
4. **Optional callbacks back to Elysium:** If you request callbacks, the enclave signs the execution outcome (**verdict**) — and optionally ongoing **fill reports** for resting orders — and delivers them back to your contract.

> **Not HyperEVM's `CoreWriter`:** Elysium's `EL1Write` precompiles live at `0x0000000000000000000000000000000000003333`–`3335`, whereas HyperEVM's `CoreWriter` lives at `0x3333333333333333333333333333333333333333`. `EL1Write` supports all agent-signable HyperCore actions (orders, modifies, batches, margin, HIP-4 outcomes, sub-accounts); master-only actions like `spotSend` or `vaultTransfer` run through your HyperEVM [`CoreAccount`](CORE_ACCOUNT.md).

## Precompiles

| Precompile | Constant | Address | What it does |
|---|---|---|---|
| Canonical lane | `EL1Write.CANONICAL` | `0x0000000000000000000000000000000000003333` | **Default lane** — fast sequencer-feed execution |
| Attested lane | `EL1Write.ATTESTED` | `0x0000000000000000000000000000000000003334` | Alternative lane using DVN-attested proofs |
| Shared registry | `EL1Write.REGISTRY` | `0x0000000000000000000000000000000000003335` | Stores your HyperCore account link and quotes callback fees |

- **Which lane should I use?** Use `EL1Write.CANONICAL` unless you specifically need DVN-attested delivery.
- **Shared vs. per-lane state:** Your HyperCore account link (`REGISTRY`) is shared across both lanes. Your callback HYPE escrow (`fundCallbacks` / `withdrawCallbacks`) and intent IDs are isolated per lane.

## Account Setup

**Recommended:** Pair your Elysium contract with a HyperEVM [`CoreAccount`](CORE_ACCOUNT.md) and inherit `ElysiumCoreLinked`. It handles linking, agent derivation, and agent rotation automatically.

If you are linking manually (e.g. to an existing HyperCore account you manage offchain):

1. **Activate `coreAccount` on HyperCore.** Send it any small amount from an activated account that also has 1 USDC spare for the [one-time activation fee](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/activation-gas-fee), then confirm the HyperCore `/info` `userRole` query returns `"user"`.
   - `setLink` and the emit functions do **not** check this. If `coreAccount` doesn't exist, your transactions still succeed on Elysium but the actions never reach HyperCore: you get `STATUS_NOT_SUBMITTED` if you requested a callback, and possibly no signal at all.
2. **Approve the enclave agent on HyperCore**, confirm that `userRole` for the agent address returns `"agent"` with `coreAccount` as its `user` (`extraAgents` omits unnamed agents), then call `EL1Write.setLink(epoch, highestR, coreAccount)` from your Elysium contract:
   - `coreAccount`: the HyperCore account executing your actions.
   - `epoch`: the active enclave key generation (start with the current network epoch; only increases on an enclave key migration).
   - `highestR`: your agent rotation counter. Increment it whenever you rotate your API agent (`EL1Write.advanceHighestR(newR)`) or switch to a new `coreAccount` — older agent indices are retired permanently and can never be reused.
3. **Keep your agent fresh:** HyperCore API-wallet approvals expire (up to ~180 days from approval; remaining validity observed as short as ~60 days) and are also dropped if your HyperCore account balance hits zero. Because neither Elysium nor the enclave can see `validUntil`, monitor `extraAgents.validUntil` offchain and rotate periodically via `CoreAccount.rotateAndSync` ahead of expiry (see [CORE_ACCOUNT.md](CORE_ACCOUNT.md#42-enclave-agent-rotation--elysium-sync)).
4. **Submitter selection (optional):** By default, contracts automatically follow the lane's active operator (`FOLLOW_OPERATOR`) — no configuration is needed unless you want to pin a specific enclave instance with `declareSubmitter`.

## Encoding & Emitting Actions

Encode any HyperCore action with `EL1Actions` and submit it to a lane:

```solidity
import {EL1Actions} from "elysium-lib/libraries/el1write/EL1Actions.sol";
import {EL1Write} from "elysium-lib/libraries/el1write/EL1Write.sol";

// Fire-and-forget GTC limit order (leaving cloid == 0 auto-derives EL1Write.cloidFor(intentId))
bytes memory action = EL1Actions.limitOrder(
    asset,          // unified asset ID (perp, spot, HIP-3 perp, or outcome side)
    true,           // isBuy
    limitPx1e8,     // price in 1e8 fixed-point (see ElysiumTokenLib)
    sz1e8,          // size in 1e8 fixed-point
    false,          // reduceOnly
    EL1Actions.TIF_GTC,
    0               // cloid (0 = auto-derived)
);
bytes32 intentId = EL1Write.CANONICAL.emitIntent(action);
```

There are three ways to emit:

- **Fire-and-forget:** `lane.emitIntent(action)` — or the fused batch helpers (`batchPlace`, `batchModify`, `batchPlaceWithDeadline`, `batchModifyWithDeadline`, `batchCancelByCloid`, `batchCancelByOid`).
- **With confirmation delay (`0..64` blocks):** `lane.emitIntentWithConfirmations(action, confirmations)`.
- **With callbacks & fill reports:** `lane.emitIntentWithOptions{value: ...}(action, opts)` — lets you request execution verdicts, resting-order fill reports, confirmation depth, and ordering barriers.

## Callbacks & Fee Escrow

When you request callbacks via `emitIntentWithOptions`, you pre-pay for delivery in HYPE — either inline via `{value: ...}` or ahead of time via `lane.fundCallbacks(address(this))`. Each lane tracks two separate escrow counters per account:

- **`callbackBalanceOf(account)` (available & withdrawable):** Uncharged HYPE on the lane. Emits draw from it, `withdrawCallbacks(amount)` withdraws from it, and the collector credits unused fee refunds **back into `callbackBalanceOf`** after settlement.
- **`callbackRefundableOf(account)` (outstanding unsettled charges):** Total reserved callback charges currently held by the collector awaiting settlement. It goes **up** at emit time and goes **down** when the collector settles (refunding unused HYPE back to `callbackBalanceOf` and retiring actual gas spent). You cannot withdraw `callbackRefundableOf` directly.

### Quoting Fees

1. **Send callbacks to yourself:** Set `opts.callbackTo = address(this)` (any other non-zero address reverts).
2. **Pick a gas price above the floor:** Set `opts.callbackGasPrice` to at least **`1.5x–2x` `EL1Write.REGISTRY.minCallbackGasPrice()`** *before* calling `quoteCallback` (quoting with `0` or below the floor reverts).
3. **Quote and add `1.5x` fee-cap headroom:**
   ```solidity
   (uint256 vCost, uint256 fCost,) = EL1Write.quoteCallback(action, opts);
   opts.maxVerdictFee = (vCost * 3) / 2;
   opts.maxFillFee = (fCost * 3) / 2; // if requesting fill reports
   ```
   `quoteCallback` returns the bare `1.0x` on-chain minimum (sizing both scalar and batch verdicts plus any requested fill copies). Adding `1.5x` headroom clears the off-chain deliverer's `9/8` (`1.125x`) data-fee margin and short-term fee jitter so callbacks aren't held back; unused reserve is always refunded.

## Handling Callbacks Safely

Implement `IEL1WriteCallback` (or only the hooks you need: `IEL1WriteVerdictReceiver`, `IEL1WriteBatchVerdictReceiver`, `IEL1WriteFillReceiver`). For working end-to-end receivers, see [examples/QuickstartTrader.sol](../examples/QuickstartTrader.sol) and [test/helpers/FillStreamReceiver.sol](../test/helpers/FillStreamReceiver.sol).

Follow these five rules so callbacks can never be forged, replayed, starved, or misread:

### 1. Authenticate by signature, never `msg.sender`
Anyone can relay a signed callback (in production, `VerdictDispatcher` batches deliveries for many contracts). Never check `msg.sender` — verify the enclave agent's signature instead:
- Scalar verdict: `VerdictLib.requireSignedBy(agent, intentId, status, coreHeight, filledSz, signature)`
- Batch verdict: `VerdictLib.requireBatchSignedBy(agent, intentId, status, coreHeight, statuses, keys, oids, filledSzs, signature)`
- Fill report: `VerdictLib.decodeFill(fill)` + `VerdictLib.requireFillSignedBy(agent, intentId, fill, signature)`

Unfamiliar nonzero statuses (e.g. new future status codes) are signature-verified over the **raw wire status** first and then normalized to `Unknown` via `VerdictLib.statusOrUnknown` / `batchStatusOrUnknown` / `elementStatusOrUnknown` (or `FillStreamLib`). Zero is always rejected.

> **Host-witnessed fill reports (`onFillVerdict`):** Unlike HyperCore-attested `EL1Read` state, every field of a signed fill report (`VerdictLib.Fill`, including `px`, `sz`, `cumSz`, `cumQuote`, `FILL_CROSSED`, `FILL_TERMINAL`, and `FILL_STOPPED`) is **the executor host's word**, bounded by the enclave only against the order chain it subscribed (price checked on the limit side only; `cumSz` bounded by the chain's additive `cum_bound`, which widens across modifies). Do **not** pay out proceeds or release value from fill-report totals alone, and cross-check with `EL1Read.orderByCloid` / `openOrders` / `userFills` before settling proceeds or assuming `TERMINAL` means nothing rests (`FILL_STOPPED = 8` explicitly means the host stopped watching without confirming the order closed; see [FILL_STREAMS.md](FILL_STREAMS.md#trust-boundary-host-witnessed-fill-fields)).

### 2. Bind each intent to the agent active at emit time
The enclave signs every verdict of an intent with the agent that was active when that intent was emitted — rotating your agent only affects *future* intents, while resting orders keep receiving verdicts and fills under their earlier agent.
- In the emitting transaction, record the active agent with `_recordIntentAgent(intentId)` (from `ElysiumCoreLinked`, which updates `currentAgent` and `knownAgents` automatically on `onAgentRotated`).
- In `onVerdict` / `onBatchVerdict`, verify against `_activeIntentAgent(intentId)`.
- In `onFillVerdict`, decode `fill` first and verify against **`_activeIntentAgent(f.placedBy)`** — **not `intentId`** — because a fill report is signed by the agent of the intent (`f.placedBy`) that placed the currently resting order (such as a post-rotation modify).
- If an old agent key ever needs to be invalidated, call `_revokeAgent(agent)` from a gated admin function.

### 3. Apply each delivery once (`FillStreamLib`)
Signed callbacks are public calldata, so anyone can replay them. Use [`FillStreamLib`](FILL_STREAMS.md) for replay protection and cumulative fill tracking:
- **Verdicts settle once:** A scalar `STATUS_UNKNOWN` (or normalized unfamiliar nonzero status) may be replaced once by `STATUS_ACCEPTED` or `STATUS_REJECTED`; every other duplicate reverts `AlreadySettled`.
- **Implement `onVerdict` even for batches:** Batch-level failures (`Refused`, `Shed`, `NotSubmitted`, `Unknown`) arrive through scalar `onVerdict`, not `onBatchVerdict`. A batch's `Unknown` is never replaced — reconcile each element by cloid.
- **Fills apply once per `(intentId, seq)`:** `FillStreamLib.applyFill` reverts `FillAlreadySeen` on duplicates and enforces monotonic fill totals and modify tracking (`expectModify` at modify emit).

### 4. Check remaining gas before settling
Relayers control how much gas they forward to your callback. If you mark a verdict settled and then run your reaction inside a `try`, a relayer can forward just enough gas to settle while starving the reaction — permanently locking out the honest retry. Call `VerdictLib.requireGas(VerdictLib.forwardable(reactionGas, overhead))` *before* settling, using measured `overhead` for your costliest branch.

### 5. Keep a timeout and reconcile via `EL1Read` (outside callbacks)
- **Never call `EL1Read` data precompiles inside callbacks:** `VerdictDispatcher` executes `onVerdict`, `onBatchVerdict`, and `onFillVerdict` with an empty EIP-2930 `accessList` (and `ArbitrumRetryTx` does the same for `onAgentRotated` / `_afterAgentRotated`). Any `EL1Read` read (`0x800`–`0x8FF`, except `0x809`) inside a callback deterministically reverts `EL1ReadUnavailable(2)` on-chain; `0xE15` views (such as `blockTimeMs()`) remain callable. Record state in the callback and run `EL1Read` reconciliation in a separate transaction with `eth_createAccessList`.
- On silence, `STATUS_UNKNOWN` (`6`), an unfamiliar nonzero verdict status, or a `FILL_STOPPED` (`8`) fill report (which sets `Rung.needsReconcile`), check `EL1Read.orderByCloid`, `openOrders`, and `userFills` before retrying (remember `orderByCloid`'s bounded retention window — see [QUICKSTART.md](QUICKSTART.md#64-production-callback--reconciliation-safety-rules)). Only `STATUS_NOT_SUBMITTED` (`4`) means the enclave never submitted the action.
- **Common causes of `STATUS_NOT_SUBMITTED`:** the linked `coreAccount` isn't activated on HyperCore; the agent for the current `highestR` isn't approved yet, has expired, or was replaced; or the action's `expiresAfter` passed before submission. Fix the cause before retrying. Without a callback, these failures leave no signal on Elysium.
- A callback delivery that mines and reverts is **not resent** by `VerdictDispatcher` (it logs `Delivered(index, ok = false, ...)` vs. `Unattempted(index)` for skipped items that will be retried). Because the signed verdict remains public in the transaction calldata, you can replay it yourself once your receiver issue is fixed.

## Supported Actions (`EL1Actions`)

Every encoder returns `version(1) || uint24 actionId (BE) || abi.encode(params)`.

| Category | Encoder | Action ID | Notes |
|---|---|---|---|
| **Orders & lending** | `limitOrder` | `1` | `limitPx` & `sz` in `1e8` (see `ElysiumTokenLib`); `tif` ∈ `{1=ALO, 2=GTC, 3=IOC}`; `cloid == 0` auto-fills `EL1Write.cloidFor(intentId)` |
| | `cancelByOid` | `10` | Cancel resting order by HyperCore `oid` |
| | `cancelByCloid` | `11` | Cancel resting order by `cloid` (`0` is a no-op on HyperCore) |
| | `borrowLend` | `15` | `0 = supply`, `1 = withdraw` |
| | `modifyOrder` | `0x010000` | Replaces `targetCloid`; replacement `cloid == 0` auto-fills; `expiresAfter` Unix ms (`0` = none) |
| **Batches** (1–39 items, IP weight 1) | `batchCancelByCloid` | `0x010100` | Batch cancel by `(asset, cloid)` |
| | `batchCancelByOid` | `0x010101` | Batch cancel by `(asset, oid)` |
| | `batchLimitOrder` | `0x010102` | Zero element cloids become `EL1Write.batchCloid(intentId, i)` |
| | `batchModify` | `0x010103` | Uses `IEL1Write.ModifyElem` (no per-element deadline) |
| | `batchLimitOrderDeadline` | `0x010104` | Single non-zero `uint64 expiresAfter` (Unix ms) for the whole batch |
| | `batchModifyDeadline` | `0x010105` | Single non-zero `uint64 expiresAfter` (Unix ms) for the whole batch |
| **Transfers & margin** | `usdClassTransfer` | `7` | Move `ntl` USDC (`1e6`, `ElysiumTokenLib.usdcWeiToPerp`) between spot and perp |
| | `setAbstraction` | `16` | `1 = disabled`, `2 = unifiedAccount`, `3 = portfolioMargin` |
| | `updateLeverage` | `0x010001` | Enclave rejects `leverage == 0` |
| | `updateIsolatedMargin` | `0x010002` | Add/remove `ntli` in USD `1e6` |
| | `subAccountTransfer` | `0x010004` | Move `usd` (`1e6`) perp balance to/from sub-account |
| | `subAccountSpotTransfer` | `0x010005` | Move spot `wei` to/from sub-account |
| | `agentSendAsset` | `0x01000a` | Transfer across DEXes (`0` = perp, `type(uint32).max` = spot) |
| **HIP-4 outcomes** | `splitOutcome`, `mergeOutcome`, `mergeQuestion`, `negateOutcome` | `17` | Trade outcome sides via `ElysiumTokenLib.outcomeSideAssetId(outcome, side)` |
| **Account config** | `scheduleCancel` / `unsetScheduledCancel` | `0x010003` | Dead-man's switch in Unix ms (`0` = unset) |
| | `createSubAccount` | `0x010006` | 1–32 printable ASCII (`0x21`–`0x7e`) |
| | `claimRewards` | `0x010007` | No parameters |
| | `setReferrer` | `0x010008` | 1–32 printable ASCII (`0x21`–`0x7e`) |
| | `toggleBigBlocks` | `0x010009` | Toggle HyperEVM big blocks for this account |
| | `requestEvmContract` | `0x01000b` | Request HyperCore ↔ HyperEVM token link (`int8 evmExtraWeiDecimals`) |

## HyperCore Request Budget & Batching

Every HyperCore account has an address-based request cap of `10,000 + floor(cumulative_volume_usd) + reserved_weight` (see [Hyperliquid rate limits](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/rate-limits-and-user-limits)). Exceeding it throttles the address to **1 request per 10 seconds**.

- **Batching (`batchLimitOrder*`, `batchModify*`, `batchCancel*`):** 1–39 orders in one batch cost **1 unit of exchange IP weight**, while each order still counts toward the address request cap (e.g. 39 batched orders cost **1 IP weight** and **39 address requests**).
- **Prefer `modifyOrder` / `batchModify*` over cancel + place:** cuts address request burn in half on every requote.
- **`reserveRequestWeight` (`0.0005 USDC/req`):** cannot be called by an enclave agent key or HyperEVM CoreWriter, so a contract cannot self-fund request weight onchain — however, any external EOA with Perps USDC can top up an existing contract's HyperCore address offchain via `reserveRequestWeight` with `"destination": "<coreAccount>"`.
