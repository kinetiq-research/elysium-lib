// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FillStreamLib as L} from "../src/libraries/el1write/FillStreamLib.sol";
import {FillStreamReceiver} from "./helpers/FillStreamReceiver.sol";
import {EL1Write} from "../src/libraries/el1write/EL1Write.sol";
import {VerdictLib} from "../src/libraries/el1write/VerdictLib.sol";
import {Vm} from "forge-std/Vm.sol";

/// Direct library calls, unsigned, for the cases a signed delivery cannot reach.
contract FillStreamHarness {
    using L for L.Store;

    function settle(bytes32 id, uint8 status) external returns (L.Settlement) {
        return L.defaultStore().settle(id, status);
    }

    function intent(
        bytes32 id
    ) external view returns (L.IntentState memory) {
        return L.defaultStore().intentOf(id);
    }

    function notePlaceBatch(bytes32 id, uint8 status, uint8[] memory statuses, uint128[] memory filledSzs) external {
        L.defaultStore().notePlaceBatch(id, status, statuses, filledSzs);
    }

    function noteModifyBatch(
        bytes32 id,
        uint8 status,
        uint8[] memory statuses,
        bytes32[] memory placeIds,
        uint8[] memory elems
    ) external {
        L.defaultStore().noteModifyBatch(id, status, statuses, placeIds, elems);
    }

    function expectModify(bytes32 placeId, uint8 element, bytes32 modifyId) external {
        L.defaultStore().expectModify(placeId, element, modifyId);
    }

    function notePlace(bytes32 id, uint8 status, uint128 filledSz) external returns (L.Settlement) {
        return L.defaultStore().notePlace(id, status, filledSz);
    }

    function applyFill(bytes32 intentId, VerdictLib.Fill memory v) external returns (uint8) {
        return L.defaultStore().applyFill(intentId, v);
    }

    function rung(bytes32 placeId, uint8 element) external view returns (L.Rung memory) {
        return L.defaultStore().rungOf(placeId, element);
    }

    function head(bytes32 placeId, uint8 element) external view returns (bytes32) {
        return L.defaultStore().headOf(placeId, element);
    }

    function onFill(
        address agent,
        bytes32 intentId,
        bytes calldata fill,
        bytes calldata signature
    ) external returns (VerdictLib.Fill memory v, uint8 ignoredReason) {
        return L.defaultStore().onFill(agent, intentId, fill, signature);
    }

    function settleAt(bytes32 slot, bytes32 id, uint8 status) external returns (L.Settlement) {
        return L.storeAt(slot).settle(id, status);
    }

    function intentAt(bytes32 slot, bytes32 id) external view returns (L.IntentState memory) {
        return L.storeAt(slot).intentOf(id);
    }
}

/// The gas one call takes, read inside one call frame:
/// no transaction overhead, and the target's account touched first.
contract FillStreamGasMeter {
    function measure(address target, uint256 gasLimit, bytes calldata data) external returns (uint256 used) {
        require(target.code.length > 0, "no code at the target");
        bytes memory payload = data;
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = target.call{gas: gasLimit}(payload);
        used = g - gasleft();
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// @title `FillStreamLib` through `FillStreamReceiver`: delivery invariants R1-R4,
/// single-settlement rules, emit-time agent binding (using `placedBy` for fills), verify-before-Unknown
/// handling of unfamiliar nonzero statuses, and edge-case regressions (B1-B7).
contract FillStreamLibTest {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 constant KEY = 0xbee5;
    uint256 constant KEY2 = 0xbee6;
    uint64 constant HEIGHT = 1_190_750_031;
    uint128 constant PX = 299_000_000_000;

    FillStreamReceiver r;
    FillStreamHarness h;

    function setUp() public {
        vm.chainId(99801);
        r = new FillStreamReceiver(vm.addr(KEY));
        h = new FillStreamHarness();
    }

    // ---------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------

    function _fill(
        uint8 element,
        uint16 seq,
        uint8 flags,
        uint64 cumSz,
        bytes32 placedBy
    ) internal pure returns (bytes memory) {
        bytes memory head = abi.encodePacked(
            element, seq, flags, uint32(seq), uint64(7_000) + seq, uint64(41_552_330_917), uint64(PX), uint64(10)
        );
        bytes memory tail =
            abi.encodePacked(cumSz, cumSz, uint128(cumSz) * PX, uint64(1_763_700_000_000), HEIGHT, placedBy);
        return abi.encodePacked(head, tail);
    }

    function _sigWith(uint256 key, bytes32 d) internal pure returns (bytes memory) {
        (uint8 v, bytes32 rr, bytes32 ss) = vm.sign(key, d);
        return abi.encodePacked(rr, ss, v);
    }

    function _sig(
        bytes32 d
    ) internal pure returns (bytes memory) {
        return _sigWith(KEY, d);
    }

    function _ensureTracked(
        bytes32 id
    ) internal {
        if (r.intentAgent(id) == address(0)) r.trackPlace(id);
    }

    function _fillCallWith(
        uint256 key,
        bytes32 id,
        uint8 element,
        uint16 seq,
        uint8 flags,
        uint64 cumSz,
        bytes32 placedBy
    ) internal view returns (bytes memory) {
        bytes memory b = _fill(element, seq, flags, cumSz, placedBy);
        return abi.encodeWithSelector(
            FillStreamReceiver.onFillVerdict.selector,
            id,
            b,
            _sigWith(key, VerdictLib.fillDigest(block.chainid, address(r), id, b))
        );
    }

    function _fillCall(
        bytes32 id,
        uint8 element,
        uint16 seq,
        uint8 flags,
        uint64 cumSz,
        bytes32 placedBy
    ) internal view returns (bytes memory) {
        return _fillCallWith(KEY, id, element, seq, flags, cumSz, placedBy);
    }

    function _verdictCallWith(
        uint256 key,
        bytes32 id,
        uint8 status,
        uint64 ht,
        uint128 filledSz
    ) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            FillStreamReceiver.onVerdict.selector,
            id,
            status,
            ht,
            filledSz,
            _sigWith(key, VerdictLib.digest(block.chainid, address(r), id, status, ht, filledSz))
        );
    }

    function _verdictCall(bytes32 id, uint8 status, uint128 filledSz) internal view returns (bytes memory) {
        uint64 ht = VerdictLib.carriesHeight(status) ? HEIGHT : 0;
        return _verdictCallWith(KEY, id, status, ht, filledSz);
    }

    function _batchCallWith(
        uint256 key,
        bytes32 id,
        uint8 status,
        uint8[] memory sts,
        uint128[] memory filled
    ) internal view returns (bytes memory) {
        uint256 n = sts.length;
        uint128[] memory keys = new uint128[](n);
        uint64[] memory oids = new uint64[](n);
        for (uint256 j = 0; j < n; j++) {
            keys[j] = EL1Write.batchCloid(id, uint32(j));
            oids[j] = uint64(100 + j);
        }
        bytes32 eh = VerdictLib.batchElementsHash(sts, keys, oids, filled);
        bytes memory sig =
            _sigWith(key, VerdictLib.batchDigest(block.chainid, address(r), id, status, HEIGHT, uint8(n), eh));
        return abi.encodeWithSelector(
            FillStreamReceiver.onBatchVerdict.selector, id, status, HEIGHT, sts, keys, oids, filled, sig
        );
    }

    function _batchCall(
        bytes32 id,
        uint8 status,
        uint8[] memory sts,
        uint128[] memory filled
    ) internal view returns (bytes memory) {
        return _batchCallWith(KEY, id, status, sts, filled);
    }

    function _call(
        bytes memory data
    ) internal {
        (bool ok, bytes memory ret) = address(r).call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function _fillTo(bytes32 id, uint8 element, uint16 seq, uint8 flags, uint64 cumSz, bytes32 placedBy) internal {
        _ensureTracked(placedBy);
        _call(_fillCall(id, element, seq, flags, cumSz, placedBy));
    }

    function _verdict(bytes32 id, uint8 status, uint128 filledSz) internal {
        _ensureTracked(id);
        _call(_verdictCall(id, status, filledSz));
    }

    function _batch(bytes32 id, uint8 status, uint8[] memory sts, uint128[] memory filled) internal {
        _ensureTracked(id);
        _call(_batchCall(id, status, sts, filled));
    }

    function _sts(uint8 a, uint8 b, uint8 c) internal pure returns (uint8[] memory s) {
        s = new uint8[](3);
        s[0] = a;
        s[1] = b;
        s[2] = c;
    }

    function _zeros(
        uint256 n
    ) internal pure returns (uint128[] memory) {
        return new uint128[](n);
    }

    function _one(
        uint8 e
    ) internal pure returns (uint8[] memory a) {
        a = new uint8[](1);
        a[0] = e;
    }

    function _oneStatus(
        uint8 st
    ) internal pure returns (uint8[] memory a) {
        a = new uint8[](1);
        a[0] = st;
    }

    function _batch39(
        uint8 resting
    ) internal pure returns (uint8[] memory sts, uint128[] memory f) {
        sts = new uint8[](39);
        f = new uint128[](39);
        for (uint256 j = 0; j < 39; j++) {
            sts[j] = j < resting ? VerdictLib.EL_RESTING : VerdictLib.EL_ERROR;
        }
    }

    function _expectRevert(bytes memory data, bytes4 selector) internal {
        (bool ok, bytes memory ret) = address(r).call(data);
        require(!ok, "expected a revert");
        require(ret.length >= 4 && bytes4(ret) == selector, "wrong revert");
    }

    // ---------------------------------------------------------------------------------------------
    // layout & upgrade slot preservation
    // ---------------------------------------------------------------------------------------------

    function test_storage_slot_is_the_erc7201_namespace() public pure {
        bytes32 want =
            keccak256(abi.encode(uint256(keccak256("elysium.storage.FillStream")) - 1)) & ~bytes32(uint256(0xff));
        require(L.STORAGE_SLOT == want, "erc7201 slot");
    }

    function test_storeAt_preserves_custom_slot_independently_of_defaultStore() public {
        bytes32 legacySlot =
            keccak256(abi.encode(uint256(keccak256("elysium.storage.FillStreamV2")) - 1)) & ~bytes32(uint256(0xff));
        bytes32 id = keccak256("upgrade");
        h.settleAt(legacySlot, id, VerdictLib.STATUS_ACCEPTED);
        require(h.intentAt(legacySlot, id).settlement == L.Settlement.Final, "legacy settled");
        require(h.intent(id).settlement == L.Settlement.None, "default store untouched");
    }

    /// A rung and an intent each sit in one slot: one read and one write per report or verdict.
    function test_rung_and_intent_state_are_one_slot_each() public {
        bytes32 id = keccak256("pack");
        bytes32 m = keccak256("m");
        _verdict(id, VerdictLib.STATUS_UNKNOWN, 0);
        r.trackModify(m, id, _one(0));
        vm.warp(1_800_000_000);
        _fillTo(id, 0, 1, VerdictLib.FILL_FINAL, 4, m);
        _fillTo(id, 0, 2, VerdictLib.FILL_TERMINAL, 5, id);

        bytes32 base = L.STORAGE_SLOT;
        bytes32 intentSlot = keccak256(abi.encode(id, uint256(base)));
        bytes32 inner = keccak256(abi.encode(id, uint256(base) + 1));
        bytes32 rungSlot = keccak256(abi.encode(uint256(0), inner));
        uint256 w = uint256(vm.load(address(r), rungSlot));
        require(vm.load(address(r), bytes32(uint256(rungSlot) + 1)) == bytes32(0), "rung is one slot");
        require(uint64(w) == 5, "position");
        require(uint128(w >> 64) == uint128(5) * PX, "cumQuote");
        require(uint40(w >> 192) == 1_800_000_000, "lastReportAt");
        require(uint8(w >> 232) == 1 && uint8(w >> 240) == 1 && uint8(w >> 248) == 1, "flags packed");

        uint256 iw = uint256(vm.load(address(r), intentSlot));
        require(vm.load(address(r), bytes32(uint256(intentSlot) + 1)) == bytes32(0), "intent is one slot");
        require(
            uint8(iw) == uint8(L.Settlement.ProvisionalUnknown) && uint8(iw >> 8) == VerdictLib.STATUS_UNKNOWN, "st"
        );
    }

    // ---------------------------------------------------------------------------------------------
    // Emit-time agent binding & placedBy for fills across rotation
    // ---------------------------------------------------------------------------------------------

    function test_rotation_verifies_verdicts_by_emit_agent_and_fills_by_placedBy() public {
        bytes32 id = keccak256("rot.place");
        bytes32 m = keccak256("rot.mod");

        // Emit place under KEY
        r.trackPlace(id);

        // Rotate to KEY2 and emit modify under KEY2
        r.setAgent(vm.addr(KEY2));
        r.trackModify(m, id, _one(0));

        // Place verdict signed by KEY2 reverts WrongSigner; signed by KEY succeeds
        _expectRevert(
            _verdictCallWith(KEY2, id, VerdictLib.STATUS_ACCEPTED, HEIGHT, 0), VerdictLib.WrongSigner.selector
        );
        _call(_verdictCallWith(KEY, id, VerdictLib.STATUS_ACCEPTED, HEIGHT, 0));

        // Modify verdict signed by KEY reverts WrongSigner; signed by KEY2 succeeds
        _expectRevert(_verdictCallWith(KEY, m, VerdictLib.STATUS_ACCEPTED, HEIGHT, 0), VerdictLib.WrongSigner.selector);
        _call(_verdictCallWith(KEY2, m, VerdictLib.STATUS_ACCEPTED, HEIGHT, 0));

        // Fill with placedBy == id must be signed by KEY (not KEY2)
        _expectRevert(_fillCallWith(KEY2, id, 0, 1, 0, 4, id), VerdictLib.WrongSigner.selector);
        _call(_fillCallWith(KEY, id, 0, 1, 0, 4, id));
        require(r.rung(id, 0).position == 4, "place fill applied under KEY");

        // Fill with placedBy == m must be signed by KEY2 (not KEY, even though intentId is id!)
        _expectRevert(_fillCallWith(KEY, id, 0, 2, VerdictLib.FILL_TERMINAL, 9, m), VerdictLib.WrongSigner.selector);
        _call(_fillCallWith(KEY2, id, 0, 2, VerdictLib.FILL_TERMINAL, 9, m));
        require(r.rung(id, 0).position == 9 && r.rung(id, 0).terminal && !r.rung(id, 0).needsReconcile, "mod fill");

        // Unrecorded intent or placedBy reverts AgentNotSet
        bytes32 unrecorded = keccak256("never.emitted");
        _expectRevert(
            _verdictCallWith(KEY2, unrecorded, VerdictLib.STATUS_ACCEPTED, HEIGHT, 0), VerdictLib.AgentNotSet.selector
        );
        _expectRevert(_fillCallWith(KEY2, id, 0, 3, 0, 10, unrecorded), VerdictLib.AgentNotSet.selector);
    }

    function test_onFill_direct_library_helper() public {
        bytes32 id = keccak256("direct.onFill");
        bytes memory b = _fill(0, 1, VerdictLib.FILL_FINAL, 7, id);
        bytes memory sig = _sigWith(KEY, VerdictLib.fillDigest(block.chainid, address(h), id, b));
        (VerdictLib.Fill memory got, uint8 reason) = h.onFill(vm.addr(KEY), id, b, sig);
        require(reason == 0 && got.cumSz == 7 && got.placedBy == id, "onFill decoded & applied");
    }

    // ---------------------------------------------------------------------------------------------
    // R1
    // ---------------------------------------------------------------------------------------------

    function test_R1_a_seq_is_taken_once_on_its_own_page() public {
        bytes32 id = keccak256("r1");
        _fillTo(id, 0, 1, 0, 1, id);
        _fillTo(id, 0, 256, 0, 2, id);
        _fillTo(id, 0, 511, 0, 3, id);
        _fillTo(id, 1, 65_535, 0, 4, id);
        require(r.fillSeen(id, 1) && r.fillSeen(id, 256) && r.fillSeen(id, 511) && r.fillSeen(id, 65_535), "seen");
        require(!r.fillSeen(id, 2) && !r.fillSeen(id, 257) && !r.fillSeen(keccak256("other"), 1), "only those");
        _expectRevert(_fillCall(id, 0, 256, 0, 9, id), L.FillAlreadySeen.selector);
        _expectRevert(_fillCall(id, 0, 65_535, 0, 9, id), L.FillAlreadySeen.selector);
    }

    function test_R1_an_ignored_report_is_still_seen() public {
        bytes32 id = keccak256("r1i");
        _verdict(id, VerdictLib.STATUS_REFUSED, 0);
        _fillTo(id, 0, 7, 0, 1, id);
        require(r.fillSeen(id, 7) && r.rung(id, 0).position == 0, "seen, not applied");
        _expectRevert(_fillCall(id, 0, 7, 0, 1, id), L.FillAlreadySeen.selector);
    }

    // ---------------------------------------------------------------------------------------------
    // R2
    // ---------------------------------------------------------------------------------------------

    function test_R2_position_is_the_max_of_the_verdict_and_every_cumSz() public {
        bytes32 id = keccak256("r2");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 3);
        require(r.rung(id, 0).position == 3, "verdict");
        _fillTo(id, 0, 1, 0, 2, id);
        require(r.rung(id, 0).position == 3, "a smaller cumSz does not lower it");
        _fillTo(id, 0, 3, 0, 7, id);
        _fillTo(id, 0, 2, 0, 5, id);
        L.Rung memory g = r.rung(id, 0);
        require(g.position == 7 && g.cumQuote == uint128(7) * PX, "out of order: max");
    }

    function test_R2_a_modify_verdict_filled_size_is_not_added() public {
        bytes32 id = keccak256("r2m");
        bytes32 m = keccak256("r2m.m");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        r.trackModify(m, id, _one(0));
        _fillTo(id, 0, 1, 0, 4, id);
        _verdict(m, VerdictLib.STATUS_ACCEPTED, 6);
        require(r.rung(id, 0).position == 4, "the modify's filled size is in cumSz, not added");
        require(r.intent(m).settlement == L.Settlement.Final, "the modify settled");
    }

    function test_R2_a_batch_filled_size_raises_its_element() public {
        bytes32 id = keccak256("r2b");
        uint128[] memory f = _zeros(3);
        f[1] = 8;
        _batch(id, VerdictLib.BATCH_ACCEPTED, _sts(1, 2, 1), f);
        require(r.rung(id, 1).position == 8 && r.rung(id, 0).position == 0 && r.rung(id, 2).position == 0, "e1");
    }

    // ---------------------------------------------------------------------------------------------
    // R3
    // ---------------------------------------------------------------------------------------------

    function test_R3_a_place_that_never_rested_ignores_its_stream() public {
        uint8[4] memory sts = [
            VerdictLib.STATUS_REJECTED,
            VerdictLib.STATUS_REFUSED,
            VerdictLib.STATUS_NOT_SUBMITTED,
            VerdictLib.STATUS_SHED
        ];
        for (uint256 i = 0; i < 4; i++) {
            bytes32 id = keccak256(abi.encode("r3", i));
            _verdict(id, sts[i], 0);
            vm.expectEmit(true, false, false, true);
            emit L.FillIgnored(id, 0, 1, L.IGNORED_NEVER_RESTED);
            _fillTo(id, 0, 1, 0, 5, id);
            require(r.rung(id, 0).position == 0, "ignored");
        }
    }

    function test_R3_a_batch_element_that_errored_is_ignored_and_the_rest_apply() public {
        bytes32 id = keccak256("r3b");
        _batch(
            id,
            VerdictLib.BATCH_PARTIAL,
            _sts(VerdictLib.EL_RESTING, VerdictLib.EL_ERROR, VerdictLib.EL_UNKNOWN),
            _zeros(3)
        );
        _fillTo(id, 0, 1, 0, 5, id);
        _fillTo(id, 1, 2, 0, 5, id);
        _fillTo(id, 2, 3, 0, 5, id);
        require(
            r.rung(id, 0).position == 5 && r.rung(id, 1).position == 0 && r.rung(id, 2).position == 5, "per element"
        );
    }

    function test_R3_reports_placed_by_a_scalar_modify_that_never_rested_are_ignored() public {
        bytes32 id = keccak256("r3m");
        bytes32 m = keccak256("r3m.m");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        r.trackModify(m, id, _one(0));
        _verdict(m, VerdictLib.STATUS_REJECTED, 0);
        vm.expectEmit(true, false, false, true);
        emit L.FillIgnored(id, 0, 1, L.IGNORED_MODIFY_NEVER_RESTED);
        _fillTo(id, 0, 1, 0, 5, m);
        _fillTo(id, 0, 2, 0, 3, id);
        require(r.rung(id, 0).position == 3, "the place's own reports still apply");
    }

    function test_R3_a_batch_modify_element_that_errored_ignores_that_rung_only() public {
        bytes32 id = keccak256("r3bm");
        bytes32 m = keccak256("r3bm.m");
        _batch(id, VerdictLib.BATCH_ACCEPTED, _sts(1, 1, 1), _zeros(3));
        uint8[] memory elems = new uint8[](2);
        elems[0] = 2;
        elems[1] = 0;
        r.trackModify(m, id, elems);
        uint8[] memory msts = new uint8[](2);
        msts[0] = VerdictLib.EL_ERROR;
        msts[1] = VerdictLib.EL_RESTING;
        _batch(m, VerdictLib.BATCH_PARTIAL, msts, _zeros(2));
        _fillTo(id, 2, 1, 0, 5, m);
        _fillTo(id, 0, 2, 0, 6, m);
        require(r.rung(id, 2).position == 0 && r.rung(id, 0).position == 6, "rung 2 ignored, rung 0 applied");
    }

    function test_R3_a_batch_modify_rejected_ignores_every_rung() public {
        bytes32 id = keccak256("r3br");
        bytes32 m = keccak256("r3br.m");
        _batch(id, VerdictLib.BATCH_ACCEPTED, _sts(1, 1, 1), _zeros(3));
        uint8[] memory elems = new uint8[](2);
        elems[0] = 0;
        elems[1] = 1;
        r.trackModify(m, id, elems);
        uint8[] memory msts = new uint8[](2);
        msts[0] = VerdictLib.EL_ERROR;
        msts[1] = VerdictLib.EL_TARGET_UNTOUCHED;
        _batch(m, VerdictLib.BATCH_REJECTED, msts, _zeros(2));
        _fillTo(id, 0, 1, 0, 5, m);
        _fillTo(id, 1, 2, 0, 5, m);
        require(r.rung(id, 0).position == 0 && r.rung(id, 1).position == 0, "ignored");
    }

    // ---------------------------------------------------------------------------------------------
    // R4
    // ---------------------------------------------------------------------------------------------

    function test_R4_terminal_ends_the_stream() public {
        bytes32 id = keccak256("r4t");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        _fillTo(id, 0, 1, VerdictLib.FILL_TERMINAL, 4, id);
        vm.expectEmit(true, false, false, true);
        emit L.FillIgnored(id, 0, 2, L.IGNORED_AFTER_TERMINAL);
        _fillTo(id, 0, 2, 0, 9, id);
        L.Rung memory g = r.rung(id, 0);
        require(g.terminal && g.position == 4 && !g.needsReconcile, "ended at 4, linked");
    }

    function test_R4_final_marks_the_head_filled_and_a_new_modify_clears_it() public {
        bytes32 id = keccak256("r4f");
        bytes32 m = keccak256("r4f.m");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        _fillTo(id, 0, 1, VerdictLib.FILL_FINAL, 4, id);
        require(r.rung(id, 0).headFilled && !r.rung(id, 0).terminal, "FINAL is not an ending");
        r.trackModify(m, id, _one(0));
        require(!r.rung(id, 0).headFilled, "a new head");

        // A delayed FILL_FINAL from stale placedBy = id must NOT flip headFilled on the new head m
        _fillTo(id, 0, 2, VerdictLib.FILL_FINAL, 5, id);
        require(!r.rung(id, 0).headFilled && r.rung(id, 0).position == 5, "stale FINAL does not mark new head filled");

        // FILL_FINAL from the active head m DOES mark headFilled
        _fillTo(id, 0, 3, VerdictLib.FILL_FINAL, 6, m);
        require(r.rung(id, 0).headFilled && r.rung(id, 0).position == 6, "head FINAL marks headFilled");
    }

    function test_R4_terminal_from_a_stale_head_is_unlinked_until_cleared() public {
        bytes32 id = keccak256("r4u");
        bytes32 m = keccak256("r4u.m");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        r.trackModify(m, id, _one(0));
        vm.expectEmit(true, false, false, true);
        emit L.StreamUnlinkedOnTerminal(id, 0, id, m);
        _fillTo(id, 0, 1, VerdictLib.FILL_TERMINAL, 4, id);
        require(r.rung(id, 0).needsReconcile && r.rung(id, 0).terminal, "the stream did not follow m");
        r.clearReconcile(id, 0);
        require(!r.rung(id, 0).needsReconcile && r.rung(id, 0).terminal, "cleared, still ended");
    }

    function test_R4_stopped_ends_stream_and_flags_reconcile_even_when_linked() public {
        bytes32 id = keccak256("r4s");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);

        // FILL_STOPPED (8) with placedBy == head: applies cumSz/cumQuote, ends the stream, and
        // unconditionally flags needsReconcile (order may still be open on HyperCore).
        vm.expectEmit(true, false, false, true);
        emit L.StreamStopped(id, 0, id);
        _fillTo(id, 0, 1, VerdictLib.FILL_STOPPED, 4, id);

        L.Rung memory g = r.rung(id, 0);
        require(g.terminal && g.needsReconcile && !g.headFilled && g.position == 4, "stopped: ended + needsReconcile");

        // Any subsequent report is ignored (stream ended as on TERMINAL)
        vm.expectEmit(true, false, false, true);
        emit L.FillIgnored(id, 0, 2, L.IGNORED_AFTER_TERMINAL);
        _fillTo(id, 0, 2, 0, 9, id);
        require(r.rung(id, 0).position == 4, "position frozen after stopped");

        // Reconciling clears needsReconcile while keeping the stream ended
        r.clearReconcile(id, 0);
        require(!r.rung(id, 0).needsReconcile && r.rung(id, 0).terminal, "cleared, still ended");
    }

    function test_R4_stopped_after_modify_flags_reconcile_and_does_not_mark_head_filled() public {
        bytes32 id = keccak256("r4sm");
        bytes32 m = keccak256("r4sm.m");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        r.trackModify(m, id, _one(0));

        vm.expectEmit(true, false, false, true);
        emit L.StreamStopped(id, 0, m);
        _fillTo(id, 0, 1, VerdictLib.FILL_STOPPED, 6, m);

        L.Rung memory g = r.rung(id, 0);
        require(g.terminal && g.needsReconcile && !g.headFilled && g.position == 6, "stopped on head modify");
    }

    function test_R4_stopped_on_never_rested_place_is_still_ignored() public {
        bytes32 id = keccak256("r4sn");
        _verdict(id, VerdictLib.STATUS_REJECTED, 0);

        vm.expectEmit(true, false, false, true);
        emit L.FillIgnored(id, 0, 1, L.IGNORED_NEVER_RESTED);
        _fillTo(id, 0, 1, VerdictLib.FILL_STOPPED, 4, id);

        L.Rung memory g = r.rung(id, 0);
        require(!g.terminal && !g.needsReconcile && g.position == 0, "R3 ignores stopped on never-rested");
        require(r.fillSeen(id, 1), "R1 still marks seq seen");
    }

    function test_R4_last_activity_feeds_the_timeout() public {
        bytes32 id = keccak256("r4a");
        require(r.lastActivity(id, 0) == 0, "nothing yet");
        vm.warp(1_000);
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        require(r.lastActivity(id, 0) == 1_000, "the verdict");
        vm.warp(2_000);
        _fillTo(id, 0, 1, 0, 1, id);
        require(r.lastActivity(id, 0) == 2_000 && r.lastActivity(id, 1) == 1_000, "the report, per element");
    }

    // ---------------------------------------------------------------------------------------------
    // Single-settlement rules & unfamiliar nonzero statuses
    // ---------------------------------------------------------------------------------------------

    function test_settlement_unknown_is_replaced_once_by_an_outcome() public {
        bytes32 a = keccak256("s.a");
        _verdict(a, VerdictLib.STATUS_UNKNOWN, 0);
        require(r.intent(a).settlement == L.Settlement.ProvisionalUnknown, "provisional");
        _verdict(a, VerdictLib.STATUS_ACCEPTED, 5);
        require(r.intent(a).settlement == L.Settlement.Final && r.rung(a, 0).position == 5, "replaced");
        _expectRevert(_verdictCall(a, VerdictLib.STATUS_REJECTED, 0), L.AlreadySettled.selector);

        bytes32 b = keccak256("s.b");
        _verdict(b, VerdictLib.STATUS_UNKNOWN, 0);
        _expectRevert(_verdictCall(b, VerdictLib.STATUS_UNKNOWN, 0), L.AlreadySettled.selector);
        _expectRevert(_verdictCall(b, VerdictLib.STATUS_REFUSED, 0), L.AlreadySettled.selector);
    }

    function test_settlement_a_second_verdict_reverts() public {
        bytes32 a = keccak256("s2.a");
        _verdict(a, VerdictLib.STATUS_ACCEPTED, 0);
        _expectRevert(_verdictCall(a, VerdictLib.STATUS_ACCEPTED, 0), L.AlreadySettled.selector);
        _expectRevert(_batchCall(a, VerdictLib.BATCH_ACCEPTED, _sts(1, 1, 1), _zeros(3)), L.AlreadySettled.selector);

        bytes32 b = keccak256("s2.b");
        _batch(b, VerdictLib.BATCH_ACCEPTED, _sts(1, 1, 1), _zeros(3));
        _expectRevert(_batchCall(b, VerdictLib.BATCH_ACCEPTED, _sts(1, 1, 1), _zeros(3)), L.AlreadySettled.selector);
        _expectRevert(_verdictCall(b, VerdictLib.STATUS_ACCEPTED, 0), L.AlreadySettled.selector);
    }

    function test_settlement_refuses_zero_and_verifies_unfamiliar_nonzero_before_treating_as_unknown() public {
        // Zero scalar status always reverts
        (bool ok0, bytes memory ret0) = address(h).call(abi.encodeCall(h.settle, (keccak256("x"), 0)));
        require(!ok0 && bytes4(ret0) == VerdictLib.UnknownStatus.selector, "0");

        // Zero batch status always reverts
        (bool okB0, bytes memory retB0) =
            address(h).call(abi.encodeCall(h.notePlaceBatch, (keccak256("xb"), 0, _oneStatus(1), _zeros(1))));
        require(!okB0 && bytes4(retB0) == VerdictLib.UnknownBatchStatus.selector, "batch 0");

        // Zero element status always reverts
        (bool okE0, bytes memory retE0) = address(h).call(
            abi.encodeCall(h.notePlaceBatch, (keccak256("xe"), VerdictLib.BATCH_ACCEPTED, _oneStatus(0), _zeros(1)))
        );
        require(!okE0 && bytes4(retE0) == VerdictLib.UnknownStatus.selector, "element 0");

        // Through receiver: unsigned/wrong-key unfamiliar nonzero scalar status (7) reverts WrongSigner
        bytes32 id = keccak256("unfamiliar.scalar");
        r.trackPlace(id);
        _expectRevert(_verdictCallWith(KEY2, id, 7, HEIGHT, 5), VerdictLib.WrongSigner.selector);
        require(r.intent(id).settlement == L.Settlement.None, "unverified 7 did not settle");

        // Validly signed unfamiliar nonzero scalar status (7) verifies over raw 7, then settles as ProvisionalUnknown
        _call(_verdictCallWith(KEY, id, 7, HEIGHT, 5));
        L.IntentState memory st = r.intent(id);
        require(st.settlement == L.Settlement.ProvisionalUnknown, "provisional");
        require(st.status == VerdictLib.STATUS_UNKNOWN && st.neverRested == 0, "treated as Unknown");
        require(r.rung(id, 0).position == 0, "unfamiliar status does not credit filledSz");

        // Stream remains open, and ProvisionalUnknown can be replaced once by Accepted
        _fillTo(id, 0, 1, 0, 4, id);
        require(r.rung(id, 0).position == 4, "stream open");
        _call(_verdictCall(id, VerdictLib.STATUS_ACCEPTED, 6));
        require(r.intent(id).settlement == L.Settlement.Final && r.rung(id, 0).position == 6, "replaced");

        // Unfamiliar nonzero batch status (3) on a modify: verifies first, normalizes to STATUS_UNKNOWN (never misread as Refused)
        bytes32 pb = keccak256("unfamiliar.batch.p");
        bytes32 mb = keccak256("unfamiliar.batch.m");
        _batch(pb, VerdictLib.BATCH_ACCEPTED, _oneStatus(VerdictLib.EL_RESTING), _zeros(1));
        r.trackModify(mb, pb, _one(0));
        _expectRevert(
            _batchCallWith(KEY2, mb, 3, _oneStatus(VerdictLib.EL_RESTING), _zeros(1)), VerdictLib.WrongSigner.selector
        );
        _call(_batchCallWith(KEY, mb, 3, _oneStatus(VerdictLib.EL_RESTING), _zeros(1)));
        require(r.intent(mb).status == VerdictLib.STATUS_UNKNOWN, "normalized batch status");
        _fillTo(pb, 0, 1, 0, 5, mb);
        require(r.rung(pb, 0).position == 5, "modify stream stayed open");
    }

    // ---------------------------------------------------------------------------------------------
    // The review's bugs (B1-B7), fixed
    // ---------------------------------------------------------------------------------------------

    /// B1, first half: a batch whose verdict arrives as a scalar `Unknown` keeps every element's
    /// stream open, element 0 or not, whether its reports land before the verdict or after.
    function test_B1_a_batch_scalar_unknown_keeps_every_element_open() public {
        bytes32 id = keccak256("b1u");
        _fillTo(id, 3, 1, VerdictLib.FILL_TERMINAL, 9, id);
        _verdict(id, VerdictLib.STATUS_UNKNOWN, 0);
        _fillTo(id, 5, 2, 0, 4, id);
        L.Rung memory g3 = r.rung(id, 3);
        require(g3.position == 9 && g3.terminal && !g3.needsReconcile, "element 3 applied");
        require(r.rung(id, 5).position == 4, "element 5 applied");
    }

    /// B1, second half: a batch whose verdict arrives as a scalar `Refused` (or `Shed`,
    /// `NotSubmitted`) never rested on any element, so every element's stream is ignored.
    function test_B1_a_batch_scalar_negative_ignores_every_element() public {
        bytes32 id = keccak256("b1n");
        _verdict(id, VerdictLib.STATUS_REFUSED, 0);
        _fillTo(id, 0, 1, 0, 9, id);
        _fillTo(id, 2, 2, 0, 9, id);
        _fillTo(id, 38, 3, VerdictLib.FILL_TERMINAL, 9, id);
        require(r.rung(id, 0).position == 0 && r.rung(id, 2).position == 0, "ignored");
        require(r.rung(id, 38).position == 0 && !r.rung(id, 38).terminal, "ignored to the last element");
    }

    /// B2: no verdict, or a verdict call that reverted, still leaves the fills credited.
    function test_B2_fills_count_without_a_verdict() public {
        bytes32 id = keccak256("b2");
        r.trackPlace(id);
        bytes memory bad = _verdictCall(id, VerdictLib.STATUS_ACCEPTED, 0);
        bad[bad.length - 40] = bad[bad.length - 40] ^ bytes1(0x01); // inside the signature
        (bool ok,) = address(r).call(bad);
        require(!ok, "the verdict call reverted");
        _fillTo(id, 0, 1, 0, 5, id);
        _fillTo(id, 0, 2, VerdictLib.FILL_TERMINAL, 9, id);
        L.Rung memory g = r.rung(id, 0);
        require(g.position == 9 && g.terminal, "credited");
        require(r.intent(id).settlement == L.Settlement.None, "no verdict recorded");
    }

    /// B3: an element status this library does not name (9) verifies by signature first, does not
    /// revert an honest batch verdict, and reads as `EL_UNKNOWN`: its stream stays open.
    function test_B3_an_unnamed_element_status_is_accepted() public {
        bytes32 id = keccak256("b3");
        uint8[] memory sts = new uint8[](2);
        sts[0] = VerdictLib.EL_RESTING;
        sts[1] = 9;
        r.trackPlace(id);
        _expectRevert(
            _batchCallWith(KEY2, id, VerdictLib.BATCH_ACCEPTED, sts, _zeros(2)), VerdictLib.WrongSigner.selector
        );
        _batch(id, VerdictLib.BATCH_ACCEPTED, sts, _zeros(2));
        _fillTo(id, 1, 1, 0, 5, id);
        require(r.rung(id, 1).position == 5 && r.intent(id).neverRested == 0, "open");
    }

    /// A place batch `Rejected` never rested, whatever its element statuses say: the enclave's
    /// place outcome is `Gone` for every element, as the modify path already reads it.
    function test_B3_a_rejected_place_batch_over_unnamed_statuses_ignores_every_element() public {
        bytes32 id = keccak256("b3r");
        uint8[] memory sts = new uint8[](2);
        sts[0] = 9;
        sts[1] = 9;
        _batch(id, VerdictLib.BATCH_REJECTED, sts, _zeros(2));
        vm.expectEmit(true, false, false, true);
        emit L.FillIgnored(id, 0, 1, L.IGNORED_NEVER_RESTED);
        _fillTo(id, 0, 1, 0, 5, id);
        require(r.rung(id, 0).position == 0, "ignored");
    }

    /// B4: a `TERMINAL` placed by modify M that lands before M's verdict is linked,
    /// because the head moved at M's emit; M's verdict leaves it so.
    function test_B4_terminal_before_its_modify_verdict_is_linked() public {
        bytes32 id = keccak256("b4");
        bytes32 m = keccak256("b4.m");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        r.trackModify(m, id, _one(0));
        _fillTo(id, 0, 1, VerdictLib.FILL_TERMINAL, 9, m);
        require(r.rung(id, 0).terminal && !r.rung(id, 0).needsReconcile, "linked before the verdict");
        _batch(m, VerdictLib.BATCH_ACCEPTED, _oneStatus(VerdictLib.EL_RESTING), _zeros(1));
        require(!r.rung(id, 0).needsReconcile && r.headOf(id, 0) == m, "and after");
    }

    /// B5: two pipelined modifies; M2's verdict lands, then M1's. The head stays M2, and M2's
    /// `TERMINAL` is linked.
    function test_B5_a_late_older_modify_verdict_does_not_move_the_head_back() public {
        bytes32 id = keccak256("b5");
        bytes32 m1 = keccak256("b5.m1");
        bytes32 m2 = keccak256("b5.m2");
        _verdict(id, VerdictLib.STATUS_ACCEPTED, 0);
        r.trackModify(m1, id, _one(0));
        r.trackModify(m2, id, _one(0));
        _verdict(m2, VerdictLib.STATUS_ACCEPTED, 0);
        _verdict(m1, VerdictLib.STATUS_ACCEPTED, 0);
        require(r.headOf(id, 0) == m2, "head is the latest emitted");
        _fillTo(id, 0, 1, VerdictLib.FILL_TERMINAL, 9, m2);
        require(!r.rung(id, 0).needsReconcile, "linked");
    }

    /// B5, in order: M1 and M2 emitted, then M1's verdict, then M2's.
    function test_B5_in_order_verdicts_after_a_pipelined_emit_keep_the_head() public {
        bytes32 id = keccak256("b5o");
        bytes32 m1 = keccak256("b5o.m1");
        bytes32 m2 = keccak256("b5o.m2");
        _batch(id, VerdictLib.BATCH_ACCEPTED, _sts(1, 1, 1), _zeros(3));
        r.trackModify(m1, id, _one(1));
        r.trackModify(m2, id, _one(1));
        _batch(m1, VerdictLib.BATCH_ACCEPTED, _oneStatus(VerdictLib.EL_RESTING), _zeros(1));
        require(r.headOf(id, 1) == m2, "still m2");
        _batch(m2, VerdictLib.BATCH_ACCEPTED, _oneStatus(VerdictLib.EL_RESTING), _zeros(1));
        _fillTo(id, 1, 1, VerdictLib.FILL_TERMINAL, 9, m2);
        require(!r.rung(id, 1).needsReconcile && r.rung(id, 1).terminal, "linked");
    }

    /// B6: `Unknown` then `Rejected` stops later reports and keeps what was credited, the
    /// reconcile flag included.
    function test_B6_unknown_then_rejected_keeps_credited_fills() public {
        bytes32 id = keccak256("b6");
        _verdict(id, VerdictLib.STATUS_UNKNOWN, 0);
        r.trackModify(keccak256("b6.m"), id, _one(0));
        _fillTo(id, 0, 1, VerdictLib.FILL_TERMINAL, 9, id);
        _fillTo(id, 1, 2, 0, 4, id);
        _verdict(id, VerdictLib.STATUS_REJECTED, 0);
        L.Rung memory g = r.rung(id, 0);
        require(g.position == 9 && g.terminal && g.needsReconcile, "element 0 kept");
        require(r.rung(id, 1).position == 4, "element 1 kept");
        _fillTo(id, 1, 3, 0, 8, id);
        require(r.rung(id, 1).position == 4, "later reports ignored");
    }

    /// B7: an element outside the batch range is refused wherever the caller supplies one.
    function test_B7_element_bounds_are_checked() public {
        bytes32 id = keccak256("b7");
        r.trackPlace(id);
        (bool ok, bytes memory ret) = address(r).call(abi.encodeCall(r.trackModify, (keccak256("b7.m"), id, _one(39))));
        require(!ok && bytes4(ret) == L.ElementOutOfRange.selector, "trackModify");

        bytes32[] memory places = new bytes32[](1);
        places[0] = id;
        (ok, ret) = address(h).call(
            abi.encodeCall(
                h.noteModifyBatch, (keccak256("b7.m2"), 1, _oneStatus(VerdictLib.EL_ERROR), places, _one(64))
            )
        );
        require(!ok && bytes4(ret) == L.ElementOutOfRange.selector, "noteModifyBatch");

        (ok, ret) = address(h).call(abi.encodeCall(h.expectModify, (id, 39, keccak256("b7.m3"))));
        require(!ok && bytes4(ret) == L.ElementOutOfRange.selector, "expectModify");

        _expectRevert(_fillCall(id, 39, 1, 0, 1, id), L.ElementOutOfRange.selector);
    }

    // ---------------------------------------------------------------------------------------------
    // Gas
    // ---------------------------------------------------------------------------------------------

    event log_named_uint(string key, uint256 val);

    function _m(
        bytes memory data
    ) internal returns (uint256 used) {
        FillStreamGasMeter meter = new FillStreamGasMeter();
        used = meter.measure(address(r), 5_000_000, data);
    }

    function _warm() internal {
        _verdict(keccak256("warm"), VerdictLib.STATUS_ACCEPTED, 0);
    }

    function test_gas_39_element_place_verdicts() public {
        _warm();
        bytes32 gp = keccak256("g.p");
        bytes32 gr = keccak256("g.r");
        r.trackPlace(gp);
        r.trackPlace(gr);
        (uint8[] memory sts, uint128[] memory f) = _batch39(20);
        uint256 partial_ = _m(_batchCall(gp, VerdictLib.BATCH_PARTIAL, sts, f));
        (sts, f) = _batch39(39);
        uint256 resting = _m(_batchCall(gr, VerdictLib.BATCH_ACCEPTED, sts, f));
        emit log_named_uint("39-element place verdict, Partial 20/19", partial_);
        emit log_named_uint("39-element place verdict, all resting", resting);
        require(partial_ < 110_000 && resting < 110_000, "about 100k");
        require(r.intent(gp).neverRested == ((uint64(1) << 39) - 1) ^ ((uint64(1) << 20) - 1), "mask");
    }

    function test_gas_scalar_verdict_and_fills() public {
        _warm();
        bytes32 id = keccak256("g.s");
        bytes32 m = keccak256("g.s.m");
        r.trackPlace(id);
        uint256 verdict = _m(_verdictCall(id, VerdictLib.STATUS_ACCEPTED, 3));
        uint256 first = _m(_fillCall(id, 0, 1, 0, 5, id));
        uint256 second = _m(_fillCall(id, 0, 2, 0, 7, id));
        r.trackModify(m, id, _one(0));
        uint256 byModify = _m(_fillCall(id, 0, 3, 0, 8, m));
        uint256 terminal = _m(_fillCall(id, 0, 4, VerdictLib.FILL_TERMINAL, 9, m));
        uint256 ignored = _m(_fillCall(id, 0, 5, 0, 10, m));
        emit log_named_uint("scalar place verdict, Accepted with a filled size", verdict);
        emit log_named_uint("first fill of a stream", first);
        emit log_named_uint("later fill", second);
        emit log_named_uint("fill placed by a modify", byModify);
        emit log_named_uint("TERMINAL fill placed by the latest modify", terminal);
        emit log_named_uint("fill ignored after TERMINAL", ignored);
        require(first < 60_000 && second < 40_000 && byModify < 45_000 && terminal < 45_000, "fill gas");
        require(verdict < 60_000, "verdict gas");
    }

    function test_gas_modify_batch_and_track() public {
        _warm();
        bytes32 id = keccak256("g.m");
        (uint8[] memory sts, uint128[] memory f) = _batch39(39);
        _batch(id, VerdictLib.BATCH_ACCEPTED, sts, f);
        uint8[] memory elems = new uint8[](39);
        for (uint256 j = 0; j < 39; j++) {
            elems[j] = uint8(j);
        }
        bytes32 m = keccak256("g.m.m");
        uint256 g = gasleft();
        r.trackModify(m, id, elems);
        uint256 track = g - gasleft();
        (sts, f) = _batch39(20);
        uint256 verdict = _m(_batchCall(m, VerdictLib.BATCH_PARTIAL, sts, f));
        emit log_named_uint("trackModify, 39 rungs (the emit side)", track);
        emit log_named_uint("39-element modify verdict, Partial 20/19", verdict);
    }

    function _mkFill(
        uint8 element,
        uint16 seq,
        uint8 flags,
        uint64 cumSz,
        bytes32 placedBy
    ) internal pure returns (VerdictLib.Fill memory f) {
        f.element = element;
        f.seq = seq;
        f.flags = flags;
        f.cumSz = cumSz;
        f.cumQuote = uint128(cumSz) * PX;
        f.placedBy = placedBy;
    }

    function test_auditFixes_coupledCumQuoteStaleIgnoreTerminalBeforeFinalAndBatchGuards() public {
        // M-16 & M-19: out-of-order fills couple position+cumQuote and return IGNORED_STALE when superseded
        {
            bytes32 id = keccak256("audit.m16");
            h.notePlace(id, VerdictLib.STATUS_ACCEPTED, 0);

            VerdictLib.Fill memory f2 = _mkFill(0, 2, 0, 10, id);
            f2.cumQuote = 10_000;
            require(h.applyFill(id, f2) == 0, "seq2 accepted");
            require(h.rung(id, 0).position == 10 && h.rung(id, 0).cumQuote == 10_000, "seq2 state");

            VerdictLib.Fill memory f1 = _mkFill(0, 1, 0, 5, id);
            f1.cumQuote = 99_999;
            vm.expectEmit(true, false, false, true);
            emit L.FillIgnored(id, 0, 1, L.IGNORED_STALE);
            require(h.applyFill(id, f1) == L.IGNORED_STALE, "seq1 stale");
            require(h.rung(id, 0).position == 10 && h.rung(id, 0).cumQuote == 10_000, "seq1 no corrupt");

            // Place verdict raising position clears stale cumQuote until matching fill repopulates it
            bytes32 id2 = keccak256("audit.m16.raise");
            VerdictLib.Fill memory fEarly = _mkFill(0, 1, 0, 4, id2);
            fEarly.cumQuote = 4_000;
            require(h.applyFill(id2, fEarly) == 0, "early accepted");
            h.notePlace(id2, VerdictLib.STATUS_ACCEPTED, 8);
            require(h.rung(id2, 0).position == 8 && h.rung(id2, 0).cumQuote == 0, "raise clears stale quote");
            VerdictLib.Fill memory fMatch = _mkFill(0, 2, 0, 8, id2);
            fMatch.cumQuote = 8_000;
            require(h.applyFill(id2, fMatch) == 0, "match accepted");
            require(h.rung(id2, 0).cumQuote == 8_000, "match repopulates quote");
        }

        // M-19: TERMINAL arriving before FINAL still preserves headFilled when head FINAL arrives late
        {
            bytes32 id = keccak256("audit.m19.tbf");
            h.notePlace(id, VerdictLib.STATUS_ACCEPTED, 0);
            require(h.applyFill(id, _mkFill(0, 2, VerdictLib.FILL_TERMINAL, 10, id)) == 0, "term accepted");
            require(h.rung(id, 0).terminal && !h.rung(id, 0).headFilled, "term only");

            vm.expectEmit(true, false, false, true);
            emit L.FillIgnored(id, 0, 1, L.IGNORED_AFTER_TERMINAL);
            require(
                h.applyFill(id, _mkFill(0, 1, VerdictLib.FILL_FINAL, 10, id)) == L.IGNORED_AFTER_TERMINAL,
                "late final ignored"
            );
            require(h.rung(id, 0).headFilled && h.rung(id, 0).terminal, "headFilled preserved");
        }

        // M-17: expectModify rejects bytes32(0) and does not wipe headFilled or move head on a terminal rung
        {
            bytes32 id = keccak256("audit.m17");
            (bool ok, bytes memory ret) = address(h).call(abi.encodeCall(h.expectModify, (id, 0, bytes32(0))));
            require(!ok && bytes4(ret) == L.ZeroModifyId.selector, "zero modifyId reverts");

            h.notePlace(id, VerdictLib.STATUS_ACCEPTED, 0);
            h.applyFill(id, _mkFill(0, 1, VerdictLib.FILL_FINAL | VerdictLib.FILL_TERMINAL, 10, id));
            require(h.rung(id, 0).terminal && h.rung(id, 0).headFilled, "terminal filled");

            h.expectModify(id, 0, keccak256("audit.m17.lateMod"));
            require(h.rung(id, 0).headFilled && h.head(id, 0) == id, "terminal rung untouched");
        }

        // M-18: same-rung multi-element batch modify (1 error + 1 resting) keeps rung open
        {
            bytes32 id = keccak256("audit.m18.multi");
            bytes32 modId = keccak256("audit.m18.mod");
            bytes32[] memory places = new bytes32[](2);
            places[0] = id;
            places[1] = id;
            uint8[] memory elems = new uint8[](2);
            elems[0] = 0;
            elems[1] = 0;
            uint8[] memory sts = new uint8[](2);
            sts[0] = VerdictLib.EL_ERROR;
            sts[1] = VerdictLib.EL_RESTING;
            h.noteModifyBatch(modId, VerdictLib.BATCH_PARTIAL, sts, places, elems);
            require(h.applyFill(id, _mkFill(0, 1, 0, 5, modId)) == 0, "resting sibling keeps rung open");
            require(h.rung(id, 0).position == 5, "position credited");
        }

        // L-13: notePlaceBatch does not credit filledSzs on BATCH_REJECTED or EL_ERROR elements
        {
            bytes32 idRej = keccak256("audit.l13.rej");
            uint8[] memory sts = new uint8[](2);
            sts[0] = VerdictLib.EL_FILLED;
            sts[1] = VerdictLib.EL_ERROR;
            uint128[] memory fsz = new uint128[](2);
            fsz[0] = 50;
            fsz[1] = 75;
            h.notePlaceBatch(idRej, VerdictLib.BATCH_REJECTED, sts, fsz);
            require(h.rung(idRej, 0).position == 0 && h.rung(idRej, 1).position == 0, "rejected credits nothing");

            bytes32 idPart = keccak256("audit.l13.part");
            h.notePlaceBatch(idPart, VerdictLib.BATCH_PARTIAL, sts, fsz);
            require(h.rung(idPart, 0).position == 50 && h.rung(idPart, 1).position == 0, "error credits nothing");
        }
    }
}
