// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title VerdictLib
 * @notice Sealed verdict, batch verdict, and fill verdict verification & decoding for `EL1Write` callbacks.
 *
 * @dev Verifies sealed verdict and fill wire formats delivered by `VerdictDispatcher`. Legacy (witness-bearing)
 *      formats are intentionally omitted. The signed domain tag strings (`"elysium-verdict/v2"`,
 *      `"elysium-batch-verdict/v2"`, `"elysium-fill-verdict/v2"`) remain unchanged on the wire.
 *
 *      Every `require*SignedBy` binds `block.chainid` and `address(this)`, checks non-zero `agent`,
 *      and enforces canonical low-S secp256k1 signatures. Scalar verification also enforces {check}
 *      (status/height/`filledSz` envelope rules), batch verification enforces non-zero statuses and
 *      height on named batch statuses, and fill verification checks exact `FILL_LEN` (120 bytes) only —
 *      fill payload fields themselves are **host-witnessed** (see {Fill} and `docs/FILL_STREAMS.md`).
 *      Unfamiliar nonzero statuses are verified by signature over the raw wire fields before callers treat
 *      them as `Unknown` (`statusOrUnknown`, `batchStatusOrUnknown`, `elementStatusOrUnknown`); zero is
 *      always rejected.
 */
library VerdictLib {
    // --------------------------------------------------------- domain tags & constants

    bytes32 internal constant VERDICT_TAG = keccak256("elysium-verdict/v2");
    bytes32 internal constant BATCH_VERDICT_TAG = keccak256("elysium-batch-verdict/v2");
    bytes32 internal constant FILL_VERDICT_TAG = keccak256("elysium-fill-verdict/v2");

    /// @dev secp256k1 half curve order (EIP-2 low-S bound).
    uint256 private constant SECP256K1_HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    // Scalar verdict statuses (zero is invalid)
    uint8 internal constant STATUS_ACCEPTED = 1;
    uint8 internal constant STATUS_REJECTED = 2;
    uint8 internal constant STATUS_REFUSED = 3;
    /// @notice Not submitted by the sealed enclave; retry-safe.
    uint8 internal constant STATUS_NOT_SUBMITTED = 4;
    uint8 internal constant STATUS_SHED = 5;
    /// @notice Sent to HyperCore, outcome unknown (timeout/unreadable). Do NOT blindly retry — reconcile via EL1Read.
    uint8 internal constant STATUS_UNKNOWN = 6;

    // Batch verdict statuses (zero is invalid)
    uint8 internal constant BATCH_ACCEPTED = 1;
    uint8 internal constant BATCH_REJECTED = 2;
    uint8 internal constant BATCH_PARTIAL = 7;

    // Per-element batch statuses (zero is invalid)
    uint8 internal constant EL_RESTING = 1;
    uint8 internal constant EL_FILLED = 2;
    uint8 internal constant EL_ERROR = 3;
    uint8 internal constant EL_CANCELLED = 4;
    uint8 internal constant EL_GONE = 5;
    uint8 internal constant EL_UNKNOWN = 6;
    /// @notice Modify cancelled its live target, then HyperCore refused the replacement; nothing rests.
    uint8 internal constant EL_TARGET_GONE = 7;
    /// @notice Modify replacement was refused before touching the target; whatever rested still rests.
    uint8 internal constant EL_TARGET_UNTOUCHED = 8;

    uint256 internal constant MAX_BATCH_ELEMENTS = 39;
    uint256 internal constant BATCH_ELEMENT_LEN = 41;

    /// @notice Packed byte length of a fill payload.
    uint256 internal constant FILL_LEN = 120;

    /// @notice `Fill.flags` bit masks.
    uint8 internal constant FILL_FINAL = 1; // head order fully filled (`orderCumSz == sz`)
    uint8 internal constant FILL_CROSSED = 2; // fill took liquidity (host-witnessed: the host's word)
    uint8 internal constant FILL_TERMINAL = 4; // no later report follows for this element (host-witnessed: the host's word)
    uint8 internal constant FILL_STOPPED = 8; // host stopped watching without confirming order closed (host-witnessed; reconcile via EL1Read)

    // --------------------------------------------------------- structs & errors

    /// @notice Decoded 120-byte fill report.
    /// @dev Every field is **host-witnessed** (the executor host's word), bounded by the enclave only against the
    ///      order chain it subscribed: price is checked on the limit side only (no floor on buys, no ceiling on
    ///      sells), and `cumSz` is bounded by the chain's additive `cum_bound` (which widens on every linked modify
    ///      and never shrinks). Do not pay out proceeds or release value from fill-report totals alone; cap against
    ///      your own order sizes and cross-check with `EL1Read` (`orderByCloid` / `openOrders` / `userFills`).
    struct Fill {
        uint8 element;
        uint16 seq;
        uint8 flags;
        uint32 step;
        uint64 tid;
        uint64 oid;
        uint64 px;
        uint64 sz;
        uint64 orderCumSz;
        uint64 cumSz;
        uint128 cumQuote;
        uint64 timeMs;
        uint64 coreHeight;
        bytes32 placedBy;
    }

    error BadSignatureLength(uint256 length);
    error UnknownStatus(uint8 status);
    error UnknownBatchStatus(uint8 status);
    error WrongSigner(address recovered);
    error AgentNotSet();
    error BatchLengthMismatch();
    error BatchCountOutOfRange(uint256 count);
    error HeightRequired(uint8 status);
    error HeightNotAllowed(uint8 status, uint64 coreHeight);
    error FillNotAllowed(uint8 status, uint128 filledSz);
    error BadFillLength(uint256 length);
    error InsufficientGas(uint256 left, uint256 required);

    // --------------------------------------------------------- scalar & batch verification

    /// @notice Validates a sealed scalar verdict and returns the recovered non-zero signer, or reverts.
    /// @dev Unfamiliar nonzero statuses (`> STATUS_UNKNOWN`) are verified by signature over the raw wire
    ///      fields here; callers should normalize them via {statusOrUnknown} (or `FillStreamLib.settle`)
    ///      only after confirming the signer.
    function recover(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata signature
    ) internal view returns (address signer) {
        if (signature.length != 65) revert BadSignatureLength(signature.length);
        check(status, coreHeight, filledSz);
        signer = _recover(digest(block.chainid, address(this), intentId, status, coreHeight, filledSz), signature);
        if (signer == address(0)) revert WrongSigner(address(0));
    }

    /// @notice Validates a sealed scalar verdict and recovers `agent`, or reverts.
    function requireSignedBy(
        address agent,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata signature
    ) internal view {
        if (agent == address(0)) revert AgentNotSet();
        address recovered = recover(intentId, status, coreHeight, filledSz, signature);
        if (recovered != agent) revert WrongSigner(recovered);
    }

    /// @notice Validates a sealed batch verdict and returns the recovered non-zero signer, or reverts.
    /// @dev Zero batch or element statuses revert. Unfamiliar nonzero batch and element statuses are
    ///      verified by signature over the raw wire fields here; callers should normalize them via
    ///      {batchStatusOrUnknown} and {elementStatusOrUnknown} only after confirming the signer.
    function recoverBatch(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs,
        bytes calldata signature
    ) internal view returns (address signer) {
        if (signature.length != 65) revert BadSignatureLength(signature.length);
        if (status == 0) revert UnknownBatchStatus(0);
        if ((status == BATCH_ACCEPTED || status == BATCH_REJECTED || status == BATCH_PARTIAL) && coreHeight == 0) {
            revert HeightRequired(status);
        }

        bytes32 eh = batchElementsHash(statuses, keys, oids, filledSzs);
        signer = _recover(
            batchDigest(block.chainid, address(this), intentId, status, coreHeight, uint8(statuses.length), eh),
            signature
        );
        if (signer == address(0)) revert WrongSigner(address(0));
    }

    /// @notice Validates a sealed batch verdict and recovers `agent`, or reverts.
    function requireBatchSignedBy(
        address agent,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs,
        bytes calldata signature
    ) internal view {
        if (agent == address(0)) revert AgentNotSet();
        address recovered = recoverBatch(intentId, status, coreHeight, statuses, keys, oids, filledSzs, signature);
        if (recovered != agent) revert WrongSigner(recovered);
    }

    // --------------------------------------------------------- fill verification & decoding

    /// @notice Validates a fill report (120 bytes) and returns the recovered non-zero signer, or reverts.
    function recoverFill(
        bytes32 intentId,
        bytes calldata fill,
        bytes calldata signature
    ) internal view returns (address signer) {
        if (signature.length != 65) revert BadSignatureLength(signature.length);
        if (fill.length != FILL_LEN) revert BadFillLength(fill.length);
        signer = _recover(fillDigest(block.chainid, address(this), intentId, fill), signature);
        if (signer == address(0)) revert WrongSigner(address(0));
    }

    /// @notice Validates a fill report (120 bytes) and recovers `agent`, or reverts.
    /// @dev Pass the emit-time agent recorded for `decodeFill(fill).placedBy` (not `intentId`).
    function requireFillSignedBy(
        address agent,
        bytes32 intentId,
        bytes calldata fill,
        bytes calldata signature
    ) internal view {
        if (agent == address(0)) revert AgentNotSet();
        address recovered = recoverFill(intentId, fill, signature);
        if (recovered != agent) revert WrongSigner(recovered);
    }

    /// @notice Decodes a 120-byte fill payload into `Fill`.
    function decodeFill(
        bytes calldata fill
    ) internal pure returns (Fill memory f) {
        if (fill.length != FILL_LEN) revert BadFillLength(fill.length);
        f.element = uint8(fill[0]);
        f.seq = uint16(bytes2(fill[1:3]));
        f.flags = uint8(fill[3]);
        f.step = uint32(bytes4(fill[4:8]));
        f.tid = uint64(bytes8(fill[8:16]));
        f.oid = uint64(bytes8(fill[16:24]));
        f.px = uint64(bytes8(fill[24:32]));
        f.sz = uint64(bytes8(fill[32:40]));
        f.orderCumSz = uint64(bytes8(fill[40:48]));
        f.cumSz = uint64(bytes8(fill[48:56]));
        f.cumQuote = uint128(bytes16(fill[56:72]));
        f.timeMs = uint64(bytes8(fill[72:80]));
        f.coreHeight = uint64(bytes8(fill[80:88]));
        f.placedBy = bytes32(fill[88:120]);
    }

    // --------------------------------------------------------- status, link & gas helpers

    /// @notice Returns `true` iff `status` carries a non-zero HyperCore height (`Accepted` or `Rejected`).
    function carriesHeight(
        uint8 status
    ) internal pure returns (bool) {
        return status == STATUS_ACCEPTED || status == STATUS_REJECTED;
    }

    /// @notice Returns `status` if named (`1..STATUS_UNKNOWN`), or `STATUS_UNKNOWN` for any unfamiliar
    ///         nonzero scalar status. Reverts `UnknownStatus(0)` on `0`.
    /// @dev Call only after verifying the verdict signature over the raw wire `status`.
    function statusOrUnknown(
        uint8 status
    ) internal pure returns (uint8) {
        if (status == 0) revert UnknownStatus(0);
        return status > STATUS_UNKNOWN ? STATUS_UNKNOWN : status;
    }

    /// @notice Returns `status` if named (`BATCH_ACCEPTED`, `BATCH_REJECTED`, `BATCH_PARTIAL`), or
    ///         `STATUS_UNKNOWN` for any unfamiliar nonzero batch status. Reverts `UnknownBatchStatus(0)` on `0`.
    /// @dev Call only after verifying the batch verdict signature over the raw wire `status`.
    function batchStatusOrUnknown(
        uint8 status
    ) internal pure returns (uint8) {
        if (status == 0) revert UnknownBatchStatus(0);
        if (status == BATCH_ACCEPTED || status == BATCH_REJECTED || status == BATCH_PARTIAL) return status;
        return STATUS_UNKNOWN;
    }

    /// @notice Returns `status` if named (`1..EL_TARGET_UNTOUCHED`), or `EL_UNKNOWN` for any unfamiliar
    ///         nonzero element status. Reverts `UnknownStatus(0)` on `0`.
    /// @dev Call only after verifying the batch verdict signature over the raw wire `statuses`.
    function elementStatusOrUnknown(
        uint8 status
    ) internal pure returns (uint8) {
        if (status == 0) revert UnknownStatus(0);
        return status > EL_TARGET_UNTOUCHED ? EL_UNKNOWN : status;
    }

    /// @notice Returns `true` if a batch-modify element's target order may still rest and must be cancelled
    ///         before re-placing the rung.
    function modifyTargetMayRest(
        uint8 status
    ) internal pure returns (bool) {
        return status != EL_RESTING && status != EL_FILLED && status != EL_TARGET_GONE;
    }

    /// @notice Reverts `InsufficientGas` unless at least `n` gas remains (call before marking a verdict settled).
    function requireGas(
        uint256 n
    ) internal view {
        uint256 left = gasleft();
        if (left < n) revert InsufficientGas(left, n);
    }

    /// @notice Minimum gas to pass to `requireGas` so a nested `this.react(...)` call receives `reaction` gas
    ///         after EIP-150's 63/64 rule, plus `overhead` for pre-call work.
    function forwardable(uint256 reaction, uint256 overhead) internal pure returns (uint256) {
        return (reaction * 64 + 62) / 63 + overhead;
    }

    /// @notice Minimum gas to pass to `requireGas` so a nested call receives `reaction` gas after EIP-150's
    ///         63/64 rule AND still retains at least `postOverhead` gas after the nested call returns, plus
    ///         `preOverhead` for work before the nested call.
    function forwardable(uint256 reaction, uint256 preOverhead, uint256 postOverhead) internal pure returns (uint256) {
        uint256 eip150 = (reaction * 64 + 62) / 63;
        uint256 withPost = reaction + postOverhead;
        return (eip150 > withPost ? eip150 : withPost) + preOverhead;
    }

    // --------------------------------------------------------- low-level digests & validation

    /// @notice Validates scalar verdict envelope invariants.
    /// @dev `0` always reverts `UnknownStatus(0)`. Named statuses (`1..STATUS_UNKNOWN`) enforce exact
    ///      height and filled-size rules. Unfamiliar nonzero statuses (`> STATUS_UNKNOWN`) pass here so
    ///      {recover} / {requireSignedBy} verify the signature over the raw wire fields before callers
    ///      treat them as `STATUS_UNKNOWN`.
    function check(uint8 status, uint64 coreHeight, uint128 filledSz) internal pure {
        if (status == 0) revert UnknownStatus(0);
        if (status > STATUS_UNKNOWN) return;
        if (carriesHeight(status)) {
            if (coreHeight == 0) revert HeightRequired(status);
        } else if (coreHeight != 0) {
            revert HeightNotAllowed(status, coreHeight);
        }
        if (filledSz != 0 && status != STATUS_ACCEPTED) revert FillNotAllowed(status, filledSz);
    }

    /// @notice Sealed scalar digest: 141 bytes packed.
    function digest(
        uint256 chainId,
        address deliverTo,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz
    ) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(VERDICT_TAG, chainId, deliverTo, intentId, status, coreHeight, filledSz));
    }

    /// @notice Positional hash of batch per-element outcomes: `keccak256(n * (status(1) || key(16) || oid(8) || filledSz(16)))`.
    /// @dev Reverts `UnknownStatus(0)` if any element status is zero.
    function batchElementsHash(
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs
    ) internal pure returns (bytes32) {
        uint256 n = statuses.length;
        if (keys.length != n || oids.length != n || filledSzs.length != n) revert BatchLengthMismatch();
        if (n == 0 || n > MAX_BATCH_ELEMENTS) revert BatchCountOutOfRange(n);

        bytes memory buf = new bytes(n * BATCH_ELEMENT_LEN);
        for (uint256 i = 0; i < n; i++) {
            uint8 st = statuses[i];
            if (st == 0) revert UnknownStatus(0);
            _writeBatchElement(buf, i * BATCH_ELEMENT_LEN, st, keys[i], oids[i], filledSzs[i]);
        }
        return keccak256(buf);
    }

    function _writeBatchElement(
        bytes memory buf,
        uint256 offset,
        uint8 st,
        uint128 key,
        uint64 oid,
        uint128 fsz
    ) private pure {
        // Pack 41 bytes strictly inside `[p, p + 41)` using two overlapping 32-byte stores
        // (`[p, p + 32)` and `[p + 9, p + 41)`), never writing past `buf`'s allocated length.
        assembly ("memory-safe") {
            let p := add(add(buf, 32), offset)
            let w0 := or(or(shl(248, st), shl(120, key)), or(shl(56, oid), shr(72, fsz)))
            let w1 := or(or(shl(192, and(key, 0xffffffffffffffff)), shl(128, oid)), fsz)
            mstore(p, w0)
            mstore(add(p, 9), w1)
        }
    }

    /// @notice Sealed batch digest: 158 bytes packed.
    function batchDigest(
        uint256 chainId,
        address deliverTo,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8 count,
        bytes32 elementsHash
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encodePacked(BATCH_VERDICT_TAG, chainId, deliverTo, intentId, status, coreHeight, count, elementsHash)
        );
    }

    /// @notice Fill digest: 236 bytes packed (`tag(32) || chainId(32) || deliverTo(20) || intentId(32) || fill(120)`).
    function fillDigest(
        uint256 chainId,
        address deliverTo,
        bytes32 intentId,
        bytes memory fill
    ) internal pure returns (bytes32) {
        if (fill.length != FILL_LEN) revert BadFillLength(fill.length);
        return keccak256(abi.encodePacked(FILL_VERDICT_TAG, chainId, deliverTo, intentId, fill));
    }

    function _recover(bytes32 d, bytes calldata signature) private pure returns (address) {
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            let p := signature.offset
            r := calldataload(p)
            s := calldataload(add(p, 32))
            v := byte(0, calldataload(add(p, 64)))
        }
        if (uint256(s) > SECP256K1_HALF_N || (v != 27 && v != 28)) return address(0);
        return ecrecover(d, v, r, s);
    }
}
