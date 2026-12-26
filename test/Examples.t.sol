// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CoreLinkedProtocol} from "../examples/CoreLinkedProtocol.sol";
import {QuickstartReader} from "../examples/QuickstartReader.sol";
import {QuickstartTrader} from "../examples/QuickstartTrader.sol";
import {ElysiumAccountFactory} from "../src/contracts/ElysiumAccountFactory.sol";
import {CoreAccount} from "../src/contracts/hyperevm/CoreAccount.sol";
import {CoreAccountFactory} from "../src/contracts/hyperevm/CoreAccountFactory.sol";
import {ICoreAccount} from "../src/interfaces/ICoreAccount.sol";
import {EL1Read} from "../src/libraries/EL1Read.sol";
import {ElysiumTokenLib} from "../src/libraries/ElysiumTokenLib.sol";
import {EL1Actions} from "../src/libraries/el1write/EL1Actions.sol";
import {EL1Write} from "../src/libraries/el1write/EL1Write.sol";
import {FillStreamLib} from "../src/libraries/el1write/FillStreamLib.sol";
import {VerdictLib} from "../src/libraries/el1write/VerdictLib.sol";
import {IEL1Write} from "../src/interfaces/IEL1Write.sol";
import {Vm} from "forge-std/Vm.sol";
import {EL1ReadTestBase} from "./helpers/EL1ReadTestBase.sol";
import {EL1WriteTestBase} from "./helpers/EL1WriteTestBase.sol";

contract ExamplesTest is EL1ReadTestBase, EL1WriteTestBase {
    QuickstartReader internal reader;
    QuickstartTrader internal trader;

    uint256 internal constant AGENT_PK_1 = 0xA11CE;
    uint256 internal constant AGENT_PK_2 = 0xB0B;
    address internal agent1;
    address internal agent2;
    address internal constant CORE_ACCOUNT = address(0xC04E);

    receive() external payable {}

    function setUp() public override(EL1ReadTestBase, EL1WriteTestBase) {
        EL1ReadTestBase.setUp();
        EL1WriteTestBase.setUp();
        vm.warp(1_700_000_000);
        vm.roll(1_000);

        agent1 = vm.addr(AGENT_PK_1);
        agent2 = vm.addr(AGENT_PK_2);
        reader = new QuickstartReader();
        trader = new QuickstartTrader(agent1);
    }

    function test_quickstartReader_smokeLiveGraceAndBboFallback() public {
        pinLive(500);
        mockPerpAssetInfo(0, EL1Read.PerpAssetInfo("BTC", 1, 5, 50, false));
        mockMarkPx(0, 950_000);
        mockOraclePx(0, 950_100);

        (EL1Read.CoreStatus memory st, uint64 rawMark) = reader.smokeCheck();
        assertEq(st.status, EL1Read.LIVE);
        assertEq(rawMark, 950_000);

        (uint64 mark1e8, uint64 h) = reader.livePerpMarkPx1e8(0);
        assertEq(mark1e8, 9_500_000_000_000);
        assertEq(h, 500);

        (uint64 oracle1e8,) = reader.liquidationOraclePx1e8(0);
        assertEq(oracle1e8, 9_501_000_000_000);

        // When BBO is unavailable, midOrOraclePx falls back to oraclePx.
        mockUnavailable(EL1Read.BBO, abi.encode(uint32(0)), EL1Read.UNAVAILABLE_NOT_SUPPLIED);
        (uint64 px, bool fromBbo) = reader.midOrOraclePx(0);
        assertFalse(fromBbo);
        assertEq(px, 950_100);

        // Once BBO is supplied, midOrOraclePx uses the mid price.
        mockBbo(0, 949_900, 950_100);
        (px, fromBbo) = reader.midOrOraclePx(0);
        assertTrue(fromBbo);
        assertEq(px, 950_000);
    }

    function test_quickstartTrader_endToEndOrderCallbackRotationAndReconcile() public {
        pinLive(600);
        mockCoreUserExists(CORE_ACCOUNT, true);
        mockPerpAssetInfo(0, EL1Read.PerpAssetInfo("BTC", 1, 5, 50, false));
        mockMarkPx(0, 950_000);

        // 1. Link & verify linkOf + submitterInForce
        trader.configureLink(1, 1, CORE_ACCOUNT, agent1);
        (uint32 epoch, uint32 highestR, address core, bytes32 submitter) = trader.linkAndSubmitter();
        assertEq(epoch, 1);
        assertEq(highestR, 1);
        assertEq(core, CORE_ACCOUNT);
        assertEq(submitter, DEFAULT_OPERATOR_SUBMITTER);

        // 2. Pre-fund escrow and emit a GTC order at live mark price with 2 fill slots
        trader.fundEscrow{value: 1 ether}();
        (uint256 availBefore,) = trader.escrowStatus();
        assertEq(availBefore, 1 ether);

        (bytes32 intentId, uint128 cloid, uint256 totalReserve) = trader.placeLimitOrderAtMark(0, true, 1e8, 2 gwei, 2);
        assertEq(cloid, EL1Write.cloidFor(intentId));
        assertEq(trader.intentAgents(intentId), agent1);
        assertGt(totalReserve, 0);

        (uint256 availAfter,) = trader.escrowStatus();
        assertEq(availAfter, 1 ether - totalReserve);

        // M-12: withdrawEscrow forwards withdrawn HYPE to owner (not trapped in QuickstartTrader)
        {
            uint256 ownerBalBefore = address(this).balance;
            trader.withdrawEscrow(0.25 ether);
            assertEq(address(this).balance, ownerBalBefore + 0.25 ether);
            assertEq(address(trader).balance, 0);
        }

        // 3. Deliver an unfamiliar nonzero verdict status (99) signed by emit-time agent1 -> ProvisionalUnknown
        deliverVerdict(address(trader), AGENT_PK_1, intentId, 99, 601, 0);

        // 4. Rotate link to agent2; earlier order's replacement verdict & fill still verify against agent1
        trader.advanceLink(2, agent2);
        deliverVerdict(address(trader), AGENT_PK_1, intentId, VerdictLib.STATUS_ACCEPTED, 602, 25_000_000);

        deliverFill(
            address(trader),
            AGENT_PK_1,
            intentId,
            VerdictLib.Fill({
                element: 0,
                seq: 0,
                flags: VerdictLib.FILL_FINAL | VerdictLib.FILL_TERMINAL,
                step: 1,
                tid: 42,
                oid: 99,
                px: 9_500_000_000_000,
                sz: 75_000_000,
                orderCumSz: 100_000_000,
                cumSz: 100_000_000,
                cumQuote: 950_000_000_000_000_000_000,
                timeMs: 1_700_000_000_000,
                coreHeight: 603,
                placedBy: intentId
            })
        );

        FillStreamLib.Rung memory rung = trader.rungPosition(intentId);
        assertEq(rung.position, 100_000_000);
        assertTrue(rung.headFilled);
        assertTrue(rung.terminal);
        assertFalse(rung.needsReconcile);

        // 4b. A second order whose fill stream ends with FILL_STOPPED (8) flags needsReconcile
        (bytes32 stoppedId,,) = trader.placeLimitOrderAtMark(0, true, 1e8, 2 gwei, 1);
        deliverVerdict(address(trader), AGENT_PK_2, stoppedId, VerdictLib.STATUS_ACCEPTED, 604, 0);
        deliverFill(
            address(trader),
            AGENT_PK_2,
            stoppedId,
            VerdictLib.Fill({
                element: 0,
                seq: 0,
                flags: VerdictLib.FILL_STOPPED,
                step: 0,
                tid: 0,
                oid: 100,
                px: 0,
                sz: 0,
                orderCumSz: 0,
                cumSz: 0,
                cumQuote: 0,
                timeMs: 1_700_000_001_000,
                coreHeight: 605,
                placedBy: stoppedId
            })
        );
        FillStreamLib.Rung memory stoppedRung = trader.rungPosition(stoppedId);
        assertTrue(stoppedRung.terminal);
        assertTrue(stoppedRung.needsReconcile);
        assertFalse(stoppedRung.headFilled);

        // 5. Reconcile order via EL1Read (orderByCloid + openOrders + userFillsInfo)
        EL1Read.Order memory ord = EL1Read.Order({
            cloid: cloid,
            oid: 99,
            isBuy: true,
            sz: 0,
            limitPx: 950_000,
            state: EL1Read.ORDER_STATE_FILLED,
            status: EL1Read.STATUS_FILLED,
            origSz: 100_000,
            filledSz: 100_000,
            statusHeight: 603
        });
        mockOrderByCloid(CORE_ACCOUNT, 0, cloid, false, ord, 603, 1_699_996_400_000);
        mockOpenOrders(CORE_ACCOUNT, 0, 10, new EL1Read.Order[](0), 603, false);
        mockUserFillsInfo(CORE_ACCOUNT, 0, 1, 0, 0, 603);

        (bool working, EL1Read.Order memory gotOrd, uint64 oh,, uint256 resting, uint64 fillsNext) =
            trader.reconcileOrder(0, cloid);
        assertFalse(working);
        assertEq(gotOrd.state, EL1Read.ORDER_STATE_FILLED);
        assertEq(oh, 603);
        assertEq(resting, 0);
        assertEq(fillsNext, 1);
    }

    function test_coreLinkedProtocol_sameAddressPath() public {
        bytes32 salt = keccak256("example-same-address");
        uint256 snap = vm.snapshotState();

        // 1. Elysium side: deploy via ElysiumAccountFactory at deterministic CREATE3 address A
        vm.prank(address(0xFAC7));
        ElysiumAccountFactory elF = new ElysiumAccountFactory();
        address factoryAddr = address(elF);
        address predictedA = elF.computeAddress(address(0xD391), salt);

        vm.prank(address(0xD391));
        address deployedEl = elF.deployElysium(
            salt,
            abi.encodePacked(
                type(CoreLinkedProtocol).creationCode, abi.encode(address(0x0A11CE), uint32(1), factoryAddr, address(0))
            )
        );
        assertEq(deployedEl, predictedA);

        CoreLinkedProtocol proto = CoreLinkedProtocol(payable(deployedEl));
        {
            (uint32 ep, uint32 hr, address linkedCore, address activeAgent, address aliasedCore) = proto.linkStatus();
            assertEq(ep, 1);
            assertEq(hr, 0);
            assertEq(linkedCore, predictedA);
            assertEq(activeAgent, address(0));

            vm.prank(aliasedCore);
            proto.onAgentRotated(1, 5, agent1);
            assertEq(proto.currentAgent(), agent1);
        }

        {
            vm.deal(address(0x0A11CE), 1 ether);
            vm.prank(address(0x0A11CE));
            (uint256 quotedReserve, uint64 effectiveGasPrice) = proto.quoteOrderReserve(2 gwei);
            assertGt(quotedReserve, 0);
            assertEq(effectiveGasPrice, 2 gwei);

            vm.prank(address(0x0A11CE));
            (bytes32 xferId, uint256 xferReserve) = proto.transferSpotToPerp{value: quotedReserve}(15_000_000, 2 gwei);
            assertGt(xferReserve, 0);
            deliverVerdict(address(proto), AGENT_PK_1, xferId, VerdictLib.STATUS_ACCEPTED, 699, 0);
            assertEq(proto.verdictState(xferId).status, VerdictLib.STATUS_ACCEPTED);

            vm.prank(address(0x0A11CE));
            (bytes32 intentId, uint128 cloid, uint256 reserve) =
                proto.placeLimitOrder{value: 0.1 ether}(0, true, 95_000e8, 1e8, 2 gwei);
            assertEq(cloid, EL1Write.cloidFor(intentId));
            assertEq(reserve, quotedReserve);
            deliverVerdict(address(proto), AGENT_PK_1, intentId, VerdictLib.STATUS_ACCEPTED, 700, 0);
            assertEq(proto.verdictState(intentId).status, VerdictLib.STATUS_ACCEPTED);

            EL1Read.Order memory openOrd = EL1Read.Order({
                cloid: cloid,
                oid: 77,
                isBuy: true,
                sz: 100_000,
                limitPx: 95_000_000,
                state: EL1Read.ORDER_STATE_OPEN,
                status: EL1Read.STATUS_OPEN,
                origSz: 100_000,
                filledSz: 0,
                statusHeight: 700
            });
            pinLive(700);
            mockOrderByCloid(predictedA, 0, cloid, true, openOrd, 700, 1_699_996_400_000);
            (bool working, EL1Read.Order memory gotOrd, uint64 oh,) = proto.verifyOrderOnCore(0, cloid);
            assertTrue(working);
            assertEq(gotOrd.oid, 77);
            assertEq(oh, 700);

            vm.prank(address(0x0A11CE));
            (bytes32 cancelId,) = proto.cancelLimitOrder{value: quotedReserve}(0, cloid, 2 gwei);
            deliverVerdict(address(proto), AGENT_PK_1, cancelId, VerdictLib.STATUS_ACCEPTED, 701, 0);
            assertEq(proto.verdictState(cancelId).status, VerdictLib.STATUS_ACCEPTED);
        }

        {
            // Atomic EL1Read (markPx1e8) + EL1Write (limitOrder) helper:
            mockPerpAssetInfo(0, EL1Read.PerpAssetInfo("BTC", 1, 5, 50, false));
            mockMarkPx(0, 500_000); // $50,000.0 (10^(6 - 5) = 10^1)
            (uint256 quotedReserve,) = proto.quoteOrderReserve(2 gwei);
            vm.prank(address(0x0A11CE));
            (bytes32 markIntentId, uint128 markCloid, uint64 computedLimitPx, uint256 markReserve) =
                proto.placeLimitOrderFromMark{value: quotedReserve}(0, true, 9_000, 100e8, 50_000, 2 gwei);
            assertEq(markCloid, EL1Write.cloidFor(markIntentId));
            assertEq(computedLimitPx, 45_000e8); // 90% of $50,000 rounded to $100 ticks
            assertEq(markReserve, quotedReserve);
            deliverVerdict(address(proto), AGENT_PK_1, markIntentId, VerdictLib.STATUS_ACCEPTED, 702, 0);
            assertEq(proto.verdictState(markIntentId).status, VerdictLib.STATUS_ACCEPTED);
        }

        // 2. HyperEVM side: deploy 45-byte EIP-1167 CoreAccount at exact same address A
        vm.revertToState(snap);
        vm.chainId(998);
        CoreAccount impl = new CoreAccount();
        vm.prank(address(0xFAC7));
        CoreAccountFactory coreF = new CoreAccountFactory(address(impl));
        assertEq(address(coreF), factoryAddr);

        ICoreAccount.InitConfig memory cfg = ICoreAccount.InitConfig({
            owner: address(0x0A11CE),
            epoch: 1,
            parentX: 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
            parentYOdd: false,
            model: 0,
            ownerActionsEnabled: false
        });
        vm.prank(address(0xD391));
        address deployedCore = coreF.deployCoreAccount(salt, cfg);
        assertEq(deployedCore, predictedA);
        assertEq(deployedCore.code.length, 45);
        assertEq(CoreAccount(payable(deployedCore)).elysiumAccount(), predictedA);
    }

    function test_coreLinkedProtocol_separateAddressPath() public {
        address deployer = address(0xD391);
        address owner = address(0x0A11CE);
        bytes32 salt = keccak256("example-existing");

        // 1. Existing standalone Elysium contract (deployed outside ElysiumAccountFactory)
        CoreLinkedProtocol standalone = new CoreLinkedProtocol(owner, 1, address(0), address(0));
        assertEq(standalone.coreAccount(), address(0));

        // 2. HyperEVM side: deploy separate-address 45-byte EIP-1167 CoreAccount bound to standalone
        vm.chainId(998);
        CoreAccount impl = new CoreAccount();
        CoreAccountFactory coreF = new CoreAccountFactory(address(impl));
        ICoreAccount.InitConfig memory cfg = ICoreAccount.InitConfig({
            owner: owner,
            epoch: 1,
            parentX: 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
            parentYOdd: false,
            model: 0,
            ownerActionsEnabled: false
        });
        address predictedCore = coreF.computeDirectExistingAccountAddress(deployer, address(standalone), salt);
        vm.prank(deployer);
        address deployedCore = coreF.deployDirectForExistingElysium(address(standalone), salt, cfg);
        assertEq(deployedCore, predictedCore);
        assertTrue(deployedCore != address(standalone));
        assertEq(deployedCore.code.length, 45);
        assertEq(CoreAccount(payable(deployedCore)).elysiumAccount(), address(standalone));

        // 3. Elysium side: link standalone contract to deployedCore (one-time)
        vm.prank(owner);
        standalone.linkExistingCoreAccount(1, deployedCore);
        (uint32 ep, uint32 hr, address linkedCore,,) = standalone.linkStatus();
        assertEq(ep, 1);
        assertEq(hr, 0);
        assertEq(linkedCore, deployedCore);

        vm.prank(owner);
        vm.expectRevert(CoreLinkedProtocol.CoreLinkAlreadyInitialized.selector);
        standalone.linkExistingCoreAccount(1, deployedCore);
    }

    function test_examples_hip3PerpAssetIdAndTickRounding() public {
        // HIP-3 perp on dex 1, index 107 -> perpIdx = 10_107, unified asset = 110_107 (NOT spot 10_107!)
        uint32 hip3Perp = 10_107;
        uint32 hip3Asset = ElysiumTokenLib.perpAsset(hip3Perp);
        assertEq(hip3Asset, 110_107);

        pinLive(800);
        mockCoreUserExists(CORE_ACCOUNT, true);
        mockPerpAssetInfo(hip3Perp, EL1Read.PerpAssetInfo("HIP3BTC", 1, 5, 20, false));
        // 6-sig-fig non-integer mark price: $47,171.5 (raw 471_715 at 10^(6-5) = 10^1)
        mockMarkPx(hip3Perp, 471_715);
        mockOraclePx(hip3Perp, 471_715);

        // 1. QuickstartReader.midOrOraclePx must read BBO at unified asset 110_107, never spot 10_107
        {
            mockBbo(hip3Perp, 250_000, 260_000); // poisoned spot 10_107 BBO (~$25)
            mockBbo(hip3Asset, 471_700, 471_720); // real HIP-3 perp BBO (~$47,171)
            (uint64 mid, bool fromBbo) = reader.midOrOraclePx(hip3Perp);
            assertTrue(fromBbo);
            assertEq(mid, 471_710);
        }

        // 2. QuickstartTrader.placeLimitOrderAtMark emits unified asset 110_107 and tick-rounded prices
        {
            trader.configureLink(1, 1, CORE_ACCOUNT, agent1);
            trader.fundEscrow{value: 1 ether}();

            // Buy floors $47,171.5 -> $47,171.0
            vm.recordLogs();
            (, uint128 buyCloid,) = trader.placeLimitOrderAtMark(hip3Perp, true, 1e8, 2 gwei, 0);
            assertEq(
                _lastIntentPayload(vm.getRecordedLogs()),
                EL1Actions.limitOrder(hip3Asset, true, 4_717_100_000_000, 1e8, false, EL1Actions.TIF_GTC, buyCloid)
            );

            // Sell ceils $47,171.5 -> $47,172.0
            vm.recordLogs();
            (, uint128 sellCloid,) = trader.placeLimitOrderAtMark(hip3Perp, false, 1e8, 2 gwei, 0);
            assertEq(
                _lastIntentPayload(vm.getRecordedLogs()),
                EL1Actions.limitOrder(hip3Asset, false, 4_717_200_000_000, 1e8, false, EL1Actions.TIF_GTC, sellCloid)
            );
        }

        // 3. CoreLinkedProtocol uses unified asset 110_107 across placeLimitOrder, placeLimitOrderFromMark,
        //    cancelLimitOrder, and verifyOrderOnCore, and rounds 6-sig-fig markPx even when tickPx1e8 == 0.
        {
            CoreLinkedProtocol proto = new CoreLinkedProtocol(address(this), 1, address(0), CORE_ACCOUNT);
            vm.prank(proto.aliasedCoreAccount());
            proto.onAgentRotated(1, 1, agent1);

            (uint256 reserve,) = proto.quoteOrderReserve(2 gwei);

            vm.recordLogs();
            (, uint128 directCloid,) =
                proto.placeLimitOrder{value: reserve}(hip3Perp, true, 4_700_000_000_000, 1e8, 2 gwei);
            assertEq(
                _lastIntentPayload(vm.getRecordedLogs()),
                EL1Actions.limitOrder(hip3Asset, true, 4_700_000_000_000, 1e8, false, EL1Actions.TIF_GTC, directCloid)
            );

            vm.recordLogs();
            (, uint128 cloid, uint64 limitPx1e8,) =
                proto.placeLimitOrderFromMark{value: reserve}(hip3Perp, true, 10_000, 0, 1e8, 2 gwei);
            assertEq(limitPx1e8, 4_717_100_000_000);
            assertEq(
                _lastIntentPayload(vm.getRecordedLogs()),
                EL1Actions.limitOrder(hip3Asset, true, 4_717_100_000_000, 1e8, false, EL1Actions.TIF_GTC, cloid)
            );

            // verifyOrderOnCore reads unified asset 110_107
            {
                EL1Read.Order memory openOrd = EL1Read.Order({
                    cloid: cloid,
                    oid: 88,
                    isBuy: true,
                    sz: 100_000,
                    limitPx: 471_710,
                    state: EL1Read.ORDER_STATE_OPEN,
                    status: EL1Read.STATUS_OPEN,
                    origSz: 100_000,
                    filledSz: 0,
                    statusHeight: 800
                });
                mockOrderByCloid(CORE_ACCOUNT, hip3Asset, cloid, true, openOrd, 800, 1_699_996_400_000);
                (bool working, EL1Read.Order memory gotOrd,,) = proto.verifyOrderOnCore(hip3Perp, cloid);
                assertTrue(working);
                assertEq(gotOrd.oid, 88);
            }

            // cancelLimitOrder encodes unified asset 110_107
            vm.recordLogs();
            proto.cancelLimitOrder{value: reserve}(hip3Perp, cloid, 2 gwei);
            assertEq(_lastIntentPayload(vm.getRecordedLogs()), EL1Actions.cancelByCloid(hip3Asset, cloid));
        }
    }

    function _lastIntentPayload(
        Vm.Log[] memory logs
    ) internal pure returns (bytes memory payload) {
        bytes32 sig = IEL1Write.Intent.selector;
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].topics.length > 0 && logs[i - 1].topics[0] == sig) {
                (,,,,,, payload) =
                    abi.decode(logs[i - 1].data, (uint256, uint256, bytes32, bytes32, address, uint64, bytes));
                return payload;
            }
        }
        revert("Intent log not found");
    }
}
