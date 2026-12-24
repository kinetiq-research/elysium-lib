# Tracking Verdicts & Fill Streams (`FillStreamLib`)

`FillStreamLib` ([src/libraries/el1write/FillStreamLib.sol](../src/libraries/el1write/FillStreamLib.sol)) is the onchain bookkeeping layer for [`EL1Write`](EL1WRITE.md) callbacks. It prevents verdict and fill replays, handles out-of-order deliveries, and tracks cumulative filled size across order modifications (invariants R1–R4).

## Do You Need `FillStreamLib`?

Pick the lightest pattern that fits your protocol:

| What your contract does | Recommended pattern |
|---|---|
| **Verdict only** (IOC/market orders, cancels, transfers, margin ops) | Use `FillStreamLib.settle` (or `notePlace` / `notePlaceBatch` for orders) as a replay guard; leave `maxFills = 0`. |
| **Resting orders, checked later on demand** | Leave `maxFills = 0` and query `EL1Read.orderByCloid(coreAccount, asset, cloid)` when needed (zero-cloid emits use `EL1Write.cloidFor(intentId)` or `EL1Write.batchCloid(intentId, i)`). **Retention-window caveat:** completed orders are kept only within `orderStatusesAnchor().windowMs` and per-user `maxItems` (e.g. ~1 h / 1,000 statuses, shortened by node restarts). After eviction, a filled order returns `working == false`, `state == 0` (`ORDER_STATE_UNKNOWN`), `filledSz == 0`. Treat `state == 0` as **unknown** (never "unfilled" or "never placed") unless `completeSinceMs <= orderPlacedAtMs`; if settlement can be delayed past the window, use fill reports instead. |
| **React onchain to each fill** of a resting order | Integrate `note*` verdict handlers plus `applyFill`, respecting the [host-witness trust boundary](#trust-boundary-host-witnessed-fill-fields) below. |
| **Requote resting orders** (e.g. onchain market-making ladders via `batchModify`) | Integrate the full library **plus** `expectModify` at every modify emit, and track which `(placeId, element)` rungs each modify targets. |

## How Verdicts & Fill Streams Work

When your contract emits an order with callbacks, the enclave delivers up to two kinds of callbacks:

| Callback | When It Fires | What It Carries |
|---|---|---|
| **Verdict** (`onVerdict`, `onBatchVerdict`) | Once per intent, shortly after HyperCore processes it | Execution outcome (`Accepted`, `Rejected`, `Unknown`, …) and initial `filledSz`. Batch verdicts add per-element statuses (`EL_RESTING`, `EL_FILLED`, `EL_ERROR`, …). |
| **Fill report** (`onFillVerdict`) | Opt-in & prepaid (`maxFills > 0`); fires as a **resting** order fills until it stops resting or watching stops | A 120-byte **host-witnessed** report (`VerdictLib.Fill`): element index, `seq`, cumulative `cumSz` and `cumQuote`, flags (`FINAL`: current order filled fully; `TERMINAL`: host reports nothing rests on this element anymore; `STOPPED`: host stopped watching without confirming the order closed), and `placedBy` (the intent that placed the currently resting order). |

**One stream per order rung:** Each element of a place intent gets one stream keyed by `(placeIntentId, element)`. When you modify that resting order, the stream follows the replacement — keeping the original `placeIntentId`, continuing `seq`, accumulating `cumSz` / `cumQuote` across the entire modify chain, and identifying the modifying intent in `placedBy`. An IOC order never rests and never produces fill reports.

## Trust Boundary: Host-Witnessed Fill Fields

Every field inside a 120-byte fill report (`VerdictLib.Fill`) — including `px`, `sz`, `orderCumSz`, `cumSz`, `cumQuote`, `FILL_CROSSED`, `FILL_TERMINAL`, and `FILL_STOPPED` — is **host-witnessed** (the executor host's word), **not** directly attested HyperCore state. The enclave signs a report only after checking it against the order chain it subscribed, with specific bounds:

- **Price is checked on the limit side only:** a buy has no floor and a sell has no ceiling, so prices better than the limit (and a sell's quote proceeds) are the host's word.
- **Size is bounded by the chain's additive `cum_bound`, not one order's `sz`:** each linked modify adds its `sz` to `cum_bound` and the bound never shrinks (even if a modify never landed on HyperCore). `FillStreamLib.applyFill` records `max(v.cumSz)` and `max(v.cumQuote)` without capping them.
- **`FILL_CROSSED`, `FILL_TERMINAL`, and `FILL_STOPPED` are the host's word:** a dishonest host can emit `TERMINAL` early while an order still rests on HyperCore, and `FILL_STOPPED` (`8`) explicitly means the host stopped watching (e.g., hit its open-watch cap) **without** confirming the order closed.

**Required integrator rules:**
1. **Never pay out funds or release user value from fill-report `cumQuote` / `position` totals alone.** Cross-check settled proceeds and balances against `EL1Read` (`orderByCloid`, `userFills`, `spotBalance` / `position2`) before releasing value.
2. **Cap `Rung.position` yourself** against the order sizes you actually emitted (especially on modified ladders).
3. **Cross-check before re-placing on `TERMINAL`:** confirm via `EL1Read.orderByCloid` / `openOrders` (or a confirmed cancel) that the resting order is actually gone so a premature `TERMINAL` cannot double-expose a rung.

## Delivery Invariants (R1–R4)

Callbacks can be replayed by anyone and can arrive in any order (a fill report can even land before its place verdict). `FillStreamLib` enforces five guarantees:

| Failure Mode | Rule | What `FillStreamLib` Enforces |
|---|---|---|
| Signed verdict replayed by a relayer | **Settle once** | `settle` and `note*` revert `AlreadySettled` on a second verdict. Only exception: a scalar `Unknown` (or verified unfamiliar nonzero status) may be replaced once by `Accepted` or `Rejected`. |
| Fill report replayed by a relayer | **R1** | One bit per `(intentId, seq)`; duplicate `seq` reverts `FillAlreadySeen`. |
| Fill reports and verdicts arrive out of order | **R2** | `Rung.position` is a running **max** of the place verdict's `filledSz` and every applied `cumSz` (never a sum), so late/out-of-order reports never double-count or shrink position. `cumQuote / position` gives the host-witnessed average fill price once fill reports arrive (a place verdict's `filledSz` raises `position` without updating `cumQuote`). Modify verdicts' `filledSz` are ignored because `cumSz` already includes them. |
| Reports arrive for an order that never rested | **R3** | Tracks non-resting elements per place and per modify; reports on them are ignored (`FillIgnored` with reason code). |
| A modify fails to link, or the host stops watching | **R4** | `expectModify` records the latest modify per rung at emit. A `TERMINAL` (`4`) whose `placedBy` isn't that head sets `Rung.needsReconcile` and emits `StreamUnlinkedOnTerminal`. A `STOPPED` (`8`, `FILL_STOPPED`) ends the stream (`Rung.terminal = true`), unconditionally sets `Rung.needsReconcile = true`, and emits `StreamStopped` — reconcile via `EL1Read` because the order may still be resting. `FINAL` (`1`) sets `Rung.headFilled` only when `placedBy` matches the head. |

Three properties follow from these rules:
- **Reports apply immediately**, even before a place verdict arrives (buffering risks permanent loss if the verdict never lands or reverts).
- **Credited fills are never revoked:** `Unknown` followed by `Rejected` stops future reports while preserving already-recorded position.
- **Streams can end silently:** keep a per-rung timeout against `lastActivity(placeId, element)` (the later of its last fill report and its place verdict) and reconcile by cloid via `EL1Read` once expired.

## Wiring Your Receiver

`FillStreamLib` stores all state in a single ERC-7201 namespace (`elysium.storage.FillStream`, slot `0x84952b7b308d29e3564263e8ed6ecbfebd807f7ebcc772128bd53c0f05d7e900`) accessed via `FillStreamLib.defaultStore()`, so your contract's own storage layout stays clean.

> **Upgrading from legacy `FillStreamV2`:** Contracts previously deployed under `elysium.storage.FillStreamV2` (`0x8dcd468d1ceb51a94ca2c38d8a02ac48e91fe7732b108e4dcc4e8652d3810200`) should keep their slot via `FillStreamLib.storeAt(LEGACY_SLOT)` or migrate state before switching to `defaultStore()`. Indexers should subscribe to `FillAccepted` / `FillIgnored`. Wire domain tags (`"elysium-verdict/v2"`, `"elysium-batch-verdict/v2"`, `"elysium-fill-verdict/v2"`) and callback selectors are unchanged.

### What to call where

| Where | Call | Notes |
|---|---|---|
| Place / modify emit tx | `_recordIntentAgent(id)` (+ `expectModify(s, placeId, elem, modifyId)` for modifies) | Also record which intents are modifies and which `(placeId, elem)` rungs they target. |
| `onVerdict` | `notePlace` / `noteModify` / `settle` | Verify signature + check gas first. |
| `onBatchVerdict` | `notePlaceBatch` / `noteModifyBatch` | Pass your recorded `placeIds` / `elems` to `noteModifyBatch`. |
| `onFillVerdict` | `decodeFill` → verify against `f.placedBy`'s agent → `applyFill(s, id, f)` | Returns `0` when applied, or an `IGNORED_*` reason code. |
| After reconciliation | `clearReconcile(s, placeId, element)` | Clears `needsReconcile`. |

Views: `rungOf` (`position`, `cumQuote`, `headFilled`, `terminal`, `needsReconcile`), `intentOf`, `headOf`, `fillSeen`, `lastActivity`.

### Minimal receiver pattern

Always **verify signatures first** (over raw wire statuses before normalizing unfamiliar nonzero statuses to `Unknown`; zero always reverts) and **check remaining gas before settling** (`VerdictLib.requireGas(VerdictLib.forwardable(reactionGas, overhead))`):

```solidity
import {ElysiumCoreLinked} from "elysium-lib/contracts/ElysiumCoreLinked.sol";
import {FillStreamLib} from "elysium-lib/libraries/el1write/FillStreamLib.sol";
import {VerdictLib} from "elysium-lib/libraries/el1write/VerdictLib.sol";

contract Ladder is ElysiumCoreLinked {
    using FillStreamLib for FillStreamLib.Store;

    struct ModifyTarget { bytes32 placeId; uint8[] elems; }
    mapping(bytes32 modifyId => ModifyTarget) internal _modifies;

    // Emit side — call in the same transaction as emitIntentWithOptions:
    function _trackPlace(bytes32 placeId) internal {
        _recordIntentAgent(placeId);
    }

    function _trackModify(bytes32 modifyId, bytes32 placeId, uint8[] memory elems) internal {
        _recordIntentAgent(modifyId);
        FillStreamLib.Store storage s = FillStreamLib.defaultStore();
        for (uint256 i; i < elems.length; i++) s.expectModify(placeId, elems[i], modifyId);
        _modifies[modifyId] = ModifyTarget(placeId, elems);
    }

    function onVerdict(bytes32 id, uint8 status, uint64 coreHeight, uint128 filledSz, bytes calldata sig) external {
        VerdictLib.requireSignedBy(_activeIntentAgent(id), id, status, coreHeight, filledSz, sig);
        VerdictLib.requireGas(VerdictLib.forwardable(REACTION_GAS, OVERHEAD_GAS));
        FillStreamLib.Store storage s = FillStreamLib.defaultStore();
        if (_modifies[id].placeId != bytes32(0)) s.noteModify(id, status);
        else s.notePlace(id, status, filledSz);
        // ...react
    }

    // onBatchVerdict: requireBatchSignedBy(_activeIntentAgent(id), ...), requireGas, then notePlaceBatch
    // or noteModifyBatch using placeIds / elems from _modifies[id].

    function onFillVerdict(bytes32 id, bytes calldata fill, bytes calldata sig) external {
        VerdictLib.Fill memory f = VerdictLib.decodeFill(fill);
        VerdictLib.requireFillSignedBy(_activeIntentAgent(f.placedBy), id, fill, sig);
        VerdictLib.requireGas(VerdictLib.forwardable(FILL_REACTION_GAS, FILL_OVERHEAD_GAS));
        if (FillStreamLib.defaultStore().applyFill(id, f) != 0) return; // ignored (R3/R4)
        // ...react (cross-check EL1Read before releasing value)
    }
}
```

See [test/helpers/FillStreamReceiver.sol](../test/helpers/FillStreamReceiver.sol) for a full compiling reference receiver.

## Important Edge Cases

- **Batch-level failures arrive on scalar `onVerdict`:** A batch's `Refused`, `Shed`, `NotSubmitted`, and `Unknown` come through `onVerdict`, not `onBatchVerdict` — so any contract emitting batches must implement both callbacks.
- **A batch's `Unknown` is final in practice:** The enclave never replaces a batch's `Unknown`. Reconcile each element by cloid rather than waiting.
- **A modify element `Error` doesn't mean nothing rests:** For some errors the original order keeps resting and filling. Re-place a rung only once a cancel by the target cloid returns `Cancelled` or `Gone`, or `EL1Read.orderByCloid` / `openOrders` confirms nothing rests (remember `TERMINAL` is host-witnessed and `orderByCloid` `state == 0` is conclusive only when `completeSinceMs <= orderPlacedAtMs`).
- **Always use a fresh `cloid`** (leave `cloid == 0` so the precompile/enclave derives one). That keeps cloid reconciliation unambiguous and ensures stale modifies fail cleanly on HyperCore instead of repricing the wrong order.

## Configuring Fill Reports

Request fill reports in `IntentOptions` on `EL1Write.emitIntentWithOptions`:

- **On a place:** set `maxFills` (total report slots shared across all rungs of the place), `fillGasLimit` (gas per `onFillVerdict` call), and optionally `minFillNotional` (coalesces small trades into fewer reports). Requires a callback (`callbackTo == address(this)`) and a limit order or batch limit order.
- **On a modify:** set `addFills` to buy that many extra report slots **per element** of the modify, at the modify's `fillGasLimit`.

**Sizing tips:**
- `maxFills` must be at least the number of elements (each rung's ending report consumes one slot). Set `maxFills` to at least `2x` the element count if you want intermediate fill reports as well as ending reports.
- Every slot is reserved from callback escrow at emit (`maxVerdictFee + maxFillFee * (maxFills + addFills * elements)` via `EL1Write.quoteCallback`, with `1.5x` headroom recommended). Undelivered slots are refunded.
- Size `fillGasLimit` to cover your entire `onFillVerdict` (library + reaction). See `test/FillStreamLib.t.sol` for library gas benchmarks.
- If chain gas fees spike above a slot's cap, reports wait and ordinary intermediate reports may be dropped — nothing is lost because the next report's `cumSz` carries the cumulative total. Ending reports are retained for up to a day.
