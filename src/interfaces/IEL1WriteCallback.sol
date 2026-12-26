// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IEL1WriteVerdictReceiver
/// @notice Callback interface for sealed scalar verdicts delivered by `VerdictDispatcher`.
/// @dev Never trust `msg.sender`: anyone may relay a signed verdict. Record the active agent at emit for each
///      intent (e.g. `ElysiumCoreLinked._recordIntentAgent`) and verify against that emit-time agent via
///      `VerdictLib.requireSignedBy` (or `VerdictLib.recover` + `_requireIntentAgent`): an intent's verdicts
///      are signed by the agent of the link it was emitted under, and keep arriving under that agent after a
///      rotation. Unfamiliar nonzero statuses are verified over the raw wire status before being treated as
///      `STATUS_UNKNOWN`.
///      **Do NOT call `EL1Read` precompiles (`0x800`–`0x8FF`, except `0x809`) inside callbacks:** `VerdictDispatcher`
///      runs with an empty EIP-2930 `accessList`, so any HyperCore read reverts `EL1ReadUnavailable(2)` on-chain
///      (`0xE15` control views such as `blockTimeMs()` remain callable). Reconcile in a separate transaction with
///      `eth_createAccessList`.
interface IEL1WriteVerdictReceiver {
    function onVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata signature
    ) external;
}

/// @title IEL1WriteBatchVerdictReceiver
/// @notice Callback interface for sealed batch verdicts delivered by `VerdictDispatcher`.
/// @dev Verify against the emit-time agent recorded for `intentId` via `VerdictLib.requireBatchSignedBy` (or
///      `VerdictLib.recoverBatch` + `_requireIntentAgent`), as for `onVerdict`.
interface IEL1WriteBatchVerdictReceiver {
    function onBatchVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs,
        bytes calldata signature
    ) external;
}

/// @title IEL1WriteFillReceiver
/// @notice Callback interface for fill reports (120 bytes) delivered for resting orders with `maxFills > 0`.
/// @dev Decode `fill` with `VerdictLib.decodeFill`, then verify against the emit-time agent recorded for
///      `f.placedBy` (NOT `intentId` — a report is signed by the agent of its `placedBy` intent's link) via
///      `VerdictLib.requireFillSignedBy` or `VerdictLib.recoverFill` + `_requireIntentAgent`.
interface IEL1WriteFillReceiver {
    function onFillVerdict(bytes32 intentId, bytes calldata fill, bytes calldata signature) external;
}

/// @title IEL1WriteCallback
/// @notice Combined sealed callback interface for contracts handling scalar, batch, and fill verdicts.
interface IEL1WriteCallback is IEL1WriteVerdictReceiver, IEL1WriteBatchVerdictReceiver, IEL1WriteFillReceiver {}
