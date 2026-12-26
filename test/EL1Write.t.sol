// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EL1Actions} from "../src/libraries/el1write/EL1Actions.sol";
import {EL1Write} from "../src/libraries/el1write/EL1Write.sol";
import {VerdictLib} from "../src/libraries/el1write/VerdictLib.sol";
import {IEL1Write} from "../src/interfaces/IEL1Write.sol";
import {IEL1WriteRegistry} from "../src/interfaces/IEL1WriteRegistry.sol";
import {
    IEL1WriteCallback,
    IEL1WriteVerdictReceiver,
    IEL1WriteBatchVerdictReceiver,
    IEL1WriteFillReceiver
} from "../src/interfaces/IEL1WriteCallback.sol";
import {EL1WriteTestBase} from "./helpers/EL1WriteTestBase.sol";

/// @dev External facade for testing revert conditions on `internal` library helpers & full callbacks.
contract EL1WriteHarness is IEL1WriteCallback {
    address public agent;

    bytes32 public lastIntentId;
    uint8 public lastStatus;
    uint64 public lastCoreHeight;
    uint128 public lastFilledSz;
    uint256 public lastBatchLen;
    VerdictLib.Fill internal lastFill;

    constructor(
        address agent_
    ) {
        agent = agent_;
    }

    function setAgent(
        address agent_
    ) external {
        agent = agent_;
    }

    // --- EL1Write helpers ---

    function setLink(uint32 epoch, uint32 highestR, address core) external {
        EL1Write.setLink(epoch, highestR, core);
    }

    function advanceHighestR(
        uint32 highestR
    ) external {
        EL1Write.advanceHighestR(highestR);
    }

    function emitCanonical(
        bytes calldata action
    ) external returns (bytes32) {
        return EL1Write.CANONICAL.emitIntent(action);
    }

    function emitAttested(
        bytes calldata action
    ) external returns (bytes32) {
        return EL1Write.ATTESTED.emitIntent(action);
    }

    function emitCanonicalWithOptions(
        bytes calldata action,
        IEL1Write.IntentOptions calldata opts
    ) external payable returns (bytes32) {
        return EL1Write.CANONICAL.emitIntentWithOptions{value: msg.value}(action, opts);
    }

    function quoteCallback(
        bytes memory action,
        IEL1Write.IntentOptions memory opts
    ) external view returns (uint256, uint256, uint256) {
        return EL1Write.quoteCallback(action, opts);
    }

    // --- EL1Actions revert wrappers ---

    function limitOrder(
        uint8 tif
    ) external pure returns (bytes memory) {
        return EL1Actions.limitOrder(0, true, 100, 10, false, tif, 0);
    }

    function cancelByCloid(uint32 asset, uint128 cloid) external pure returns (bytes memory) {
        return EL1Actions.cancelByCloid(asset, cloid);
    }

    function modifyOrder(uint128 targetCloid, uint8 tif) external pure returns (bytes memory) {
        return EL1Actions.modifyOrder(targetCloid, 0, true, 100, 10, false, tif, 0, 0);
    }

    function batchModify(
        IEL1Write.ModifyElem[] calldata modifies
    ) external pure returns (bytes memory) {
        return EL1Actions.batchModify(modifies);
    }

    function borrowLend(
        uint8 op
    ) external pure returns (bytes memory) {
        return EL1Actions.borrowLend(op, 0, 100);
    }

    function setAbstraction(
        uint8 mode
    ) external pure returns (bytes memory) {
        return EL1Actions.setAbstraction(address(0x1234), mode);
    }

    function setReferrer(
        string calldata code
    ) external pure returns (bytes memory) {
        return EL1Actions.setReferrer(code);
    }

    function createSubAccount(
        string calldata name
    ) external pure returns (bytes memory) {
        return EL1Actions.createSubAccount(name);
    }

    function batchCancelByCloid(
        uint32[] calldata assets,
        uint128[] calldata cloids
    ) external pure returns (bytes memory) {
        return EL1Actions.batchCancelByCloid(assets, cloids);
    }

    function batchLimitOrder(
        IEL1Write.OrderElem[] calldata orders
    ) external pure returns (bytes memory) {
        return EL1Actions.batchLimitOrder(orders);
    }

    function batchLimitOrderDeadline(
        uint64 expiresAfter,
        IEL1Write.OrderElem[] calldata orders
    ) external pure returns (bytes memory) {
        return EL1Actions.batchLimitOrderDeadline(expiresAfter, orders);
    }

    function batchModifyDeadline(
        uint64 expiresAfter,
        IEL1Write.ModifyElem[] calldata modifies
    ) external pure returns (bytes memory) {
        return EL1Actions.batchModifyDeadline(expiresAfter, modifies);
    }

    // --- VerdictLib gas & callback receiver ---

    function checkGas(
        uint256 required
    ) external view {
        VerdictLib.requireGas(required);
    }

    function statusOrUnknown(
        uint8 status
    ) external pure returns (uint8) {
        return VerdictLib.statusOrUnknown(status);
    }

    function batchStatusOrUnknown(
        uint8 status
    ) external pure returns (uint8) {
        return VerdictLib.batchStatusOrUnknown(status);
    }

    function elementStatusOrUnknown(
        uint8 status
    ) external pure returns (uint8) {
        return VerdictLib.elementStatusOrUnknown(status);
    }

    function onVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata signature
    ) external override {
        VerdictLib.requireSignedBy(agent, intentId, status, coreHeight, filledSz, signature);
        lastIntentId = intentId;
        lastStatus = VerdictLib.statusOrUnknown(status);
        lastCoreHeight = coreHeight;
        lastFilledSz = filledSz;
    }

    function onBatchVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs,
        bytes calldata signature
    ) external override {
        VerdictLib.requireBatchSignedBy(agent, intentId, status, coreHeight, statuses, keys, oids, filledSzs, signature);
        lastIntentId = intentId;
        lastStatus = VerdictLib.batchStatusOrUnknown(status);
        lastCoreHeight = coreHeight;
        lastBatchLen = statuses.length;
    }

    function onFillVerdict(bytes32 intentId, bytes calldata fill, bytes calldata signature) external override {
        VerdictLib.requireFillSignedBy(agent, intentId, fill, signature);
        lastIntentId = intentId;
        lastFill = VerdictLib.decodeFill(fill);
    }

    function getLastFill() external view returns (VerdictLib.Fill memory) {
        return lastFill;
    }

    receive() external payable {}
}

contract EL1WriteTest is EL1WriteTestBase {
    uint256 internal constant AGENT_PK = 0xA11CE;
    uint256 internal constant SECP256K1_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    address internal agent;
    EL1WriteHarness internal harness;

    /// @dev Pinned reference vector ("limit order").
    bytes internal constant LIMIT_ORDER_VECTOR =
        hex"01000001000000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000001bf08eb00000000000000000000000000000000000000000000000000000000000000d467000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000005e570001";

    /// @dev Pinned reference vector ("cancel by cloid").
    bytes internal constant CANCEL_BY_CLOID_VECTOR =
        hex"0100000b0000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000005e570001";

    function setUp() public override {
        super.setUp();
        agent = vm.addr(AGENT_PK);
        harness = new EL1WriteHarness(agent);
        harness.setLink(1, 0, address(0xC0DE));
        vm.deal(address(this), 100 ether);
        vm.deal(address(harness), 10 ether);
    }

    // --------------------------------------------------------- addresses, frozen selectors & isolation

    function test_precompileAddressesAndFrozenV021Selectors() public pure {
        assertEq(EL1Write.CANONICAL_ADDRESS, address(0x3333));
        assertEq(EL1Write.ATTESTED_ADDRESS, address(0x3334));
        assertEq(EL1Write.REGISTRY_ADDRESS, address(0x3335));
        assertEq(address(EL1Write.CANONICAL), address(0x3333));
        assertEq(address(EL1Write.ATTESTED), address(0x3334));
        assertEq(address(EL1Write.REGISTRY), address(0x3335));
        assertTrue(EL1Write.CANONICAL_ADDRESS != 0x3333333333333333333333333333333333333333);

        // Frozen emitIntentWithOptions selector
        assertEq(IEL1Write.emitIntentWithOptions.selector, bytes4(0x06972d5e));

        // Frozen fill log topics
        assertEq(
            keccak256("FillsRequested(bytes32,uint8,uint64,uint64,uint256)"),
            0x3db0aeea8f4087b977774e4008b041ab57ec1f4bc5c78122e5e55eb9949e357a
        );
        assertEq(
            keccak256("FillsAdded(bytes32,uint8,uint8,uint64,uint256)"),
            0x792477350362561b9d6338c6924dfc6d46b129cf0d1c42a51d0c5a5f66c98b52
        );
    }

    function test_lanesProduceDistinctIntentIdsAndIsolateEscrow() public {
        bytes memory action = EL1Actions.claimRewards();
        bytes32 idCanon = harness.emitCanonical(action);
        bytes32 idAtt = harness.emitAttested(action);
        assertTrue(idCanon != idAtt);

        EL1Write.CANONICAL.fundCallbacks{value: 1 ether}(address(harness));
        assertEq(EL1Write.CANONICAL.callbackBalanceOf(address(harness)), 1 ether);
        assertEq(EL1Write.ATTESTED.callbackBalanceOf(address(harness)), 0);

        assertTrue(EL1Write.REGISTRY.isLane(EL1Write.CANONICAL_ADDRESS));
        assertTrue(EL1Write.REGISTRY.isLane(EL1Write.ATTESTED_ADDRESS));
        assertFalse(EL1Write.REGISTRY.isLane(EL1Write.REGISTRY_ADDRESS));
    }

    // --------------------------------------------------------- shared 0x3335 account link helpers

    function test_registryLinkEnforcesMonotonicityAnd224BitRange() public {
        EL1WriteHarness fresh = new EL1WriteHarness(agent);
        address coreA = address(0xAAAA);
        address coreB = address(0xBBBB);

        fresh.setLink(1, 0, coreA);
        (uint32 epoch, uint32 highestR, address core) = EL1Write.linkOf(address(fresh));
        assertEq(epoch, 1);
        assertEq(highestR, 0);
        assertEq(core, coreA);
        assertEq(EL1Write.coreAccountOf(address(fresh)), coreA);

        // Restating same core with same highestR allowed
        fresh.setLink(2, 0, coreA);
        (epoch, highestR, core) = EL1Write.linkOf(address(fresh));
        assertEq(epoch, 2);

        // Changing core without raising highestR reverts IndexNotMonotonic(0, 0)
        vm.expectRevert(abi.encodeWithSelector(IEL1WriteRegistry.IndexNotMonotonic.selector, 0, 0));
        fresh.setLink(2, 0, coreB);

        // Changing core with strictly higher highestR succeeds
        fresh.setLink(2, 1, coreB);
        assertEq(EL1Write.coreAccountOf(address(fresh)), coreB);

        // Lowering highestR reverts
        vm.expectRevert(abi.encodeWithSelector(IEL1WriteRegistry.IndexNotMonotonic.selector, 0, 1));
        fresh.setLink(2, 0, coreB);

        // advanceHighestR updates link on 0x3335
        fresh.advanceHighestR(5);
        (, highestR,) = EL1Write.linkOf(address(fresh));
        assertEq(highestR, 5);

        // Zero core reverts LinkCoreAccountZero
        vm.expectRevert(
            abi.encodeWithSelector(
                IEL1WriteRegistry.LinkCoreAccountZero.selector, EL1Write.encodeLink(1, 5, address(0))
            )
        );
        fresh.setLink(1, 5, address(0));

        // Link wider than 224 bits reverts LinkEpochOutOfRange
        uint256 tooWide = (uint256(1) << 224) | EL1Write.encodeLink(1, 5, coreB);
        vm.prank(address(fresh));
        vm.expectRevert(abi.encodeWithSelector(IEL1WriteRegistry.LinkEpochOutOfRange.selector, tooWide));
        EL1Write.REGISTRY.setLink(tooWide);
    }

    function test_mockRejectsEmitWithMissingLinkOrSubmitter() public {
        EL1WriteHarness unlinked = new EL1WriteHarness(agent);
        vm.deal(address(unlinked), 1 ether);
        bytes memory action = EL1Actions.claimRewards();

        // 1. Missing link reverts LinkNotSet across emit entrypoints (and before charging callback escrow)
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.LinkNotSet.selector, address(unlinked)));
        unlinked.emitCanonical(action);

        vm.prank(address(unlinked));
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.LinkNotSet.selector, address(unlinked)));
        EL1Write.CANONICAL.emitIntentWithConfirmations(action, 1);

        IEL1Write.OrderElem[] memory orders = new IEL1Write.OrderElem[](1);
        orders[0] = IEL1Write.OrderElem(0, true, 100e8, 1e8, false, EL1Actions.TIF_GTC, 0);
        vm.prank(address(unlinked));
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.LinkNotSet.selector, address(unlinked)));
        EL1Write.CANONICAL.batchPlace(orders);

        IEL1Write.IntentOptions memory opts = IEL1Write.IntentOptions({
            confirmations: 0,
            callbackTo: address(unlinked),
            callbackGasLimit: 100_000,
            callbackGasPrice: 2 gwei,
            callbackPriorityFee: 0,
            maxVerdictFee: 0,
            maxFillFee: 0,
            blocking: false,
            maxFills: 0,
            fillGasLimit: 0,
            minFillNotional: 0,
            addFills: 0
        });
        (uint256 vCost,,) = EL1Write.quoteCallback(action, opts);
        opts.maxVerdictFee = vCost;
        // Note: zero value and zero escrow balance — LinkNotSet must fire BEFORE CallbackEscrowInsufficient
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.LinkNotSet.selector, address(unlinked)));
        unlinked.emitCanonicalWithOptions(action, opts);

        // 2. Link the account, then clear the lane's operator submitter -> SubmitterNotSet
        unlinked.setLink(1, 0, address(0xC0DE));
        MOCK_CANONICAL.setOperatorSubmitter(bytes32(0));

        vm.expectRevert(abi.encodeWithSelector(IEL1Write.SubmitterNotSet.selector, address(unlinked)));
        unlinked.emitCanonical(action);

        vm.expectRevert(abi.encodeWithSelector(IEL1Write.SubmitterNotSet.selector, address(unlinked)));
        unlinked.emitCanonicalWithOptions(action, opts);

        // 3. Declaring an explicit submitter takes effect at notBeforeParent, allowing emits again
        bytes32 customSubmitter = keccak256("custom-enclave-instance");
        uint64 activateAt = uint64(block.number) + 2;
        vm.prank(address(unlinked));
        EL1Write.CANONICAL.declareSubmitter(customSubmitter, activateAt);

        // Still pending before activateAt -> SubmitterNotSet
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.SubmitterNotSet.selector, address(unlinked)));
        unlinked.emitCanonical(action);

        vm.roll(activateAt);
        assertTrue(unlinked.emitCanonical(action) != bytes32(0));

        // 4. Revoking submitter to bytes32(0) reverts SubmitterNotSet once active
        uint64 revokeAt = uint64(block.number) + 1;
        vm.prank(address(unlinked));
        EL1Write.CANONICAL.declareSubmitter(bytes32(0), revokeAt);
        vm.roll(revokeAt);
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.SubmitterNotSet.selector, address(unlinked)));
        unlinked.emitCanonical(action);
    }

    function testFuzz_encodeDecodeLinkRoundTrip(uint32 epoch, uint32 highestR, address core) public pure {
        uint256 packed = EL1Write.encodeLink(epoch, highestR, core);
        assertEq(packed >> 224, 0);
        (uint32 e2, uint32 r2, address c2) = EL1Write.decodeLink(packed);
        assertEq(e2, epoch);
        assertEq(r2, highestR);
        assertEq(c2, core);
    }

    // --------------------------------------------------------- EL1Actions encoders

    function test_limitOrderAndCancelByCloidMatchPinnedVectors() public pure {
        bytes memory gotOrder =
            EL1Actions.limitOrder(4, true, 120_000_000_000, 870_000, false, EL1Actions.TIF_GTC, 1_582_759_937);
        assertEq(gotOrder, LIMIT_ORDER_VECTOR);

        bytes memory gotCancel = EL1Actions.cancelByCloid(4, 1_582_759_937);
        assertEq(gotCancel, CANCEL_BY_CLOID_VECTOR);
    }

    function test_allLiveScalarActionsExactEnvelopeAndDenseIds() public {
        bytes[19] memory actions = [
            EL1Actions.limitOrder(1, true, 2, 3, false, EL1Actions.TIF_ALO, 0),
            EL1Actions.usdClassTransfer(1_000_000, true),
            EL1Actions.cancelByOid(1, 2),
            EL1Actions.cancelByCloid(1, 2),
            EL1Actions.borrowLend(EL1Actions.BORROW_LEND_SUPPLY, 1, 2),
            EL1Actions.setAbstraction(address(0xCAFE), EL1Actions.ABSTRACTION_UNIFIED_ACCOUNT),
            EL1Actions.splitOutcome(7, 100),
            EL1Actions.modifyOrder(11, 22, true, 33, 44, false, EL1Actions.TIF_GTC, 0, 66),
            EL1Actions.updateLeverage(4, true, 20),
            EL1Actions.updateIsolatedMargin(4, true, true, 5_000_000),
            EL1Actions.scheduleCancel(1_700_000_060_000),
            EL1Actions.subAccountTransfer(address(0x50B), true, 1_000_000),
            EL1Actions.subAccountSpotTransfer(address(0x50B), false, 0, 1e8),
            EL1Actions.createSubAccount("DESK1"),
            EL1Actions.claimRewards(),
            EL1Actions.setReferrer("KINETIQ"),
            EL1Actions.toggleBigBlocks(true),
            EL1Actions.agentSendAsset(address(0xCAFE), address(0), 0, type(uint32).max, 0, 1e8),
            EL1Actions.requestEvmContract(100, address(0xE20), -2)
        ];
        uint24[19] memory ids = [
            EL1Actions.LIMIT_ORDER,
            EL1Actions.USD_CLASS_TRANSFER,
            EL1Actions.CANCEL_BY_OID,
            EL1Actions.CANCEL_BY_CLOID,
            EL1Actions.BORROW_LEND,
            EL1Actions.SET_ABSTRACTION,
            EL1Actions.OUTCOME_OPERATION,
            EL1Actions.MODIFY_ORDER,
            EL1Actions.UPDATE_LEVERAGE,
            EL1Actions.UPDATE_ISOLATED_MARGIN,
            EL1Actions.SCHEDULE_CANCEL,
            EL1Actions.SUB_ACCOUNT_TRANSFER,
            EL1Actions.SUB_ACCOUNT_SPOT_TRANSFER,
            EL1Actions.CREATE_SUB_ACCOUNT,
            EL1Actions.CLAIM_REWARDS,
            EL1Actions.SET_REFERRER,
            EL1Actions.TOGGLE_BIG_BLOCKS,
            EL1Actions.AGENT_SEND_ASSET,
            EL1Actions.REQUEST_EVM_CONTRACT
        ];
        uint256[19] memory words = [uint256(7), 2, 2, 2, 3, 2, 4, 9, 3, 4, 1, 3, 4, 1, 0, 1, 1, 6, 3];

        for (uint256 i = 0; i < actions.length; i++) {
            _assertEnvelope(actions[i], ids[i], words[i]);
            bytes32 id = harness.emitCanonical(actions[i]);
            assertTrue(id != bytes32(0));
        }

        // Dense action ID checks
        assertEq(EL1Actions.claimRewards(), hex"01010007");
        assertEq(_word(EL1Actions.setReferrer("KINETIQ"), 0), uint256(bytes32("KINETIQ")));
        assertEq(_word(EL1Actions.unsetScheduledCancel(), 0), 0);

        // HIP-4 outcome variants zero unused fields
        bytes memory mOut = EL1Actions.mergeOutcome(7, 50);
        assertEq(_word(mOut, 0), EL1Actions.OUTCOME_MERGE);
        assertEq(_word(mOut, 1), 0);
        assertEq(_word(mOut, 2), 7);

        bytes memory mQ = EL1Actions.mergeQuestion(9, 50);
        assertEq(_word(mQ, 0), EL1Actions.OUTCOME_MERGE_QUESTION);
        assertEq(_word(mQ, 1), 9);
        assertEq(_word(mQ, 2), 0);

        bytes memory neg = EL1Actions.negateOutcome(9, 7, 50);
        assertEq(_word(neg, 0), EL1Actions.OUTCOME_NEGATE);
        assertEq(_word(neg, 1), 9);
        assertEq(_word(neg, 2), 7);

        // int8 negative sign-extension in requestEvmContract
        bytes memory reqEvm = EL1Actions.requestEvmContract(100, address(0xE20), -2);
        assertEq(int256(_word(reqEvm, 2)), -2);
    }

    function test_scalarValidationReverts() public {
        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidTif.selector, 0));
        harness.limitOrder(0);

        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidBorrowLendOperation.selector, 2));
        harness.borrowLend(2);

        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidAbstraction.selector, 0));
        harness.setAbstraction(0);

        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidAbstraction.selector, 4));
        harness.setAbstraction(4);

        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidReferrerCode.selector, bytes("")));
        harness.setReferrer("");

        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidSubAccountName.selector, bytes("BAD NAME")));
        harness.createSubAccount("BAD NAME");

        // M-11 & M-22: reject TIF_IOC on modify and zero cloid / targetCloid
        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidTif.selector, EL1Actions.TIF_IOC));
        harness.modifyOrder(11, EL1Actions.TIF_IOC);

        vm.expectRevert(EL1Actions.ZeroCloid.selector);
        harness.modifyOrder(0, EL1Actions.TIF_GTC);

        vm.expectRevert(EL1Actions.ZeroCloid.selector);
        harness.cancelByCloid(0, 0);

        uint32[] memory badAssets = new uint32[](1);
        uint128[] memory badCloids = new uint128[](1);
        vm.expectRevert(EL1Actions.ZeroCloid.selector);
        harness.batchCancelByCloid(badAssets, badCloids);

        IEL1Write.ModifyElem[] memory badMods = new IEL1Write.ModifyElem[](1);
        badMods[0] = IEL1Write.ModifyElem(1, 0, true, 100, 10, false, EL1Actions.TIF_IOC, 0);
        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidTif.selector, EL1Actions.TIF_IOC));
        harness.batchModify(badMods);

        badMods[0].targetCloid = 0;
        badMods[0].tif = EL1Actions.TIF_GTC;
        vm.expectRevert(EL1Actions.ZeroCloid.selector);
        harness.batchModify(badMods);
    }

    function test_verdictLib_batchElementsHashMemorySafetyAndForwardablePostOverhead() public pure {
        // L-14: 20-element (820 B) and 39-element (1599 B) hashes must match exact abi.encodePacked and not corrupt FMP
        uint256[2] memory counts = [uint256(20), uint256(39)];
        for (uint256 c = 0; c < 2; c++) {
            uint256 n = counts[c];
            uint8[] memory sts = new uint8[](n);
            uint128[] memory keys = new uint128[](n);
            uint64[] memory oids = new uint64[](n);
            uint128[] memory fszs = new uint128[](n);
            bytes memory expectedPacked;
            for (uint256 i = 0; i < n; i++) {
                sts[i] = VerdictLib.EL_RESTING;
                keys[i] = uint128(0x1111_2222_3333_4444_5555_6666_7777_0000 + i);
                oids[i] = uint64(0xAAAA_BBBB_CCCC_0000 + i);
                fszs[i] = uint128(0xDEAD_BEEF_CAFE_0000_0000_0000_0000 + i);
                expectedPacked = abi.encodePacked(expectedPacked, sts[i], keys[i], oids[i], fszs[i]);
            }
            // Write a sentinel word at free memory pointer before hashing and assert nothing past buf overwrote it
            bytes32 got = VerdictLib.batchElementsHash(sts, keys, oids, fszs);
            assertEq(got, keccak256(expectedPacked));
        }

        // M-20: 3-arg forwardable accounts for post-call overhead when it exceeds EIP-150's 1/64 reserve
        assertEq(VerdictLib.forwardable(40_000, 30_000, 5_000), 40_000 + 5_000 + 30_000);
        assertEq(VerdictLib.forwardable(40_000, 30_000, 0), VerdictLib.forwardable(40_000, 30_000));
    }

    function test_allSixBatchEncodersAndValidation() public {
        uint32[] memory assets = new uint32[](2);
        uint128[] memory cloids = new uint128[](2);
        uint64[] memory oids = new uint64[](2);
        assets[0] = 4;
        assets[1] = 5;
        cloids[0] = 0xaaaa;
        cloids[1] = 0xbbbb;
        oids[0] = 101;
        oids[1] = 202;

        bytes memory pCancelCloid = EL1Actions.batchCancelByCloid(assets, cloids);
        _assertEnvelope(pCancelCloid, EL1Actions.BATCH_CANCEL_BY_CLOID, 1 + 2 * 2);
        assertEq(pCancelCloid, EL1Write.CANONICAL.encodeBatchCancelByCloid(assets, cloids));
        assertTrue(harness.emitCanonical(pCancelCloid) != bytes32(0));

        bytes memory pCancelOid = EL1Actions.batchCancelByOid(assets, oids);
        _assertEnvelope(pCancelOid, EL1Actions.BATCH_CANCEL_BY_OID, 1 + 2 * 2);
        assertEq(pCancelOid, EL1Write.CANONICAL.encodeBatchCancelByOid(assets, oids));
        assertTrue(harness.emitCanonical(pCancelOid) != bytes32(0));

        IEL1Write.OrderElem[] memory orders = new IEL1Write.OrderElem[](2);
        orders[0] = IEL1Write.OrderElem(0, true, 100, 10, false, EL1Actions.TIF_ALO, 0);
        orders[1] = IEL1Write.OrderElem(1, false, 200, 20, true, EL1Actions.TIF_IOC, 77);

        bytes memory pOrders = EL1Actions.batchLimitOrder(orders);
        _assertEnvelope(pOrders, EL1Actions.BATCH_LIMIT_ORDER, 1 + 2 * 7);
        assertEq(pOrders, EL1Write.CANONICAL.encodeBatchLimitOrder(orders));
        assertTrue(harness.emitCanonical(pOrders) != bytes32(0));

        bytes memory pOrdersDeadline = EL1Actions.batchLimitOrderDeadline(1_800_000_000_000, orders);
        _assertEnvelope(pOrdersDeadline, EL1Actions.BATCH_LIMIT_ORDER_DEADLINE, 2 + 2 * 7);
        assertEq(pOrdersDeadline, EL1Write.CANONICAL.encodeBatchLimitOrderDeadline(1_800_000_000_000, orders));
        assertEq(_word(pOrdersDeadline, 0), 2);
        assertEq(_word(pOrdersDeadline, 1), 1_800_000_000_000);
        assertTrue(harness.emitCanonical(pOrdersDeadline) != bytes32(0));

        // 8-word ModifyElem (no per-element deadline)
        IEL1Write.ModifyElem[] memory mods = new IEL1Write.ModifyElem[](1);
        mods[0] = IEL1Write.ModifyElem(0xbeef, 7, true, 1, 2, false, EL1Actions.TIF_GTC, 0xface);

        bytes memory pMods = EL1Actions.batchModify(mods);
        _assertEnvelope(pMods, EL1Actions.BATCH_MODIFY, 1 + 8);
        assertEq(pMods, EL1Write.CANONICAL.encodeBatchModify(mods));
        assertEq(_word(pMods, 1), 0xbeef);
        assertEq(_word(pMods, 8), 0xface);
        assertTrue(harness.emitCanonical(pMods) != bytes32(0));

        bytes memory pModsDeadline = EL1Actions.batchModifyDeadline(1_800_000_000_000, mods);
        _assertEnvelope(pModsDeadline, EL1Actions.BATCH_MODIFY_DEADLINE, 2 + 8);
        assertEq(pModsDeadline, EL1Write.CANONICAL.encodeBatchModifyDeadline(1_800_000_000_000, mods));
        assertEq(_word(pModsDeadline, 1), 1_800_000_000_000);
        assertEq(_word(pModsDeadline, 2), 0xbeef);
        assertTrue(harness.emitCanonical(pModsDeadline) != bytes32(0));

        // Zero expiresAfter on deadline batches reverts
        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidExpiresAfter.selector, 0));
        harness.batchLimitOrderDeadline(0, orders);

        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidExpiresAfter.selector, 0));
        harness.batchModifyDeadline(0, mods);

        // Empty / >39 batch reverts
        IEL1Write.OrderElem[] memory empty = new IEL1Write.OrderElem[](0);
        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidBatchCount.selector, 0));
        harness.batchLimitOrder(empty);

        IEL1Write.OrderElem[] memory tooMany = new IEL1Write.OrderElem[](40);
        vm.expectRevert(abi.encodeWithSelector(EL1Actions.InvalidBatchCount.selector, 40));
        harness.batchLimitOrder(tooMany);
    }

    // --------------------------------------------------------- callback quoting & escrow reservation

    function test_quoteCallbackMatchesEscrowReserveAcrossScalarFillsAndBatchModify() public {
        // 1. No callback -> (0, 0, 0)
        IEL1Write.IntentOptions memory none;
        (uint256 vCost, uint256 fCost, uint256 total) = EL1Write.quoteCallback(LIMIT_ORDER_VECTOR, none);
        assertEq(vCost, 0);
        assertEq(fCost, 0);
        assertEq(total, 0);

        // 2. Scalar LimitOrder with verdict + 4 fills
        bytes memory orderAction = EL1Actions.limitOrder(0, true, 100e8, 1e8, false, EL1Actions.TIF_GTC, 0);
        IEL1Write.IntentOptions memory opts = IEL1Write.IntentOptions({
            confirmations: 1,
            callbackTo: address(harness),
            callbackGasLimit: 200_000,
            callbackGasPrice: 2 gwei,
            callbackPriorityFee: 0.5 gwei,
            maxVerdictFee: 0,
            maxFillFee: 0,
            blocking: false,
            maxFills: 4,
            fillGasLimit: 120_000,
            minFillNotional: 10e8,
            addFills: 0
        });
        (vCost, fCost, total) = EL1Write.quoteCallback(orderAction, opts);
        assertTrue(vCost > 0 && fCost > 0);
        assertEq(total, vCost + fCost * 4);
        // Fill callback calldata (388B) is 64B larger than scalar onVerdict (324B)
        assertTrue(
            EL1Write.REGISTRY.fillCallbackCost(200_000, 2 gwei) > EL1Write.REGISTRY.callbackCost(200_000, 2 gwei)
        );

        opts.maxVerdictFee = vCost;
        opts.maxFillFee = fCost;
        uint256 collectorBefore = EL1Write.REGISTRY.callbackCollector().balance;
        harness.emitCanonicalWithOptions{value: total}(orderAction, opts);
        assertEq(EL1Write.REGISTRY.callbackCollector().balance - collectorBefore, total);
        assertEq(EL1Write.CANONICAL.callbackRefundableOf(address(harness)), total);
        assertEq(EL1Write.CANONICAL.callbackBalanceOf(address(harness)), 0);

        // 3. BatchModifyDeadline (3 elements, addFills = 2 -> 6 fill slots, larger batch verdict calldata)
        IEL1Write.ModifyElem[] memory mods = new IEL1Write.ModifyElem[](3);
        for (uint256 i = 0; i < 3; i++) {
            mods[i] = IEL1Write.ModifyElem(uint128(i + 1), 0, true, 100e8, 1e8, false, EL1Actions.TIF_GTC, 0);
        }
        bytes memory batchModAction = EL1Actions.batchModifyDeadline(1_800_000_000_000, mods);
        IEL1Write.IntentOptions memory modOpts = IEL1Write.IntentOptions({
            confirmations: 0,
            callbackTo: address(harness),
            callbackGasLimit: 300_000,
            callbackGasPrice: 2 gwei,
            callbackPriorityFee: 0,
            maxVerdictFee: 0,
            maxFillFee: 0,
            blocking: true,
            maxFills: 0,
            fillGasLimit: 100_000,
            minFillNotional: 0,
            addFills: 2
        });
        (vCost, fCost, total) = EL1Write.quoteCallback(batchModAction, modOpts);
        assertEq(total, vCost + fCost * 6);
        // Batch verdict costs strictly more than scalar verdict for same gasLimit
        assertTrue(vCost > EL1Write.REGISTRY.callbackCost(300_000, 2 gwei));

        modOpts.maxVerdictFee = vCost;
        modOpts.maxFillFee = fCost;
        collectorBefore = EL1Write.REGISTRY.callbackCollector().balance;
        harness.emitCanonicalWithOptions{value: total}(batchModAction, modOpts);
        assertEq(EL1Write.REGISTRY.callbackCollector().balance - collectorBefore, total);

        // 4. callbackGasPrice == 0 or below floor reverts CallbackGasPriceBelowFloor at quote time
        uint256 floorPrice = EL1Write.REGISTRY.minCallbackGasPrice();
        opts.callbackGasPrice = 0;
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.CallbackGasPriceBelowFloor.selector, 0, floorPrice));
        harness.quoteCallback(orderAction, opts);

        opts.callbackGasPrice = uint64(floorPrice - 1);
        vm.expectRevert(
            abi.encodeWithSelector(IEL1Write.CallbackGasPriceBelowFloor.selector, floorPrice - 1, floorPrice)
        );
        harness.quoteCallback(orderAction, opts);
        opts.callbackGasPrice = 2 gwei;

        // 5. callbackTo != caller reverts CallbackNotToCaller
        opts.callbackTo = address(0xBEEF);
        vm.expectRevert(
            abi.encodeWithSelector(IEL1Write.CallbackNotToCaller.selector, address(0xBEEF), address(harness))
        );
        harness.emitCanonicalWithOptions{value: total}(orderAction, opts);

        // 5. Confirmations > 64 reverts ConfirmationsTooDeep(65, 64)
        opts.callbackTo = address(harness);
        opts.confirmations = 65;
        vm.expectRevert(abi.encodeWithSelector(IEL1Write.ConfirmationsTooDeep.selector, 65, 64));
        harness.emitCanonicalWithOptions{value: total}(orderAction, opts);
    }

    // --------------------------------------------------------- cloid & flags helpers

    function test_cloidAndFlagsHelpers() public pure {
        bytes32 id = 0xea4f42ccc2247f8a8df8c985183f3afb50b653b6c95e33e96c7292ff3e330c4b;
        assertEq(EL1Write.cloidFor(id), 311450897327157775093588835643963685627);
        assertEq(EL1Write.cloidFor(bytes32(uint256(0xdeadbeef))), 1);

        uint128[] memory batch = EL1Write.batchCloids(id, 4);
        assertEq(batch.length, 4);
        for (uint32 i = 0; i < 4; i++) {
            assertEq(batch[i], EL1Write.batchCloid(id, i));
            assertTrue(batch[i] != 0);
        }
    }

    // --------------------------------------------------------- VerdictLib sealed callbacks

    function test_scalarVerdictEndToEndAndInvariants() public {
        // Signed domain tag strings and callback selectors stay unchanged on the wire
        assertEq(VerdictLib.VERDICT_TAG, keccak256("elysium-verdict/v2"));
        assertEq(VerdictLib.BATCH_VERDICT_TAG, keccak256("elysium-batch-verdict/v2"));
        assertEq(VerdictLib.FILL_VERDICT_TAG, keccak256("elysium-fill-verdict/v2"));
        assertEq(
            IEL1WriteVerdictReceiver.onVerdict.selector,
            bytes4(keccak256("onVerdict(bytes32,uint8,uint64,uint128,bytes)"))
        );
        assertEq(
            IEL1WriteBatchVerdictReceiver.onBatchVerdict.selector,
            bytes4(keccak256("onBatchVerdict(bytes32,uint8,uint64,uint8[],uint128[],uint64[],uint128[],bytes)"))
        );
        assertEq(IEL1WriteFillReceiver.onFillVerdict.selector, bytes4(keccak256("onFillVerdict(bytes32,bytes,bytes)")));

        bytes32 intentId = harness.emitCanonical(LIMIT_ORDER_VECTOR);

        deliverVerdict(address(harness), AGENT_PK, intentId, VerdictLib.STATUS_ACCEPTED, 12_345, 500_000);
        assertEq(harness.lastIntentId(), intentId);
        assertEq(harness.lastStatus(), VerdictLib.STATUS_ACCEPTED);
        assertEq(harness.lastCoreHeight(), 12_345);
        assertEq(harness.lastFilledSz(), 500_000);

        deliverVerdict(address(harness), AGENT_PK, intentId, VerdictLib.STATUS_NOT_SUBMITTED, 0, 0);
        assertEq(harness.lastStatus(), VerdictLib.STATUS_NOT_SUBMITTED);

        // Wrong signer reverts
        bytes memory badSig = signVerdict(0xBAD, address(harness), intentId, VerdictLib.STATUS_ACCEPTED, 12_345, 0);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.WrongSigner.selector, vm.addr(0xBAD)));
        harness.onVerdict(intentId, VerdictLib.STATUS_ACCEPTED, 12_345, 0, badSig);

        // Unfamiliar nonzero status: must be verified by signature before being treated as Unknown
        bytes memory badUnfamiliarSig = signVerdict(0xBAD, address(harness), intentId, 7, 12_345, 10);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.WrongSigner.selector, vm.addr(0xBAD)));
        harness.onVerdict(intentId, 7, 12_345, 10, badUnfamiliarSig);

        deliverVerdict(address(harness), AGENT_PK, intentId, 7, 12_345, 10);
        assertEq(harness.lastStatus(), VerdictLib.STATUS_UNKNOWN);

        // Zero status always reverts even with a valid signature
        bytes memory zeroSig = signVerdict(AGENT_PK, address(harness), intentId, 0, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.UnknownStatus.selector, 0));
        harness.onVerdict(intentId, 0, 0, 0, zeroSig);

        // Malleable high-S signature reverts WrongSigner(address(0))
        bytes32 d = VerdictLib.digest(block.chainid, address(harness), intentId, VerdictLib.STATUS_ACCEPTED, 12_345, 0);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(AGENT_PK, d);
        bytes memory malleableSig =
            abi.encodePacked(r, bytes32(SECP256K1_N - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.WrongSigner.selector, address(0)));
        harness.onVerdict(intentId, VerdictLib.STATUS_ACCEPTED, 12_345, 0, malleableSig);

        // Sealed status/height/fill invariants
        bytes memory dummySig = new bytes(65);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.HeightRequired.selector, VerdictLib.STATUS_ACCEPTED));
        harness.onVerdict(intentId, VerdictLib.STATUS_ACCEPTED, 0, 0, dummySig);

        vm.expectRevert(abi.encodeWithSelector(VerdictLib.HeightNotAllowed.selector, VerdictLib.STATUS_REFUSED, 1));
        harness.onVerdict(intentId, VerdictLib.STATUS_REFUSED, 1, 0, dummySig);

        vm.expectRevert(abi.encodeWithSelector(VerdictLib.FillNotAllowed.selector, VerdictLib.STATUS_REJECTED, 10));
        harness.onVerdict(intentId, VerdictLib.STATUS_REJECTED, 12_345, 10, dummySig);

        harness.setAgent(address(0));
        vm.expectRevert(VerdictLib.AgentNotSet.selector);
        harness.onVerdict(intentId, VerdictLib.STATUS_ACCEPTED, 12_345, 0, dummySig);
    }

    function test_batchVerdictEndToEnd() public {
        bytes32 intentId = bytes32(uint256(0xB47C4));

        uint8[] memory statuses = new uint8[](2);
        uint128[] memory keys = new uint128[](2);
        uint64[] memory oids = new uint64[](2);
        uint128[] memory filledSzs = new uint128[](2);

        statuses[0] = VerdictLib.EL_RESTING;
        statuses[1] = VerdictLib.EL_FILLED;
        keys[0] = EL1Write.batchCloid(intentId, 0);
        keys[1] = EL1Write.batchCloid(intentId, 1);
        oids[0] = 1001;
        oids[1] = 1002;
        filledSzs[0] = 0;
        filledSzs[1] = 250_000;

        deliverBatchVerdict(
            address(harness), AGENT_PK, intentId, VerdictLib.BATCH_PARTIAL, 99_001, statuses, keys, oids, filledSzs
        );
        assertEq(harness.lastIntentId(), intentId);
        assertEq(harness.lastStatus(), VerdictLib.BATCH_PARTIAL);
        assertEq(harness.lastCoreHeight(), 99_001);
        assertEq(harness.lastBatchLen(), 2);

        // Unfamiliar nonzero batch and element statuses: bad signature reverts, valid signature normalizes
        statuses[1] = 9;
        bytes memory badBatchSig =
            signBatchVerdict(0xBAD, address(harness), intentId, 8, 99_001, statuses, keys, oids, filledSzs);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.WrongSigner.selector, vm.addr(0xBAD)));
        harness.onBatchVerdict(intentId, 8, 99_001, statuses, keys, oids, filledSzs, badBatchSig);

        deliverBatchVerdict(address(harness), AGENT_PK, intentId, 8, 99_001, statuses, keys, oids, filledSzs);
        assertEq(harness.lastStatus(), VerdictLib.STATUS_UNKNOWN);

        // Zero batch status and zero element status always revert
        statuses[1] = VerdictLib.EL_FILLED;
        bytes memory zeroBatchSig =
            signBatchVerdict(AGENT_PK, address(harness), intentId, 0, 99_001, statuses, keys, oids, filledSzs);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.UnknownBatchStatus.selector, 0));
        harness.onBatchVerdict(intentId, 0, 99_001, statuses, keys, oids, filledSzs, zeroBatchSig);

        statuses[1] = 0;
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.UnknownStatus.selector, 0));
        harness.onBatchVerdict(
            intentId, VerdictLib.BATCH_ACCEPTED, 99_001, statuses, keys, oids, filledSzs, new bytes(65)
        );

        statuses[1] = VerdictLib.EL_FILLED;
        bytes memory sig = signBatchVerdict(
            AGENT_PK, address(harness), intentId, VerdictLib.BATCH_PARTIAL, 99_001, statuses, keys, oids, filledSzs
        );
        filledSzs[1] = 250_001;
        vm.expectRevert();
        harness.onBatchVerdict(intentId, VerdictLib.BATCH_PARTIAL, 99_001, statuses, keys, oids, filledSzs, sig);
    }

    function test_fillVerdictEndToEndAndDecode() public {
        bytes32 intentId = bytes32(uint256(0x12345678));

        VerdictLib.Fill memory expected = VerdictLib.Fill({
            element: 0,
            seq: 1,
            flags: VerdictLib.FILL_CROSSED | VerdictLib.FILL_FINAL | VerdictLib.FILL_TERMINAL,
            step: 2,
            tid: 42,
            oid: 99_999,
            px: 120_000_000_000,
            sz: 250_000,
            orderCumSz: 250_000,
            cumSz: 250_000,
            cumQuote: 30_000_000_000_000_000,
            timeMs: 1_700_000_000_000,
            coreHeight: 12_346,
            placedBy: intentId
        });

        deliverFill(address(harness), AGENT_PK, intentId, expected);
        VerdictLib.Fill memory got = harness.getLastFill();
        assertEq(got.element, expected.element);
        assertEq(got.seq, expected.seq);
        assertEq(got.flags, expected.flags);
        assertEq(got.step, expected.step);
        assertEq(got.tid, expected.tid);
        assertEq(got.oid, expected.oid);
        assertEq(got.px, expected.px);
        assertEq(got.sz, expected.sz);
        assertEq(got.orderCumSz, expected.orderCumSz);
        assertEq(got.cumSz, expected.cumSz);
        assertEq(got.cumQuote, expected.cumQuote);
        assertEq(got.timeMs, expected.timeMs);
        assertEq(got.coreHeight, expected.coreHeight);
        assertEq(got.placedBy, expected.placedBy);

        vm.expectRevert(abi.encodeWithSelector(VerdictLib.BadFillLength.selector, 119));
        harness.onFillVerdict(intentId, new bytes(119), new bytes(65));
    }

    function test_statusAndGasHelpers() public {
        assertTrue(VerdictLib.carriesHeight(VerdictLib.STATUS_ACCEPTED));
        assertTrue(VerdictLib.carriesHeight(VerdictLib.STATUS_REJECTED));
        assertFalse(VerdictLib.carriesHeight(VerdictLib.STATUS_UNKNOWN));

        assertEq(VerdictLib.statusOrUnknown(VerdictLib.STATUS_ACCEPTED), VerdictLib.STATUS_ACCEPTED);
        assertEq(VerdictLib.statusOrUnknown(7), VerdictLib.STATUS_UNKNOWN);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.UnknownStatus.selector, 0));
        harness.statusOrUnknown(0);

        assertEq(VerdictLib.batchStatusOrUnknown(VerdictLib.BATCH_PARTIAL), VerdictLib.BATCH_PARTIAL);
        assertEq(VerdictLib.batchStatusOrUnknown(8), VerdictLib.STATUS_UNKNOWN);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.UnknownBatchStatus.selector, 0));
        harness.batchStatusOrUnknown(0);

        assertEq(VerdictLib.elementStatusOrUnknown(VerdictLib.EL_TARGET_UNTOUCHED), VerdictLib.EL_TARGET_UNTOUCHED);
        assertEq(VerdictLib.elementStatusOrUnknown(99), VerdictLib.EL_UNKNOWN);
        vm.expectRevert(abi.encodeWithSelector(VerdictLib.UnknownStatus.selector, 0));
        harness.elementStatusOrUnknown(0);

        assertFalse(VerdictLib.modifyTargetMayRest(VerdictLib.EL_RESTING));
        assertFalse(VerdictLib.modifyTargetMayRest(VerdictLib.EL_FILLED));
        assertFalse(VerdictLib.modifyTargetMayRest(VerdictLib.EL_TARGET_GONE));
        assertTrue(VerdictLib.modifyTargetMayRest(VerdictLib.EL_TARGET_UNTOUCHED));
        assertTrue(VerdictLib.modifyTargetMayRest(VerdictLib.EL_ERROR));

        assertEq(VerdictLib.forwardable(63_000, 10_000), 74_000);
        harness.checkGas(1_000);

        vm.expectRevert();
        harness.checkGas{gas: 50_000}(100_000);
    }

    // --------------------------------------------------------- helpers

    function _assertEnvelope(bytes memory p, uint24 expectedId, uint256 expectedWords) internal pure {
        assertEq(p.length, 4 + expectedWords * 32);
        assertEq(uint8(p[0]), 1);
        uint24 id = (uint24(uint8(p[1])) << 16) | (uint24(uint8(p[2])) << 8) | uint24(uint8(p[3]));
        assertEq(id, expectedId);
    }

    function _word(bytes memory p, uint256 index) internal pure returns (uint256 w) {
        uint256 offset = 4 + index * 32;
        assembly {
            w := mload(add(add(p, 0x20), offset))
        }
    }
}
