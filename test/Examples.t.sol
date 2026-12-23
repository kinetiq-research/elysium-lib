// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {QuickstartReader} from "../examples/QuickstartReader.sol";
import {QuickstartTrader} from "../examples/QuickstartTrader.sol";
import {EL1Read} from "../src/libraries/EL1Read.sol";
import {EL1Write} from "../src/libraries/el1write/EL1Write.sol";
import {FillStreamLib} from "../src/libraries/el1write/FillStreamLib.sol";
import {VerdictLib} from "../src/libraries/el1write/VerdictLib.sol";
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
        assertEq(submitter, bytes32(0));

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

        // 3. Deliver STOPPED (8) verdict signed by emit-time agent1 -> verified & stored as ProvisionalUnknown
        deliverVerdict(address(trader), AGENT_PK_1, intentId, 8, 601, 0);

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
}
