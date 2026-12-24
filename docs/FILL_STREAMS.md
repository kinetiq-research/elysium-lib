# Fill Streams (`FillStreamLib`)

`src/libraries/el1write/FillStreamLib.sol` is the receiver-side bookkeeping for `EL1Write` callbacks: it settles each verdict once, applies each fill report once, and maintains a cumulative filled size per order across modifications. This document covers integration patterns, delivery invariants (R1–R4), receiver wiring, and fill-report configuration.

## Callback Types

When a contract emits an order through `EL1Write` with a callback, the enclave delivers up to two callback types:

| Callback | When | Payload |
|---|---|---|
| **Verdict** (`onVerdict`, `onBatchVerdict`) | Once per intent, shortly after HyperCore processes it | Execution outcome (`Accepted`, `Rejected`, `Unknown`, …) and initial filled size (`filledSz`). A batch verdict adds one status per element (`EL_RESTING`, `EL_FILLED`, `EL_ERROR`, …). |
| **Fill report** (`onFillVerdict`) | Later, each time a **resting** order fills, until it stops resting | A 120-byte **host-witnessed** report (`VerdictLib.Fill`): the element, a sequence number `seq`, running totals `cumSz` and `cumQuote`, flags (`FINAL`: the current order filled fully; `TERMINAL`: the host reports nothing of this element rests any more), and `placedBy`, the intent that placed the order now resting. Bounded by the enclave — see [Trust Boundary: Host-Witnessed Fill Fields](#trust-boundary-host-witnessed-fill-fields). |

Fill reports are **opt-in and prepaid**: a place sets `IntentOptions.maxFills` and `fillGasLimit`, and every report slot is reserved from callback escrow at emit (see [Configuring Fill Reports](#configuring-fill-reports)). An IOC order never rests and never receives fill reports.

**One stream per element of a place.** Each element (rung) of a place intent has one stream, identified by the place's `intentId` and the element index. When that order is modified, HyperCore replaces it with a new order and the stream follows: subsequent reports retain the place's `intentId`, continue incrementing `seq`, keep `cumSz` / `cumQuote` cumulative across the entire modification chain, and identify the modifying intent in `placedBy`.

## Integration Patterns

| Contract behavior | Recommended pattern |
|---|---|
| Emits actions and acts on the **verdict only** (IOC/market orders, transfers, cancels, …) | Use `FillStreamLib.settle` (or `notePlace` / `notePlaceBatch` for orders) as a replay guard; omit fill reports (`maxFills = 0`). |
| Places **resting** orders and only requires the filled size **on subsequent calls** | Omit fill reports and query `EL1Read.orderByCloid(coreAccount, asset, cloid)` on demand (`filledSz`, `state`, and `completeSinceMs`; orders emitted with `cloid == 0` use `EL1Write.cloidFor(intentId)` or `EL1Write.batchCloid(intentId, i)`). **Bounded retention window:** order statuses are kept only for `orderStatusesAnchor().windowMs` and per-user `maxItems` (e.g. ~1 h / 1,000 statuses, shortened by node restarts). After eviction, a filled order returns `working == false`, `state == 0` (`ORDER_STATE_UNKNOWN`), `filledSz == 0`. Treat `state == 0` as **unknown** (never "unfilled" or "never placed") unless `completeSinceMs <= orderPlacedAtMs`; settle well inside the retention window or use fill reports if settlement can be delayed arbitrarily. |
| Must **react on-chain to each fill** of a resting order without off-chain polling | Integrate the full library (`note*` verdict handlers plus `applyFill`), keeping the host-witness trust boundary below in mind. |
| Also **modifies** those resting orders (e.g., requoting a ladder) | Integrate the full library **plus** `expectModify` at every modify emit, and track the target `(placeId, element)` rungs per modify intent. |

Full stream integration targets on-chain market makers that quote resting ladders, requote via `batchModify`, and rebalance or hedge as fills arrive.

## Trust Boundary: Host-Witnessed Fill Fields

Every field inside a 120-byte fill report (`VerdictLib.Fill`) — including `px`, `sz`, `orderCumSz`, `cumSz`, `cumQuote`, `FILL_CROSSED`, and `FILL_TERMINAL` — is **host-witnessed** (the executor host's word), **not** directly attested HyperCore state. The sealed enclave signs a report only after checking it against the order chain it subscribed, with specific bounds:

- **Price is checked on the limit side only:** a buy has no floor and a sell has no ceiling, so prices better than the limit (and a sell's quote proceeds) are the host's word.
- **Size is bounded by the chain's additive `cum_bound`, not one order's `sz`:** each linked modify adds its `sz` to `cum_bound` and the bound never shrinks (even if a modify never landed on HyperCore). `FillStreamLib.applyFill` records `max(v.cumSz)` and `max(v.cumQuote)` without capping them.
- **`FILL_CROSSED` and `FILL_TERMINAL` are the host's word:** a dishonest host can emit `TERMINAL` early while an order still rests on HyperCore.

**Required integrator rules:**
1. **Do not pay out funds or release user value from fill-report `cumQuote` / `position` totals alone.** Cross-check settled proceeds and balances against `EL1Read` (`orderByCloid`, `userFills`, `spotBalance` / `position2`) before releasing value.
2. **Enforce your own sanity cap on `Rung.position`** against the order sizes you actually emitted (especially on modified ladders).
3. **Cross-check before re-placing on `TERMINAL`:** verify via `EL1Read.orderByCloid` / `openOrders` (or a confirmed cancel) that the resting order is actually gone so a premature `TERMINAL` cannot cause you to double-expose a rung.

## Delivery Invariants (R1–R4)

Each rule prevents misaccounting or duplicate execution under arbitrary callback delivery ordering.

| Failure mode | Rule | Library guarantee |
|---|---|---|
| A signed verdict is public calldata and can be replayed by any relayer. | Settle once | `settle` and `note*` revert `AlreadySettled` on a second verdict. Exception: a scalar `Unknown` (including a verified unfamiliar nonzero scalar status) may be replaced once by `Accepted` or `Rejected`. |
| A fill report can also be replayed. | **R1** | One bit per `(intentId, seq)`; duplicates revert `FillAlreadySeen`. |
| Fill reports, place verdicts, and modify verdicts arrive in **arbitrary order**; a fill report can arrive before its place verdict. | **R2** | A rung's filled size (`Rung.position`) is a running **max** of the place verdict's `filledSz` and every `cumSz`, never a sum. Out-of-order or late reports cannot reduce or double-count fills. `cumQuote / position` gives the host-witnessed average fill price once fill reports have arrived (note: a place verdict's `filledSz` raises `position` without updating `cumQuote`, and both report totals are host-witnessed — see above). A modify verdict's `filledSz` is never added because `cumSz` already includes it. |
| An order that never rested (rejected, refused, not submitted, shed) must not be credited. | **R3** | Tracks non-resting elements per place and per modify, ignoring reports for them (`FillIgnored` with a reason code). |
| After a modify, a `TERMINAL` referencing an **older** order indicates the modify did not link; an untracked cloid may still rest or have closed. | **R4** | `expectModify` records the latest modify per rung at emit. A `TERMINAL` from any other `placedBy` sets `Rung.needsReconcile` and emits `StreamUnlinkedOnTerminal`. `FINAL` sets `Rung.headFilled` only when `placedBy` matches the latest modify. |

Three operational properties follow from these rules:

- **Reports are applied on arrival**, even before or without a place verdict. Buffering reports risks permanent loss if the verdict never lands or `onVerdict` reverts.
- **A verdict never revokes credited fills.** `Unknown` followed by `Rejected` halts further reports while preserving already-recorded position.
- **Streams can terminate without a final report.** Maintain a per-rung timeout against `lastActivity(placeId, element)` (the later of its last fill report and its place verdict); past the timeout, reconcile by cloid via `EL1Read`.

## Integration & Storage Layout

The library stores all state in a single ERC-7201 namespace (`elysium.storage.FillStream`, slot `0x84952b7b308d29e3564263e8ed6ecbfebd807f7ebcc772128bd53c0f05d7e900`), preventing storage collisions. Access it via `FillStreamLib.defaultStore()` and make one call per delivery:

> **Upgrades & indexers:** Contracts previously deployed under `elysium.storage.FillStreamV2` (`0x8dcd468d1ceb51a94ca2c38d8a02ac48e91fe7732b108e4dcc4e8652d3810200`) must preserve their existing slot (e.g. via `FillStreamLib.storeAt(LEGACY_SLOT)`) or migrate state before adopting `elysium.storage.FillStream` / `defaultStore()`. Off-chain indexers should update event subscriptions from `FillAcceptedV2` / `FillIgnoredV2` to `FillAccepted` / `FillIgnored`. The signed domain tag strings (`"elysium-verdict/v2"`, `"elysium-batch-verdict/v2"`, `"elysium-fill-verdict/v2"`) and callback selectors (`onVerdict`, `onBatchVerdict`, `onFillVerdict`) are unchanged.

| Entrypoint | Call | Notes |
|---|---|---|
| `onVerdict` (place) | `notePlace(s, id, status, filledSz)` | Credits an `Accepted` filled size to element 0. |
| `onVerdict` (modify) | `noteModify(s, id, status)` | Settles the modify intent only. |
| `onVerdict` (other actions) | `settle(s, id, status)` | Replay guard only. |
| `onBatchVerdict` (place) | `notePlaceBatch(s, id, status, statuses, filledSzs)` | |
| `onBatchVerdict` (modify) | `noteModifyBatch(s, id, status, statuses, placeIds, elems)` | `placeIds[j]` / `elems[j]` identify the rung targeted by element `j` from receiver state. |
| Modify emit transaction | `expectModify(s, placeId, element, modifyId)` per rung | Required for modify tracking; omitting it causes every modify `TERMINAL` to flag as unlinked. |
| `onFillVerdict` | `applyFill(s, id, f)` | Call after decoding `f = VerdictLib.decodeFill(fill)` and verifying against `f.placedBy`'s emit-time agent. Returns `0` when applied, or an `IGNORED_*` reason code. |
| Post-reconciliation | `clearReconcile(s, placeId, element)` | Clears `needsReconcile` after off-stream verification. |

Views: `rungOf` (`position`, `cumQuote`, `headFilled`, `terminal`, `needsReconcile`), `intentOf`, `headOf`, `fillSeen`, `lastActivity`.

**Receiver-managed state:**
1. **Emit-time agent per place and modify** (`_recordIntentAgent(id)` in `ElysiumCoreLinked`). Verdicts for `id` verify against the agent recorded for `id`. Fill reports decode `f = VerdictLib.decodeFill(fill)` and verify against the agent recorded for **`f.placedBy`** — not `id` — because a modify emitted after an agent rotation signs subsequent fill reports under the new agent while keeping the place's `intentId`.
2. **Place vs. modify classification and modify targets.** A verdict does not indicate whether its intent was a place or a modify, nor which rungs a modify targeted. Record a map of modify intent IDs to `(placeId, element)` targets at emit; any ID not recorded as a modify is treated as a place.

**Verify signatures first — including unfamiliar nonzero statuses.** The library trusts caller-supplied statuses and sizes, so verify every delivery with `VerdictLib.require*SignedBy` (or `recover*` + `_requireIntentAgent`) before calling `FillStreamLib`. Unfamiliar nonzero scalar, batch, and element statuses are signature-verified over the raw wire status first, then normalized to `Unknown` (`STATUS_UNKNOWN` / `EL_UNKNOWN`); zero statuses always revert. `onFill(s, agent, …)` verifies against the passed `agent` (supply the emit-time agent of `f.placedBy`).

**Verify gas before settling.** Relayers control callback gas. Settling before a `try`-wrapped reaction allows a gas-starved delivery to consume the settlement while dropping the reaction, causing subsequent honest deliveries to revert as replays. Call `VerdictLib.requireGas(VerdictLib.forwardable(reactionGas, overhead))` prior to settlement.

```solidity
import {ElysiumCoreLinked} from "elysium-lib/contracts/ElysiumCoreLinked.sol";
import {FillStreamLib} from "elysium-lib/libraries/el1write/FillStreamLib.sol";
import {VerdictLib} from "elysium-lib/libraries/el1write/VerdictLib.sol";

contract Ladder is ElysiumCoreLinked {
    using FillStreamLib for FillStreamLib.Store;

    struct ModifyTarget { bytes32 placeId; uint8[] elems; }
    mapping(bytes32 modifyId => ModifyTarget) internal _modifies;

    // Emit side, in the same transaction as a place's emit:
    function _trackPlace(bytes32 placeId) internal {
        _recordIntentAgent(placeId);
    }

    // Emit side, in the same transaction as a modify's emit:
    function _trackModify(bytes32 modifyId, bytes32 placeId, uint8[] memory elems) internal {
        _recordIntentAgent(modifyId);
        FillStreamLib.Store storage s = FillStreamLib.defaultStore();
        for (uint256 i; i < elems.length; i++) s.expectModify(placeId, elems[i], modifyId);
        _modifies[modifyId] = ModifyTarget(placeId, elems);
    }

    function onVerdict(bytes32 id, uint8 status, uint64 coreHeight, uint128 filledSz, bytes calldata sig) external {
        VerdictLib.requireSignedBy(_activeIntentAgent(id), id, status, coreHeight, filledSz, sig);
        FillStreamLib.Store storage s = FillStreamLib.defaultStore();
        if (_modifies[id].placeId != bytes32(0)) s.noteModify(id, status);
        else s.notePlace(id, status, filledSz);
        // ...react
    }

    // onBatchVerdict: requireBatchSignedBy(_activeIntentAgent(id), ...), then notePlaceBatch,
    // or noteModifyBatch with placeIds / elems built from _modifies[id].

    function onFillVerdict(bytes32 id, bytes calldata fill, bytes calldata sig) external {
        VerdictLib.Fill memory f = VerdictLib.decodeFill(fill);
        VerdictLib.requireFillSignedBy(_activeIntentAgent(f.placedBy), id, fill, sig);
        if (FillStreamLib.defaultStore().applyFill(id, f) != 0) return; // ignored (R3/R4)
        // ...react: FillStreamLib.defaultStore().rungOf(id, f.element).position is the rung's filled size
    }
}
```

A complete reference receiver is in `test/helpers/FillStreamReceiver.sol`.

### Edge Cases

- **A batch's `Refused`, `Shed`, `NotSubmitted` and `Unknown` arrive through scalar `onVerdict`**, not `onBatchVerdict`, so a contract that emits batches needs both callbacks. Such a verdict covers every element.
- **A batch's `Unknown` is final in practice.** The library records it as replaceable because it can't tell it from a scalar `Unknown`, but the enclave never replaces a batch's `Unknown`. Reconcile each element by cloid instead of waiting.
- **A modify element `Error` doesn't mean nothing rests**: for some errors the target order still rests and still reports. Re-place a rung only once a cancel by the target cloid comes back `Cancelled` or `Gone`, or `EL1Read.orderByCloid` / `openOrders` confirms nothing rests (remember `TERMINAL` is host-witnessed and `orderByCloid` `state == 0` is conclusive only when `completeSinceMs <= orderPlacedAtMs`).
- **Use a fresh cloid for every place and modify** (leave `cloid` zero and the enclave derives one). Then reconciling by cloid is conclusive, and a stale modify fails on HyperCore instead of silently repricing.

## Configuring Fill Reports

Fill reports are requested on the emit, through `IntentOptions` (`EL1Write.emitIntentWithOptions`):

- **Place:** `maxFills` (the most reports the place's streams may receive, shared by all its rungs), `fillGasLimit` (gas for each `onFillVerdict`), and optionally `minFillNotional` (coalesces small trades into one report). It needs a callback (`FillsNeedCallback`) and a limit order or batch of them (`FillsNeedOrder`).
- **Modify:** `addFills` buys that many extra report slots for **each** element of the modify, at the modify's `fillGasLimit`.

Sizing:
- `maxFills` must be at least the number of elements (`FillsBelowElements`), because each rung's ending report takes one reserved slot. `maxFills == elements` gives ending reports only; declare at least twice the element count for ordinary reports too. Expect fewer reports than trades.
- Every slot is reserved from callback escrow at emit: `maxVerdictFee + maxFillFee × (maxFills + addFills × elements)`. `EL1Write.quoteCallback(action, opts)` quotes it. A delivered report is billed at most its cap; an undelivered one is refunded.
- Size `fillGasLimit` to your `onFillVerdict`, library and reaction included. `test/FillStreamLib.t.sol` measures the library's share for typical deliveries.

When fees on the chain rise above what a slot was bought at, reports wait, and an ordinary report may be dropped. That loses nothing, because the next report's `cumSz` carries it. An ending report is kept for up to a day.
