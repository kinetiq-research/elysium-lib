// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {VerdictLib} from "../../src/libraries/el1write/VerdictLib.sol";
import {FillStreamLib} from "../../src/libraries/el1write/FillStreamLib.sol";

/// @title A reference receiver for fill streams: sealed verdicts and fill reports, with the stream
/// rules R1-R4 kept by `FillStreamLib`.
///
/// @notice It shows where each library call goes, and nothing more: it reacts to nothing, and
/// emits nothing itself. A real contract emits its own intents (the emitter refuses a
/// `callbackTo` other than the emitting account) and does what {trackPlace} / {trackModify} do in
/// the same transaction as the emit, from its own state, without an owner call.
///
/// @dev **What it needs from the emit side.**
/// 1. Record the active agent at emit for every place and modify intent (`_intentAgents[id] = agent`).
///    Verdicts verify against `_intentAgents[intentId]`; fill reports decode `fill` first and verify
///    against `_intentAgents[f.placedBy]` (NOT `intentId`), so rotations between place and modify
///    bind every delivery to the exact agent that signed it.
/// 2. A verdict does not say whether its intent was a place or a modify, nor which rungs a modify's
///    elements target. The receiver knows both from its own emits: here {trackModify} records them.
///    An id recorded by {trackPlace} (not {trackModify}) is a place.
///
/// @dev **One place per modify, here.** {trackModify} takes one place intent per modify, which a
/// ladder whose rungs all come from one place batch satisfies. A modify that spans several place
/// batches passes one place id per element to `FillStreamLib.noteModifyBatch`.
contract FillStreamReceiver {
    using FillStreamLib for FillStreamLib.Store;

    /// @notice What a modify targets: element `i` of the modify changed element `elems[i]` of
    /// `placeId`.
    struct ModifyTarget {
        bytes32 placeId;
        bytes elems;
    }

    /// @notice The current active agent of the account that emits this receiver's intents.
    address public agent;
    /// @notice Stands in for the contract's own emit path ({trackPlace}, {trackModify}, {clearReconcile}).
    address public immutable owner;

    mapping(bytes32 modifyId => ModifyTarget) private _modifies;
    mapping(bytes32 intentId => address) private _intentAgents;

    error ZeroAgent();
    error NotOwner();
    error ZeroPlace();
    error IntentAlreadyTracked(bytes32 intentId);
    error ModifyAlreadyTracked(bytes32 modifyId);

    constructor(
        address agent_
    ) {
        if (agent_ == address(0)) revert ZeroAgent();
        agent = agent_;
        owner = msg.sender;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ---------------------------------------------------------------------------------------------
    // The emit side
    // ---------------------------------------------------------------------------------------------

    /// @notice Update the active agent for subsequent emits (e.g. after a rotation). Earlier emits
    /// keep verifying against the agent recorded for them at emit time.
    function setAgent(
        address agent_
    ) external onlyOwner {
        if (agent_ == address(0)) revert ZeroAgent();
        agent = agent_;
    }

    /// @notice Record a place intent's emit-time agent. A real contract runs this in the emitting
    /// transaction.
    function trackPlace(
        bytes32 placeId
    ) external onlyOwner {
        if (placeId == bytes32(0)) revert ZeroPlace();
        if (_intentAgents[placeId] != address(0)) revert IntentAlreadyTracked(placeId);
        _intentAgents[placeId] = agent;
    }

    /// @notice Record a modify at its emit: its emit-time agent, its target rungs, and each rung's
    /// new head (R4, `FillStreamLib.expectModify`). A real contract runs this in the emitting
    /// transaction.
    function trackModify(bytes32 modifyId, bytes32 placeId, uint8[] calldata elems) external onlyOwner {
        if (placeId == bytes32(0)) revert ZeroPlace();
        uint256 n = elems.length;
        if (n == 0 || n > VerdictLib.MAX_BATCH_ELEMENTS) revert VerdictLib.BatchCountOutOfRange(n);
        ModifyTarget storage t = _modifies[modifyId];
        if (t.placeId != bytes32(0)) revert ModifyAlreadyTracked(modifyId);
        if (_intentAgents[modifyId] != address(0)) revert IntentAlreadyTracked(modifyId);

        FillStreamLib.Store storage s = FillStreamLib.defaultStore();
        bytes memory packed = new bytes(n);
        for (uint256 i = 0; i < n; i++) {
            packed[i] = bytes1(elems[i]);
            s.expectModify(placeId, elems[i], modifyId);
        }
        t.placeId = placeId;
        t.elems = packed;
        _intentAgents[modifyId] = agent;
    }

    /// @notice After reconciling an unlinked `TERMINAL` or a `STOPPED` fill report by cloid.
    function clearReconcile(bytes32 placeId, uint8 element) external onlyOwner {
        FillStreamLib.defaultStore().clearReconcile(placeId, element);
    }

    // ---------------------------------------------------------------------------------------------
    // Deliveries
    // ---------------------------------------------------------------------------------------------

    /// @notice A sealed scalar verdict. Anyone may relay; the signature against the emit-time agent
    /// is the authority.
    function onVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata signature
    ) external {
        VerdictLib.requireSignedBy(_intentAgents[intentId], intentId, status, coreHeight, filledSz, signature);
        FillStreamLib.Store storage s = FillStreamLib.defaultStore();
        if (_modifies[intentId].placeId != bytes32(0)) {
            s.noteModify(intentId, status);
        } else {
            s.notePlace(intentId, status, filledSz);
        }
    }

    /// @notice A sealed batch verdict. The arrays are `memory` for the legacy code generator's stack.
    function onBatchVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs,
        bytes calldata signature
    ) external {
        VerdictLib.requireBatchSignedBy(
            _intentAgents[intentId], intentId, status, coreHeight, statuses, keys, oids, filledSzs, signature
        );
        ModifyTarget storage t = _modifies[intentId];
        if (t.placeId == bytes32(0)) {
            FillStreamLib.defaultStore().notePlaceBatch(intentId, status, statuses, filledSzs);
        } else {
            _noteModifyBatch(intentId, status, statuses, t);
        }
    }

    /// @dev The modify's elements, matched to the rungs recorded at its emit.
    function _noteModifyBatch(
        bytes32 modifyId,
        uint8 status,
        uint8[] memory statuses,
        ModifyTarget storage t
    ) private {
        bytes memory packed = t.elems;
        uint256 n = statuses.length;
        if (packed.length != n) revert VerdictLib.BatchLengthMismatch();
        bytes32 placeId = t.placeId;
        bytes32[] memory placeIds = new bytes32[](n);
        uint8[] memory elems = new uint8[](n);
        for (uint256 i = 0; i < n; i++) {
            placeIds[i] = placeId;
            elems[i] = uint8(packed[i]);
        }
        FillStreamLib.defaultStore().noteModifyBatch(modifyId, status, statuses, placeIds, elems);
    }

    /// @notice A fill report (120 bytes). Verifies against the emit-time agent of `f.placedBy` (not
    /// `intentId`), then applies R1-R4 via `FillStreamLib`.
    function onFillVerdict(bytes32 intentId, bytes calldata fill, bytes calldata signature) external {
        VerdictLib.Fill memory f = VerdictLib.decodeFill(fill);
        VerdictLib.requireFillSignedBy(_intentAgents[f.placedBy], intentId, fill, signature);
        FillStreamLib.defaultStore().applyFill(intentId, f);
    }

    // ---------------------------------------------------------------------------------------------
    // Reads
    // ---------------------------------------------------------------------------------------------

    function rung(bytes32 placeId, uint8 element) external view returns (FillStreamLib.Rung memory) {
        return FillStreamLib.defaultStore().rungOf(placeId, element);
    }

    function intent(
        bytes32 intentId
    ) external view returns (FillStreamLib.IntentState memory) {
        return FillStreamLib.defaultStore().intentOf(intentId);
    }

    function intentAgent(
        bytes32 intentId
    ) external view returns (address) {
        return _intentAgents[intentId];
    }

    function headOf(bytes32 placeId, uint8 element) external view returns (bytes32) {
        return FillStreamLib.defaultStore().headOf(placeId, element);
    }

    function fillSeen(bytes32 intentId, uint16 seq) external view returns (bool) {
        return FillStreamLib.defaultStore().fillSeen(intentId, seq);
    }

    function lastActivity(bytes32 placeId, uint8 element) external view returns (uint40) {
        return FillStreamLib.defaultStore().lastActivity(placeId, element);
    }

    function modifyTarget(
        bytes32 modifyId
    ) external view returns (ModifyTarget memory) {
        return _modifies[modifyId];
    }
}
