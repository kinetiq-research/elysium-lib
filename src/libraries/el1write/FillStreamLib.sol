// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {VerdictLib} from "./VerdictLib.sol";

/// @title The receiver side of a fill stream (invariants R1–R4).
///
/// @dev **Which agent to pass.** Record the active agent at emit for every place and modify intent (e.g.
/// `ElysiumCoreLinked._recordIntentAgent`). For scalar and batch verdicts, verify against the agent recorded
/// for `intentId`. For a fill report, decode `fill` first (`VerdictLib.decodeFill`) and verify against the
/// agent recorded for **`f.placedBy`** — NOT `intentId` (a stream keeps the modify's own
/// `core` and `r`, so after an agent rotation reports keep arriving under each `placedBy` intent's emit-time
/// agent). Verify with `VerdictLib.requireFillSignedBy(agentOf[f.placedBy], intentId, fill, signature)` (or
/// `VerdictLib.recoverFill` + `_requireIntentAgent(f.placedBy, signer)`), then call {applyFill} (or pass
/// `agentOf[f.placedBy]` to {onFill}).
///
/// @notice State for the stateless `VerdictLib`. A receiver calls one function per delivery:
/// {notePlace} or {noteModify} from `onVerdict`, {notePlaceBatch} or {noteModifyBatch} from
/// `onBatchVerdict`, {onFill} or {applyFill} from `onFillVerdict`, and {expectModify} in the transaction
/// that emits a modify. `examples/FillStreamReceiver.sol` wires all of them.
///
/// @dev **What it keeps.**
/// - R1: one bit per `(intentId, seq)`, 256 seqs per slot.
/// - R2: per `(place intent, element)` a one-slot {Rung}: the position (the largest of the place
///   verdict's filled size and every `cumSz`) and the largest `cumQuote`.
/// - R3: per intent, a bitmask of the elements that never rested, and per `(modify, place)` the
///   place elements whose modify element never rested. Reports on them are ignored.
/// - R4: `FINAL` sets {Rung.headFilled}; `TERMINAL` ends the stream and, when its `placedBy` is not
///   the latest modify the receiver emitted for that element, sets {Rung.needsReconcile}; `STOPPED`
///   ends the stream without confirming the order closed and unconditionally sets {Rung.needsReconcile}.
///   {Rung.lastReportAt} feeds the receiver's own timeout.
///
/// @dev **Fills are never held and never taken back.** A report is applied when it arrives,
/// whether or not the place verdict has landed. Honest reports exist only for a placement that
/// rested or is `Unknown`, and a held report would be lost for good if the verdict never
/// lands or the receiver's verdict call reverts. A verdict that arrives later only stops later
/// reports (R3); it never lowers a position already credited.
///
/// @dev **The library trusts its caller for statuses.** Verify signatures over the raw wire fields first
/// (`VerdictLib.requireSignedBy`, `requireBatchSignedBy`, or `recover*` + emit-time agent check) before
/// calling {settle} or `note*`. Unfamiliar nonzero statuses are verified by signature first and then treated
/// as `Unknown` (`STATUS_UNKNOWN` / `EL_UNKNOWN`); zero statuses always revert. Only {onFill} verifies for
/// itself.
///
/// @dev Storage is one ERC-7201 namespace (`elysium.storage.FillStream`), so a contract that uses the
/// library keeps its own layout free. **Upgrades:** contracts previously deployed under
/// `elysium.storage.FillStreamV2` (`0x8dcd468d1ceb51a94ca2c38d8a02ac48e91fe7732b108e4dcc4e8652d3810200`)
/// must preserve their existing slot via {storeAt} or migrate state before adopting {defaultStore}
/// (`elysium.storage.FillStream`).
library FillStreamLib {
    /// @dev `keccak256(abi.encode(uint256(keccak256("elysium.storage.FillStream")) - 1)) &
    /// ~bytes32(uint256(0xff))`.
    bytes32 internal constant STORAGE_SLOT = 0x84952b7b308d29e3564263e8ed6ecbfebd807f7ebcc772128bd53c0f05d7e900;

    /// `FillIgnored.reason`: the place, or this element of it, settled as never resting (R3).
    uint8 internal constant IGNORED_NEVER_RESTED = 1;
    /// `FillIgnored.reason`: the report's `placedBy` is a modify whose element for this rung
    /// settled as never resting (R3).
    uint8 internal constant IGNORED_MODIFY_NEVER_RESTED = 2;
    /// `FillIgnored.reason`: the element's stream already ended (`TERMINAL` or `STOPPED`) (R4).
    uint8 internal constant IGNORED_AFTER_TERMINAL = 3;
    /// `FillIgnored.reason`: the report is superseded (`cumSz`/`cumQuote` does not advance the rung) and carries
    /// no actionable R4 flag (`FINAL`, `TERMINAL`, or `STOPPED`).
    uint8 internal constant IGNORED_STALE = 4;

    /// One bit per element a report can name (`VerdictLib.MAX_BATCH_ELEMENTS`).
    uint64 internal constant ALL_ELEMENTS = (uint64(1) << 39) - 1;

    /// @notice How far an intent's verdict has settled.
    enum Settlement {
        /// No verdict yet.
        None,
        /// A scalar `Unknown`: one `Accepted` or `Rejected` may still replace it.
        ProvisionalUnknown,
        /// Settled for good.
        Final
    }

    /// @notice One intent's verdict, in one slot.
    struct IntentState {
        Settlement settlement;
        /// The latest verdict's status: a scalar status, or a batch status.
        uint8 status;
        /// Bit `j`: element `j` never rested, so its stream is ignored (R3). All 39 bits on a
        /// scalar `NotSubmitted`, `Rejected`, `Refused` or `Shed`, which covers every element of
        /// a batch whose verdict arrives as a scalar.
        uint64 neverRested;
        /// `block.timestamp` of the latest verdict.
        uint40 settledAt;
    }

    /// @notice One `(place intent, element)` stream, in one slot.
    struct Rung {
        /// R2: the largest of the place verdict's filled size and every applied `cumSz`.
        uint64 position;
        /// The largest applied `cumSz`'s companion: `Σ px·sz` across the chain, `10^16`-scaled.
        uint128 cumQuote;
        /// `block.timestamp` of the latest applied report, 0 before the first.
        uint40 lastReportAt;
        /// R4: the latest report says the head order filled fully. Cleared by {expectModify}.
        bool headFilled;
        /// R4: a `TERMINAL` or `STOPPED` report was applied; later reports are ignored.
        bool terminal;
        /// R4: the stream requires cloid reconciliation — either a `TERMINAL` named a stale
        /// `placedBy`, or a `STOPPED` report ended watching without confirming the order closed.
        /// Reconcile via `EL1Read`, then call {clearReconcile}.
        bool needsReconcile;
    }

    /// @custom:storage-location erc7201:elysium.storage.FillStream
    struct Store {
        mapping(bytes32 intentId => IntentState) intents;
        mapping(bytes32 placeId => mapping(uint256 element => Rung)) rungs;
        /// R1: page `seq >> 8`, bit `seq & 0xff`.
        mapping(bytes32 placeId => mapping(uint256 page => uint256)) seen;
        /// R4: the latest modify emitted for each element; zero means the place itself.
        mapping(bytes32 placeId => mapping(uint256 element => bytes32)) heads;
        /// R3: bit `e` set when the modify's element for `(placeId, e)` never rested.
        mapping(bytes32 modifyId => mapping(bytes32 placeId => uint64)) modifyNeverRested;
    }

    event FillAccepted(
        bytes32 indexed intentId,
        uint8 element,
        uint16 seq,
        uint8 flags,
        uint64 cumSz,
        uint128 cumQuote,
        uint64 position
    );
    event FillIgnored(bytes32 indexed intentId, uint8 element, uint16 seq, uint8 reason);
    event StreamUnlinkedOnTerminal(bytes32 indexed intentId, uint8 element, bytes32 placedBy, bytes32 expectedHead);
    event StreamStopped(bytes32 indexed intentId, uint8 element, bytes32 placedBy);

    error AlreadySettled(bytes32 intentId);
    error FillAlreadySeen(bytes32 intentId, uint16 seq);
    error ElementOutOfRange(uint256 element);
    error ZeroModifyId();

    /// @notice The store at a caller-chosen storage slot (e.g. to preserve an existing slot across an upgrade).
    function storeAt(
        bytes32 slot
    ) internal pure returns (Store storage s) {
        assembly ("memory-safe") {
            s.slot := slot
        }
    }

    /// @notice The store at {STORAGE_SLOT} (`elysium.storage.FillStream`).
    function defaultStore() internal pure returns (Store storage s) {
        return storeAt(STORAGE_SLOT);
    }

    // ---------------------------------------------------------------------------------------------
    // Verdicts
    // ---------------------------------------------------------------------------------------------

    /// @notice Record a scalar verdict for any intent, place or modify: one verdict,
    /// except that a scalar `Unknown` may be replaced once, and only by `Accepted` or `Rejected`.
    /// Anything else after a verdict reverts {AlreadySettled}. A never-rested status marks every
    /// element (R3).
    ///
    /// @dev Zero reverts `VerdictLib.UnknownStatus(0)`. Unfamiliar nonzero statuses (`> STATUS_UNKNOWN`)
    /// must be signature-verified over the raw wire status by the caller first, and are then treated here
    /// as `STATUS_UNKNOWN` ({Settlement.ProvisionalUnknown}, stream kept open).
    ///
    /// @dev **A batch's `Unknown` arrives here too.** `Refused`, `Shed`, `NotSubmitted` and
    /// `Unknown` for a batch are delivered as scalar verdicts (`VerdictLib` batch statuses), and
    /// this function cannot tell them from a scalar intent's. The enclave never replaces a batch's
    /// `Unknown` (a batch is not copied for a replacement), so for a batch it is final in practice
    /// even though this records it as {Settlement.ProvisionalUnknown}. A receiver that emitted a
    /// batch treats its `Unknown` as final: reconcile both cloids of each element after the
    /// action's fence, and do not wait for a replacement.
    function settle(Store storage s, bytes32 intentId, uint8 status) internal returns (Settlement prev) {
        uint8 norm = VerdictLib.statusOrUnknown(status);
        IntentState memory st = s.intents[intentId];
        prev = st.settlement;
        if (prev == Settlement.None) {
            st.settlement = norm == VerdictLib.STATUS_UNKNOWN ? Settlement.ProvisionalUnknown : Settlement.Final;
        } else if (
            prev == Settlement.ProvisionalUnknown
                && (norm == VerdictLib.STATUS_ACCEPTED || norm == VerdictLib.STATUS_REJECTED)
        ) {
            st.settlement = Settlement.Final;
        } else {
            revert AlreadySettled(intentId);
        }
        st.status = norm;
        st.settledAt = uint40(block.timestamp);
        if (neverRested(norm)) st.neverRested = ALL_ELEMENTS;
        s.intents[intentId] = st;
    }

    /// @notice Record a scalar verdict for a **place** intent, or for a batch place whose verdict
    /// arrived as a scalar. {settle}, then R2: an `Accepted` filled size raises element 0.
    ///
    /// @dev `Unknown` then `Rejected` stops later reports and keeps what was credited: the enclave
    /// removes the chains from then on and takes back nothing it signed.
    function notePlace(
        Store storage s,
        bytes32 placeId,
        uint8 status,
        uint128 filledSz
    ) internal returns (Settlement prev) {
        prev = settle(s, placeId, status);
        if (status == VerdictLib.STATUS_ACCEPTED && filledSz != 0) _raise(s.rungs[placeId][0], filledSz);
    }

    /// @notice Record a scalar verdict for a **modify** intent. {settle} only: R2 never adds a
    /// modify's filled size, because the stream's `cumSz` carries it. A never-rested status makes
    /// every report `placedBy` this modify ignored (R3).
    function noteModify(Store storage s, bytes32 modifyId, uint8 status) internal returns (Settlement prev) {
        prev = settle(s, modifyId, status);
    }

    /// @notice Record a batch verdict for a **place** intent: every element at once. An element is
    /// marked never rested unless it is `EL_RESTING`, `EL_FILLED` or `EL_UNKNOWN` (any unfamiliar
    /// nonzero element status reads as `EL_UNKNOWN`; zero reverts). A batch `Rejected` marks every
    /// element, as the enclave reads it. A nonzero filled size raises its element (R2).
    ///
    /// @dev Does not check that the batch status follows from the elements (that check would
    /// revert on a status a later enclave adds). Unfamiliar nonzero batch statuses normalize to
    /// `STATUS_UNKNOWN`; zero reverts `UnknownBatchStatus(0)`. One slot write for the whole verdict,
    /// plus one per element with a filled size.
    function notePlaceBatch(
        Store storage s,
        bytes32 placeId,
        uint8 batchStatus,
        uint8[] memory statuses,
        uint128[] memory filledSzs
    ) internal {
        uint8 normBatch = VerdictLib.batchStatusOrUnknown(batchStatus);
        uint256 n = statuses.length;
        if (filledSzs.length != n) revert VerdictLib.BatchLengthMismatch();
        if (n == 0 || n > VerdictLib.MAX_BATCH_ELEMENTS) revert VerdictLib.BatchCountOutOfRange(n);
        if (s.intents[placeId].settlement != Settlement.None) revert AlreadySettled(placeId);

        uint64 mask;
        uint64 bit = 1;
        bool batchRejected = normBatch == VerdictLib.BATCH_REJECTED;
        for (uint256 j = 0; j < n; j++) {
            bool mayRest = _mayRest(statuses[j]);
            if (!mayRest) mask |= bit;
            if (!batchRejected && mayRest && filledSzs[j] != 0) _raise(s.rungs[placeId][j], filledSzs[j]);
            bit <<= 1;
        }
        if (batchRejected) mask = ALL_ELEMENTS;
        s.intents[placeId] = IntentState(Settlement.Final, normBatch, mask, uint40(block.timestamp));
    }

    /// @notice Record a batch verdict for a **modify** intent. Element `j` modified the order of
    /// `(placeIds[j], elems[j])`, the receiver's own bookkeeping from emit time. An element that is
    /// not `EL_RESTING`, `EL_FILLED` or `EL_UNKNOWN` issued no successor, so reports `placedBy`
    /// this modify on that rung are ignored (R3). A batch `Rejected` covers every element through
    /// its status (skipping per-element storage writes). If a batch modifies the same `(placeId, e)`
    /// multiple times and at least one element may rest, that rung stays open for fills. Filled sizes
    /// are not taken (R2).
    ///
    /// @dev Does not move any rung's head: {expectModify} at emit is the only writer (R4).
    /// Unfamiliar nonzero batch statuses normalize to `STATUS_UNKNOWN` so they never collide with
    /// scalar never-rested codes; zero reverts `UnknownBatchStatus(0)`.
    function noteModifyBatch(
        Store storage s,
        bytes32 modifyId,
        uint8 batchStatus,
        uint8[] memory statuses,
        bytes32[] memory placeIds,
        uint8[] memory elems
    ) internal {
        uint8 normBatch = VerdictLib.batchStatusOrUnknown(batchStatus);
        uint256 n = statuses.length;
        if (placeIds.length != n || elems.length != n) revert VerdictLib.BatchLengthMismatch();
        if (n == 0 || n > VerdictLib.MAX_BATCH_ELEMENTS) revert VerdictLib.BatchCountOutOfRange(n);
        if (s.intents[modifyId].settlement != Settlement.None) revert AlreadySettled(modifyId);

        if (normBatch == VerdictLib.BATCH_REJECTED) {
            // Validate all elements/statuses, but skip per-rung SSTORE writes because `_modifyNeverRested`
            // already checks `neverRested(s.intents[modifyId].status)` (`BATCH_REJECTED == STATUS_REJECTED`).
            for (uint256 j = 0; j < n; j++) {
                if (elems[j] >= VerdictLib.MAX_BATCH_ELEMENTS) revert ElementOutOfRange(elems[j]);
                VerdictLib.elementStatusOrUnknown(statuses[j]);
            }
        } else {
            // Aggregate per unique `placeId` in memory: a rung modified multiple times in one batch is only
            // marked never-rested if NONE of its elements in this batch may rest (`neverMask & ~restMask`).
            bytes32[] memory uniquePlaces = new bytes32[](n);
            uint64[] memory neverMasks = new uint64[](n);
            uint64[] memory restMasks = new uint64[](n);
            uint256 uCount = 0;

            for (uint256 j = 0; j < n; j++) {
                uint8 e = elems[j];
                if (e >= VerdictLib.MAX_BATCH_ELEMENTS) revert ElementOutOfRange(e);
                bool mayRest = _mayRest(statuses[j]);
                bytes32 pid = placeIds[j];
                uint256 idx = uCount;
                for (uint256 k = 0; k < uCount; k++) {
                    if (uniquePlaces[k] == pid) {
                        idx = k;
                        break;
                    }
                }
                if (idx == uCount) {
                    uniquePlaces[uCount] = pid;
                    uCount++;
                }
                uint64 bit = uint64(1) << e;
                if (mayRest) restMasks[idx] |= bit;
                else neverMasks[idx] |= bit;
            }

            for (uint256 k = 0; k < uCount; k++) {
                uint64 effectiveNever = neverMasks[k] & ~restMasks[k];
                if (effectiveNever != 0) s.modifyNeverRested[modifyId][uniquePlaces[k]] |= effectiveNever;
            }
        }
        s.intents[modifyId] = IntentState(Settlement.Final, normBatch, 0, uint40(block.timestamp));
    }

    /// @notice **Required for R4.** Call in the transaction that emits a modify, once per element
    /// it modifies: `modifyId` becomes the element's latest head, and {Rung.headFilled} clears.
    ///
    /// @dev Reverts {ZeroModifyId} if `modifyId == bytes32(0)` and returns early without mutating an
    /// already-terminal rung (so a batch modify touching one already-closed rung still tracks the rest).
    /// The head moves only here, in emit order, never on a verdict. So a `TERMINAL` placed by
    /// the latest modify reads as linked even when it lands before that modify's verdict,
    /// and an older modify's late verdict cannot move the head back. A receiver that skips
    /// this sees every `TERMINAL` placed by a modify as unlinked.
    function expectModify(Store storage s, bytes32 placeId, uint8 element, bytes32 modifyId) internal {
        if (element >= VerdictLib.MAX_BATCH_ELEMENTS) revert ElementOutOfRange(element);
        if (modifyId == bytes32(0)) revert ZeroModifyId();
        Rung storage r = s.rungs[placeId][element];
        if (r.terminal) return;
        s.heads[placeId][element] = modifyId;
        if (r.headFilled) r.headFilled = false;
    }

    /// @notice Clear {Rung.needsReconcile} once the receiver has reconciled the element by cloid.
    function clearReconcile(Store storage s, bytes32 placeId, uint8 element) internal {
        s.rungs[placeId][element].needsReconcile = false;
    }

    // ---------------------------------------------------------------------------------------------
    // Fills
    // ---------------------------------------------------------------------------------------------

    /// @notice Verify, decode and apply a 120-byte fill report. `ignoredReason` is 0 when the
    /// report was applied, else one of the `IGNORED_*` reasons.
    ///
    /// @dev Pass the emit-time agent recorded for `decodeFill(fill).placedBy` (not `intentId`).
    /// Reverts {FillAlreadySeen} on a seq already seen (R1), applied or ignored.
    function onFill(
        Store storage s,
        address agent,
        bytes32 intentId,
        bytes calldata fill,
        bytes calldata signature
    ) internal returns (VerdictLib.Fill memory v, uint8 ignoredReason) {
        VerdictLib.requireFillSignedBy(agent, intentId, fill, signature);
        v = VerdictLib.decodeFill(fill);
        ignoredReason = applyFill(s, intentId, v);
    }

    /// @notice Apply a report that the caller has already verified (against the emit-time agent of
    /// `v.placedBy`). R1, then R4's end, then R3, then R2 and R4.
    function applyFill(Store storage s, bytes32 intentId, VerdictLib.Fill memory v) internal returns (uint8) {
        uint8 e = v.element;
        if (e >= VerdictLib.MAX_BATCH_ELEMENTS) revert ElementOutOfRange(e);

        // R1, before anything else: an ignored report is still seen.
        _markSeen(s, intentId, v.seq);

        Rung storage rSlot = s.rungs[intentId][e];
        Rung memory r = rSlot;
        {
            uint8 reason = _ignoredReason(s, intentId, e, v.placedBy, r.terminal);
            if (reason != 0) {
                // Out-of-order TERMINAL-before-FINAL: still preserve `headFilled` when a valid head FINAL
                // report arrives after a clean (linked) TERMINAL already closed the stream.
                if (
                    reason == IGNORED_AFTER_TERMINAL && !r.headFilled && !r.needsReconcile
                        && (v.flags & VerdictLib.FILL_FINAL != 0) && v.placedBy == headOf(s, intentId, e)
                        && _ignoredReason(s, intentId, e, v.placedBy, false) == 0
                ) {
                    rSlot.headFilled = true;
                }
                emit FillIgnored(intentId, e, v.seq, reason);
                return reason;
            }
        }

        // Couple `position` and `cumQuote` updates so out-of-order fills never mix size from one seq
        // with quote from another. Superseded fills carrying no R4 flag return `IGNORED_STALE`.
        bool advances = v.cumSz > r.position || (v.cumSz == r.position && v.cumQuote > r.cumQuote);
        bool hasR4Flags = v.flags & (VerdictLib.FILL_FINAL | VerdictLib.FILL_TERMINAL | VerdictLib.FILL_STOPPED) != 0;
        if (!advances && !hasR4Flags && r.position > 0) {
            emit FillIgnored(intentId, e, v.seq, IGNORED_STALE);
            return IGNORED_STALE;
        }

        if (advances) {
            r.position = v.cumSz;
            r.cumQuote = v.cumQuote;
        }
        r.lastReportAt = uint40(block.timestamp);
        if (hasR4Flags) {
            _applyR4Flags(s, intentId, e, v.flags, v.placedBy, r);
        }
        rSlot.position = r.position;
        rSlot.cumQuote = r.cumQuote;
        rSlot.lastReportAt = r.lastReportAt;
        rSlot.headFilled = r.headFilled;
        rSlot.terminal = r.terminal;
        rSlot.needsReconcile = r.needsReconcile;
        emit FillAccepted(intentId, e, v.seq, v.flags, v.cumSz, v.cumQuote, r.position);
        return 0;
    }

    // ---------------------------------------------------------------------------------------------
    // Reads
    // ---------------------------------------------------------------------------------------------

    function intentOf(Store storage s, bytes32 intentId) internal view returns (IntentState memory) {
        return s.intents[intentId];
    }

    function rungOf(Store storage s, bytes32 placeId, uint8 element) internal view returns (Rung memory) {
        return s.rungs[placeId][element];
    }

    /// @notice The latest modify emitted for the element, or the place itself if none.
    function headOf(Store storage s, bytes32 placeId, uint8 element) internal view returns (bytes32) {
        bytes32 h = s.heads[placeId][element];
        return h == bytes32(0) ? placeId : h;
    }

    /// @notice Whether report `seq` of `intentId` was seen (applied or ignored).
    function fillSeen(Store storage s, bytes32 intentId, uint16 seq) internal view returns (bool) {
        return (s.seen[intentId][uint256(seq) >> 8] >> (seq & 0xff)) & 1 == 1;
    }

    /// @notice R4's timeout input: the latest of the element's last applied report and its place
    /// verdict, 0 if neither. A stream with no news for longer than the receiver's timeout may have
    /// ended unreported: reconcile by cloid.
    function lastActivity(Store storage s, bytes32 placeId, uint8 element) internal view returns (uint40) {
        uint40 a = s.rungs[placeId][element].lastReportAt;
        uint40 b = s.intents[placeId].settledAt;
        return a > b ? a : b;
    }

    // ---------------------------------------------------------------------------------------------
    // Pure helpers
    // ---------------------------------------------------------------------------------------------

    /// @notice R3's statuses: the action never rested (`Rejected`, `Refused`, `NotSubmitted`,
    /// `Shed`). `BATCH_REJECTED` equals `STATUS_REJECTED`, so a batch status reads the same.
    function neverRested(
        uint8 status
    ) internal pure returns (bool) {
        return status == VerdictLib.STATUS_REJECTED || status == VerdictLib.STATUS_REFUSED
            || status == VerdictLib.STATUS_NOT_SUBMITTED || status == VerdictLib.STATUS_SHED;
    }

    // ---------------------------------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------------------------------

    function _ignoredReason(
        Store storage s,
        bytes32 intentId,
        uint8 e,
        bytes32 placedBy,
        bool isTerminal
    ) private view returns (uint8) {
        if (isTerminal) return IGNORED_AFTER_TERMINAL;
        if ((s.intents[intentId].neverRested >> e) & 1 == 1) return IGNORED_NEVER_RESTED;
        if (placedBy != intentId && _modifyNeverRested(s, placedBy, intentId, e)) {
            return IGNORED_MODIFY_NEVER_RESTED;
        }
        return 0;
    }

    function _markSeen(Store storage s, bytes32 intentId, uint16 seq) private {
        uint256 page = uint256(seq) >> 8;
        uint256 bit = uint256(1) << (seq & 0xff);
        uint256 seen = s.seen[intentId][page];
        if (seen & bit != 0) revert FillAlreadySeen(intentId, seq);
        s.seen[intentId][page] = seen | bit;
    }

    function _applyR4Flags(
        Store storage s,
        bytes32 intentId,
        uint8 e,
        uint8 flags,
        bytes32 placedBy,
        Rung memory r
    ) private {
        bytes32 head = headOf(s, intentId, e);
        if (flags & VerdictLib.FILL_FINAL != 0 && placedBy == head) r.headFilled = true;
        if (flags & VerdictLib.FILL_STOPPED != 0) {
            r.terminal = true;
            r.needsReconcile = true;
            emit StreamStopped(intentId, e, placedBy);
        }
        if (flags & VerdictLib.FILL_TERMINAL != 0) {
            r.terminal = true;
            if (placedBy != head) {
                r.needsReconcile = true;
                emit StreamUnlinkedOnTerminal(intentId, e, placedBy, head);
            }
        }
    }

    /// @dev An element whose order may rest and report: `EL_RESTING`, `EL_FILLED` or `EL_UNKNOWN`,
    /// with every unfamiliar nonzero status read as `EL_UNKNOWN` (zero reverts). The enclave's own
    /// place outcome per element.
    function _mayRest(
        uint8 raw
    ) private pure returns (bool) {
        uint8 st = VerdictLib.elementStatusOrUnknown(raw);
        return st == VerdictLib.EL_RESTING || st == VerdictLib.EL_FILLED || st == VerdictLib.EL_UNKNOWN;
    }

    function _modifyNeverRested(
        Store storage s,
        bytes32 modifyId,
        bytes32 placeId,
        uint8 element
    ) private view returns (bool) {
        if (neverRested(s.intents[modifyId].status)) return true;
        return (s.modifyNeverRested[modifyId][placeId] >> element) & 1 == 1;
    }

    /// @dev R2: a max, never an assignment. A filled size above `uint64` saturates; the enclave
    /// caps it at the order size, so it does not occur. Clears `cumQuote` when raising `position`
    /// from a verdict (which carries no quote) so `cumQuote` never lags `position`; the matching
    /// fill report repopulates `cumQuote` via `v.cumSz == r.position && v.cumQuote > r.cumQuote`.
    function _raise(Rung storage r, uint128 filled) private {
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 sz = filled > type(uint64).max ? type(uint64).max : uint64(filled);
        if (sz > r.position) {
            r.position = sz;
            r.cumQuote = 0;
        }
    }
}
