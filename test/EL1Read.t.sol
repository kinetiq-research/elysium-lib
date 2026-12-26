// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IEL1Read} from "../src/interfaces/IEL1Read.sol";
import {IElysiumDispatcher} from "../src/interfaces/IElysiumDispatcher.sol";
import {EL1Read} from "../src/libraries/EL1Read.sol";
import {EL1ReadTestBase} from "./helpers/EL1ReadTestBase.sol";

/// @dev External facade so tests can `try/catch` and bound gas on `internal` library functions.
contract EL1ReadCaller {
    function requireLive(
        uint64 maxAgeMs
    ) external view returns (uint64, uint64) {
        return EL1Read.requireLive(maxAgeMs);
    }

    function requireLiveWithGrace(uint64 maxAgeMs, uint64 graceSec) external view returns (uint64, uint64) {
        return EL1Read.requireLiveWithGrace(maxAgeMs, graceSec);
    }

    function status() external view returns (EL1Read.CoreStatus memory) {
        return EL1Read.status();
    }

    function coreBlock(
        uint64 pinsAgo
    ) external view returns (EL1Read.CoreSnapshot memory) {
        return EL1Read.coreBlock(pinsAgo);
    }

    function coreBlockAt(
        uint64 atHeight
    ) external view returns (EL1Read.CoreSnapshot memory) {
        return EL1Read.coreBlockAt(atHeight);
    }

    function blockTimeMs() external view returns (uint64) {
        return EL1Read.blockTimeMs();
    }

    function tryRead(
        address atAddr,
        bytes memory input,
        uint256 maxOutput
    ) external view returns (bool ok, bytes memory out) {
        return EL1Read.tryRead(atAddr, input, maxOutput);
    }

    function readLive(
        address atAddr,
        bytes memory input,
        uint256 maxOutput,
        uint64 maxCoreAgeMs
    ) external view returns (bytes memory) {
        return EL1Read.read(atAddr, input, maxOutput, maxCoreAgeMs);
    }

    function markPx(
        uint32 index
    ) external view returns (uint64) {
        return EL1Read.markPx(index);
    }

    function bbo(
        uint32 asset
    ) external view returns (EL1Read.Bbo memory) {
        return EL1Read.bbo(asset);
    }

    function l2Book(uint32 asset, uint8 side, uint64 page) external view returns (EL1Read.Level[] memory) {
        return EL1Read.l2Book(asset, side, page);
    }

    function tryL2Book(uint32 asset, uint8 side, uint64 page) external view returns (bool, EL1Read.Level[] memory) {
        return EL1Read.tryL2Book(asset, side, page);
    }

    function userFills(address user, uint64 page) external view returns (EL1Read.Fill[] memory) {
        return EL1Read.userFills(user, page);
    }

    function openOrders(
        address user,
        uint32 asset,
        uint16 limit
    ) external view returns (EL1Read.Order[] memory, uint64, bool) {
        return EL1Read.openOrders(user, asset, limit);
    }

    function userOpenOrders(
        address user,
        uint32 start,
        uint16 limit
    ) external view returns (EL1Read.OpenOrder[] memory, uint64, uint32) {
        return EL1Read.userOpenOrders(user, start, limit);
    }

    function markPxAt(uint32 index, uint64 height) external view returns (uint64) {
        return EL1Read.markPxAt(index, height);
    }

    function at(
        address readAddr,
        uint64 height,
        bytes memory input,
        uint256 maxInnerOutput
    ) external view returns (bytes memory) {
        return EL1Read.at(readAddr, height, input, maxInnerOutput);
    }

    function priceRange(
        uint8 kind,
        uint32 index,
        uint64 from,
        uint64 to
    ) external view returns (EL1Read.Point[] memory) {
        return EL1Read.priceRange(kind, index, from, to);
    }

    function bboRange(uint32 asset, uint64 from, uint64 to) external view returns (EL1Read.BboPoint[] memory) {
        return EL1Read.bboRange(asset, from, to);
    }
}

contract EL1ReadTest is EL1ReadTestBase {
    EL1ReadCaller internal caller;

    address internal constant USER = address(0xBEEF);
    address internal constant VAULT = address(0xCAFE);
    address internal constant VALIDATOR = address(0xD00D);
    address internal constant BUILDER = address(0xB11D);

    function setUp() public override {
        super.setUp();
        vm.warp(1_700_000_000);
        vm.roll(1_000);
        caller = new EL1ReadCaller();
    }

    function test_hyperEvmFixedSizeReads() public {
        pinLive(555);

        EL1Read.Position memory pos = EL1Read.Position(-125_000, 9_500_000, -10_000, 10, true);
        mockPosition(USER, 4, pos);
        assertEq(abi.encode(EL1Read.position(USER, 4)), abi.encode(pos));
        assertEq(abi.encode(pos).length, EL1Read.OUT_POSITION);

        mockPosition2(USER, 100_004, pos);
        assertEq(abi.encode(EL1Read.position2(USER, 100_004)), abi.encode(pos));

        EL1Read.SpotBalance memory bal = EL1Read.SpotBalance(1_000_000, 250_000, 999_000);
        mockSpotBalance(USER, 0, bal);
        assertEq(abi.encode(EL1Read.spotBalance(USER, 0)), abi.encode(bal));
        assertEq(abi.encode(bal).length, EL1Read.OUT_SPOT_BALANCE);

        EL1Read.UserVaultEquity memory eq = EL1Read.UserVaultEquity(5_000_000, 1_700_086_400);
        mockUserVaultEquity(USER, VAULT, eq);
        assertEq(abi.encode(EL1Read.userVaultEquity(USER, VAULT)), abi.encode(eq));
        assertEq(abi.encode(eq).length, EL1Read.OUT_USER_VAULT_EQUITY);

        mockWithdrawable(USER, 42_000_000);
        assertEq(EL1Read.withdrawable(USER).withdrawable, 42_000_000);

        EL1Read.DelegatorSummary memory dSum = EL1Read.DelegatorSummary(100, 20, 5, 1);
        mockDelegatorSummary(USER, dSum);
        assertEq(abi.encode(EL1Read.delegatorSummary(USER)), abi.encode(dSum));
        assertEq(abi.encode(dSum).length, EL1Read.OUT_DELEGATOR_SUMMARY);

        mockMarkPx(0, 65_000_000);
        mockOraclePx(0, 65_010_000);
        mockSpotPx(1, 2_500_000);
        assertEq(EL1Read.markPx(0), 65_000_000);
        assertEq(EL1Read.oraclePx(0), 65_010_000);
        assertEq(EL1Read.spotPx(1), 2_500_000);
        assertEq(EL1Read.l1BlockNumber(), 555);

        mockBbo(0, 64_999_000, 65_001_000);
        EL1Read.Bbo memory b = EL1Read.bbo(0);
        assertEq(b.bid, 64_999_000);
        assertEq(b.ask, 65_001_000);
        assertEq(abi.encode(b).length, EL1Read.OUT_BBO);

        EL1Read.AccountMarginSummary memory margin = EL1Read.AccountMarginSummary(100_000, 25_000, 80_000, 95_000);
        mockAccountMarginSummary(0, USER, margin);
        assertEq(abi.encode(EL1Read.accountMarginSummary(0, USER)), abi.encode(margin));
        assertEq(abi.encode(margin).length, EL1Read.OUT_ACCOUNT_MARGIN_SUMMARY);

        mockCoreUserExists(USER, true);
        assertTrue(EL1Read.coreUserExists(USER));

        EL1Read.BorrowLendUserTokenState memory blUser =
            EL1Read.BorrowLendUserTokenState(EL1Read.BasisAndValue(10, 100), EL1Read.BasisAndValue(20, 200));
        mockBorrowLendUserState(USER, 0, blUser);
        assertEq(abi.encode(EL1Read.borrowLendUserState(USER, 0)), abi.encode(blUser));
        assertEq(abi.encode(blUser).length, EL1Read.OUT_BORROW_LEND_USER_STATE);

        EL1Read.BorrowLendReserveState memory blRes =
            EL1Read.BorrowLendReserveState(500, 350, 1_000_000, 7_000, 1_000_000, 8_000, 900_000, 630_000);
        mockBorrowLendReserveState(0, blRes);
        assertEq(abi.encode(EL1Read.borrowLendReserveState(0)), abi.encode(blRes));
        assertEq(abi.encode(blRes).length, EL1Read.OUT_BORROW_LEND_RESERVE_STATE);

        EL1Read.OutcomeStatus memory os = EL1Read.OutcomeStatus(2, 100_000_000, 7);
        mockOutcomeStatus(12, os);
        assertEq(abi.encode(EL1Read.outcomeStatus(12)), abi.encode(os));
        assertEq(abi.encode(os).length, EL1Read.OUT_OUTCOME_STATUS);
    }

    function test_hyperEvmDynamicReads() public {
        EL1Read.Delegation[] memory dels = new EL1Read.Delegation[](2);
        dels[0] = EL1Read.Delegation(VALIDATOR, 1_000, 1_700_001_000);
        dels[1] = EL1Read.Delegation(VAULT, 2_000, 1_700_002_000);
        mockDelegations(USER, dels);
        assertEq(abi.encode(EL1Read.delegations(USER)), abi.encode(dels));

        EL1Read.PerpAssetInfo memory pInfo = EL1Read.PerpAssetInfo("BTC", 1, 5, 50, false);
        mockPerpAssetInfo(0, pInfo);
        assertEq(abi.encode(EL1Read.perpAssetInfo(0)), abi.encode(pInfo));

        EL1Read.SpotInfo memory sInfo = EL1Read.SpotInfo("HYPE/USDC", [uint64(150), uint64(0)]);
        mockSpotInfo(107, sInfo);
        assertEq(abi.encode(EL1Read.spotInfo(107)), abi.encode(sInfo));

        uint64[] memory spots = new uint64[](2);
        spots[0] = 107;
        spots[1] = 108;
        EL1Read.TokenInfo memory tInfo = EL1Read.TokenInfo("HYPE", spots, 1_000, USER, VAULT, 2, 8, 10);
        mockTokenInfo(150, tInfo);
        assertEq(abi.encode(EL1Read.tokenInfo(150)), abi.encode(tInfo));

        EL1Read.UserBalance[] memory nonCirc = new EL1Read.UserBalance[](1);
        nonCirc[0] = EL1Read.UserBalance(VAULT, 500_000);
        EL1Read.TokenSupply memory tSup = EL1Read.TokenSupply(1_000_000, 900_000, 400_000, 100_000, nonCirc);
        mockTokenSupply(150, tSup);
        assertEq(abi.encode(EL1Read.tokenSupply(150)), abi.encode(tSup));
    }

    function test_elysiumDispatcherReadsAndFunding() public {
        mockDispatcherAt(EL1Read.MARK_PX, 100, abi.encode(uint32(4)), abi.encode(uint64(3_200_000)));
        mockDispatcherAt(EL1Read.ORACLE_PX, 100, abi.encode(uint32(4)), abi.encode(uint64(3_201_000)));
        mockDispatcherAt(EL1Read.SPOT_PX, 100, abi.encode(uint32(1)), abi.encode(uint64(25_000)));
        mockDispatcherAt(EL1Read.BBO, 100, abi.encode(uint32(4)), abi.encode(EL1Read.Bbo(3_199_000, 3_201_000)));

        assertEq(EL1Read.markPxAt(4, 100), 3_200_000);
        assertEq(EL1Read.oraclePxAt(4, 100), 3_201_000);
        assertEq(EL1Read.spotPxAt(1, 100), 25_000);
        EL1Read.Bbo memory histBbo = EL1Read.bboAt(4, 100);
        assertEq(histBbo.bid, 3_199_000);
        assertEq(histBbo.ask, 3_201_000);

        bytes memory raw = EL1Read.at(EL1Read.MARK_PX, 100, abi.encode(uint32(4)), 32);
        assertEq(abi.decode(raw, (uint64)), 3_200_000);

        // 0x8EF funding reads
        EL1Read.Funding memory latest = EL1Read.Funding({rate: 125_000, timeMs: 1_700_000_000_000, height: 888});
        assertEq(abi.encode(latest).length, EL1Read.OUT_FUNDING);
        mockFundingRate(0, latest);
        assertEq(abi.encode(EL1Read.fundingRate(0)), abi.encode(latest));

        mockFundingInfo(0, bytes32("BTC"), 10, 25, 888);
        (bytes32 coin, uint64 first, uint64 next, uint64 fHeight) = EL1Read.fundingInfo(0);
        assertEq(coin, bytes32("BTC"));
        assertEq(first, 10);
        assertEq(next, 25);
        assertEq(fHeight, 888);

        EL1Read.Funding[] memory payments = new EL1Read.Funding[](10);
        for (uint64 i = 0; i < 10; i++) {
            payments[i] = EL1Read.Funding({
                rate: -int64(i + 1) * 10_000,
                timeMs: 1_700_000_000_000 + i * 3_600_000,
                height: 800 + i
            });
        }
        assertEq(abi.encode(payments).length, EL1Read.OUT_FUNDING_HISTORY_PAGE);
        mockFundingHistory(0, 1, payments);
        EL1Read.Funding[] memory gotFh = EL1Read.fundingHistory(0, 1);
        assertEq(gotFh.length, 10);
        assertEq(gotFh[9].rate, -100_000);

        EL1Read.Anchor memory fAnchor = EL1Read.Anchor(888, keccak256("funding"), 86_400_000, 1_000, 1_699_913_600_000);
        mockFundingAnchor(fAnchor);
        assertEq(abi.encode(EL1Read.fundingAnchor()), abi.encode(fAnchor));
    }

    function test_elysiumBookFillsOrdersAndRanges() public {
        mockL2BookInfo(0, 1, 5, 20, 15);
        (uint8 pxDec, uint8 szDec, uint64 bids, uint64 asks) = EL1Read.l2BookInfo(0);
        assertEq(pxDec, 1);
        assertEq(szDec, 5);
        assertEq(bids, 20);
        assertEq(asks, 15);

        EL1Read.Level[] memory levels = new EL1Read.Level[](20);
        for (uint64 i = 0; i < 20; i++) {
            levels[i] = EL1Read.Level(65_000 - i, 100 + i, 3);
        }
        assertEq(abi.encode(levels).length, EL1Read.OUT_L2_BOOK_PAGE);
        mockL2Book(0, EL1Read.BOOK_SIDE_BID, 0, levels);
        EL1Read.Level[] memory gotLevels = EL1Read.l2Book(0, EL1Read.BOOK_SIDE_BID, 0);
        assertEq(gotLevels.length, 20);
        assertEq(gotLevels[0].px, 65_000);

        EL1Read.Fill[] memory fills = new EL1Read.Fill[](10);
        for (uint256 i = 0; i < 10; i++) {
            fills[i] = EL1Read.Fill({
                asset: 0,
                px: 650_000,
                sz: 100_000,
                isBuy: true,
                time: 1_700_000_000_000,
                startPosition: 0,
                dir: EL1Read.DIR_OPEN_LONG,
                closedPnl: 0,
                hash: keccak256(abi.encode(i)),
                oid: uint64(i + 1),
                crossed: true,
                fee: 1_500,
                tid: uint64(100 + i),
                feeToken: 0,
                twapId: 0,
                cloid: uint128(i + 10),
                builderFee: 200,
                liquidatedUser: address(0),
                builder: BUILDER,
                deployerFee: 50
            });
        }
        assertEq(abi.encode(fills).length, EL1Read.OUT_FILLS_PAGE);
        assertEq(EL1Read.OUT_FILLS_PAGE, 6_464);
        mockUserFills(USER, 0, fills);
        EL1Read.Fill[] memory gotFills = EL1Read.userFills(USER, 0);
        assertEq(gotFills.length, 10);
        assertEq(gotFills[0].builder, BUILDER);
        assertEq(gotFills[0].deployerFee, 50);
        mockUserTwapSliceFills(USER, 0, fills);
        assertEq(EL1Read.userTwapSliceFills(USER, 0).length, 10);

        mockUserFillsInfo(USER, 0, 10, 0, 2, 777);
        (uint64 f0, uint64 f1, uint64 tf0, uint64 tf1, uint64 fHeight) = EL1Read.userFillsInfo(USER);
        assertEq(f0, 0);
        assertEq(f1, 10);
        assertEq(tf0, 0);
        assertEq(tf1, 2);
        assertEq(fHeight, 777);

        EL1Read.Anchor memory anchor = EL1Read.Anchor(777, keccak256("a"), 86_400_000, 500, 1_699_913_600_000);
        assertEq(abi.encode(anchor).length, EL1Read.OUT_ANCHOR);
        mockFillsAnchor(anchor);
        assertEq(abi.encode(EL1Read.fillsAnchor()), abi.encode(anchor));

        EL1Read.OrderStatus[] memory statuses = new EL1Read.OrderStatus[](10);
        for (uint256 i = 0; i < 10; i++) {
            statuses[i] = EL1Read.OrderStatus({
                asset: 0,
                isBuy: true,
                limitPx: 650_000,
                sz: 100_000,
                origSz: 100_000,
                oid: uint64(i + 1),
                timestamp: 1_700_000_000_000,
                statusTimestamp: 1_700_000_000_100,
                status: EL1Read.STATUS_OPEN,
                orderType: bytes32("Limit"),
                tif: EL1Read.TIF_GTC,
                reduceOnly: false,
                cloid: uint128(i + 1),
                isTrigger: false,
                triggerPx: 0,
                triggerCondition: bytes32(0),
                isPositionTpsl: false,
                height: 777
            });
        }
        assertEq(abi.encode(statuses).length, EL1Read.OUT_ORDER_STATUSES_PAGE);
        mockUserOrderStatuses(USER, 0, statuses);
        assertEq(EL1Read.userOrderStatuses(USER, 0).length, 10);

        mockUserOrderStatusesInfo(USER, 5, 15);
        (uint64 sFirst, uint64 sNext) = EL1Read.userOrderStatusesInfo(USER);
        assertEq(sFirst, 5);
        assertEq(sNext, 15);

        mockOrderStatusByOid(USER, 42, true, 9);
        (bool foundOid, uint64 seqOid) = EL1Read.orderStatusByOid(USER, 42);
        assertTrue(foundOid);
        assertEq(seqOid, 9);

        mockOrderStatusByCloid(USER, 99, true, 10);
        (bool foundCloid, uint64 seqCloid) = EL1Read.orderStatusByCloid(USER, 99);
        assertTrue(foundCloid);
        assertEq(seqCloid, 10);

        mockOrderStatusesAnchor(anchor);
        assertEq(abi.encode(EL1Read.orderStatusesAnchor()), abi.encode(anchor));

        EL1Read.Order memory ord = EL1Read.Order({
            cloid: 99,
            oid: 42,
            isBuy: true,
            sz: 50_000,
            limitPx: 650_000,
            state: EL1Read.ORDER_STATE_OPEN,
            status: EL1Read.STATUS_OPEN,
            origSz: 100_000,
            filledSz: 50_000,
            statusHeight: 777
        });
        assertEq(abi.encode(true, ord, uint64(777), uint64(1_699_996_400_000)).length, EL1Read.OUT_ORDER_BY_CLOID);
        mockOrderByCloid(USER, 0, 99, true, ord, 777, 1_699_996_400_000);
        (bool working, EL1Read.Order memory gotOrd, uint64 oHeight, uint64 sinceMs) = EL1Read.orderByCloid(USER, 0, 99);
        assertTrue(working);
        assertEq(abi.encode(gotOrd), abi.encode(ord));
        assertEq(oHeight, 777);
        assertEq(sinceMs, 1_699_996_400_000);

        EL1Read.Order[] memory openArr = new EL1Read.Order[](2);
        openArr[0] = ord;
        openArr[1] = ord;
        mockOpenOrders(USER, 0, 48, openArr, 777, false);
        (EL1Read.Order[] memory gotOpen, uint64 openH, bool trunc) = EL1Read.openOrders(USER, 0, 48);
        assertEq(gotOpen.length, 2);
        assertEq(openH, 777);
        assertFalse(trunc);

        EL1Read.OpenOrder[] memory userOpenArr = new EL1Read.OpenOrder[](1);
        userOpenArr[0] = EL1Read.OpenOrder(0, ord);
        mockUserOpenOrders(USER, 0, 40, userOpenArr, 777, 1);
        (EL1Read.OpenOrder[] memory gotUserOpen, uint64 uoH, uint32 total) = EL1Read.userOpenOrders(USER, 0, 40);
        assertEq(gotUserOpen.length, 1);
        assertEq(uoH, 777);
        assertEq(total, 1);

        EL1Read.Point[] memory pts = new EL1Read.Point[](3);
        pts[0] = EL1Read.Point(100, 775, 1_700_000_000_000);
        pts[1] = EL1Read.Point(101, 776, 1_700_000_000_100);
        pts[2] = EL1Read.Point(102, 777, 1_700_000_000_200);
        mockPriceRange(EL1Read.PRICE_KIND_MARK, 0, 775, 777, pts);
        EL1Read.Point[] memory gotPts = EL1Read.priceRange(EL1Read.PRICE_KIND_MARK, 0, 775, 777);
        assertEq(gotPts.length, 3);
        assertEq(gotPts[2].value, 102);

        EL1Read.BboPoint[] memory bPts = new EL1Read.BboPoint[](2);
        bPts[0] = EL1Read.BboPoint(99, 101, 776, 1_700_000_000_100);
        bPts[1] = EL1Read.BboPoint(100, 102, 777, 1_700_000_000_200);
        mockBboRange(0, 776, 777, bPts);
        EL1Read.BboPoint[] memory gotBPts = EL1Read.bboRange(0, 776, 777);
        assertEq(gotBPts.length, 2);
        assertEq(gotBPts[1].ask, 102);

        // Invalid ranges revert locally before staticcall
        vm.expectRevert(abi.encodeWithSelector(EL1Read.InvalidHistoryRange.selector, uint64(778), uint64(777)));
        caller.priceRange(EL1Read.PRICE_KIND_MARK, 0, 778, 777);

        vm.expectRevert(abi.encodeWithSelector(EL1Read.InvalidHistoryRange.selector, uint64(0), uint64(100)));
        caller.bboRange(0, 0, 100);
    }

    function test_failedReadBurnsOnlyCappedGasAndRevertsReadFailed() public {
        uint256 before = gasleft();
        try caller.markPx{gas: 1_000_000}(99) {
            fail();
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(EL1Read.ReadFailed.selector, EL1Read.MARK_PX, abi.encode(uint32(99))));
        }
        assertLt(before - gasleft(), 50_000);
    }

    function test_gasStarvationRevertsInsteadOfReturningFalse() public {
        // L2_BOOK page (1,984 B) needs ~69,640 gas; forwarding 35,000 gas must revert ReadFailed, not return ok=false.
        EL1Read.Level[] memory levels = new EL1Read.Level[](1);
        levels[0] = EL1Read.Level(65_000, 10, 1);
        mockL2Book(0, EL1Read.BOOK_SIDE_BID, 0, levels);
        bytes memory input = abi.encode(uint32(0), EL1Read.BOOK_SIDE_BID, uint64(0));

        vm.expectRevert(abi.encodeWithSelector(EL1Read.ReadFailed.selector, EL1Read.L2_BOOK, input));
        caller.tryL2Book{gas: 35_000}(0, EL1Read.BOOK_SIDE_BID, 0);

        // With ample gas, the same call succeeds.
        (bool ok, EL1Read.Level[] memory got) = caller.tryL2Book{gas: 300_000}(0, EL1Read.BOOK_SIDE_BID, 0);
        assertTrue(ok);
        assertEq(got.length, 1);
    }

    function test_readCostRevertRevertsAndShortQuoteReturnsFalse() public {
        bytes memory input = abi.encode(uint32(0));
        bytes memory quoteCall = abi.encodeCall(IEL1Read.readCost, (EL1Read.MARK_PX, uint64(32), uint64(32)));

        // If 0xE15.readCost reverts, tryRead must revert ReadFailed.
        vm.mockCallRevert(EL1Read.CORE_ADDRESS, quoteCall, bytes("quote failed"));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.ReadFailed.selector, EL1Read.MARK_PX, input));
        caller.tryRead(EL1Read.MARK_PX, input, 32);

        // If 0xE15.readCost returns wrong-length bytes (e.g. 32 B), tryRead returns (false, "").
        vm.mockCall(EL1Read.CORE_ADDRESS, quoteCall, abi.encode(uint256(42)));
        (bool ok, bytes memory out) = caller.tryRead(EL1Read.MARK_PX, input, 32);
        assertFalse(ok);
        assertEq(out.length, 0);
    }

    function test_malformedRepliesRevertMalformedReply() public {
        // 1. Static read returning 64 B instead of 32 B
        vm.mockCall(EL1Read.MARK_PX, abi.encode(uint32(0)), new bytes(64));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.MARK_PX, 64));
        caller.markPx(0);

        // 2. Static 64 B read returning 32 B zero placeholder
        vm.mockCall(EL1Read.BBO, abi.encode(uint32(0)), new bytes(32));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.BBO, 32));
        caller.bbo(0);

        // 3. Array read returning 32 B zero placeholder
        vm.mockCall(EL1Read.L2_BOOK, abi.encode(uint32(0), uint8(0), uint64(0)), new bytes(32));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.L2_BOOK, 32));
        caller.l2Book(0, 0, 0);

        // 4. Array read with non-canonical offset (offset == 64 instead of 32)
        bytes memory badArr = abi.encode(uint256(64), uint256(0));
        vm.mockCall(EL1Read.USER_FILLS, abi.encode(USER, uint64(0)), badArr);
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.USER_FILLS, 64));
        caller.userFills(USER, 0);

        // 5. Order tuple returning 96 B zero placeholder
        vm.mockCall(EL1Read.OPEN_ORDERS, abi.encode(USER, uint32(0), uint16(10)), new bytes(96));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.OPEN_ORDERS, 96));
        caller.openOrders(USER, 0, 10);

        // 6. Order tuple with wrong offset (offset == 32 instead of 96)
        bytes memory badTuple = abi.encode(uint256(32), uint256(777), uint256(0), uint256(0));
        vm.mockCall(EL1Read.USER_OPEN_ORDERS, abi.encode(USER, uint32(0), uint16(10)), badTuple);
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.USER_OPEN_ORDERS, 128));
        caller.userOpenOrders(USER, 0, 10);

        // 7. Dispatcher `at()` returning non-canonical inner length / wrong outer length
        bytes memory atCall =
            abi.encodeCall(IElysiumDispatcher.at, (EL1Read.MARK_PX, uint64(100), abi.encode(uint32(0))));
        vm.mockCall(EL1Read.DISPATCHER, atCall, new bytes(32));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.DISPATCHER, 32));
        caller.markPxAt(0, 100);

        // Generic `at()` rejects bad offset
        vm.mockCall(EL1Read.DISPATCHER, atCall, abi.encode(uint256(64), uint256(0)));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.MalformedReply.selector, EL1Read.DISPATCHER, 64));
        caller.at(EL1Read.MARK_PX, 100, abi.encode(uint32(0)), 32);
    }

    function test_unavailableMissReturnsFalseOnTryReadAndRevertsOnStrict() public {
        bytes memory input = abi.encode(uint32(7));
        mockUnavailable(EL1Read.MARK_PX, input, EL1Read.UNAVAILABLE_NOT_SUPPLIED);
        (bool ok, bytes memory out) = EL1Read.tryRead(EL1Read.MARK_PX, input, EL1Read.OUT_UINT64);
        assertFalse(ok);
        assertGt(out.length, 0);

        (bool okTry, uint64 pxTry) = EL1Read.tryMarkPx(7);
        assertFalse(okTry);
        assertEq(pxTry, 0);

        vm.expectRevert(abi.encodeWithSelector(EL1Read.ReadFailed.selector, EL1Read.MARK_PX, input));
        caller.markPx(7);
    }

    function test_emptyReturndataOnCodelessAddressFailsClosed() public {
        vm.etch(EL1Read.MARK_PX, "");
        bytes memory input = abi.encode(uint32(1));
        (bool ok, bytes memory out) = EL1Read.tryRead(EL1Read.MARK_PX, input, EL1Read.OUT_UINT64);
        assertFalse(ok);
        assertEq(out.length, 0);

        vm.expectRevert(abi.encodeWithSelector(EL1Read.ReadFailed.selector, EL1Read.MARK_PX, input));
        caller.markPx(1);
    }

    function test_livenessGracePeriodReadLiveAndBlockTimeMs() public {
        assertEq(caller.blockTimeMs(), uint64(block.timestamp) * 1_000);
        MOCK_CORE.setBlockTimeMs(uint64(block.timestamp) * 1_000 + 450);
        assertEq(caller.blockTimeMs(), uint64(block.timestamp) * 1_000 + 450);

        mockMarkPx(0, 65_000_000);
        vm.expectRevert(
            abi.encodeWithSelector(IEL1Read.NotLive.selector, EL1Read.LAGGING, uint64(block.timestamp * 1_000))
        );
        caller.requireLive(2_000);

        vm.expectRevert(
            abi.encodeWithSelector(IEL1Read.NotLive.selector, EL1Read.LAGGING, uint64(block.timestamp * 1_000))
        );
        caller.readLive(EL1Read.MARK_PX, abi.encode(uint32(0)), 32, 2_000);

        pinLive(100);
        (uint64 h, uint64 ts) = caller.requireLive(2_000);
        assertEq(h, 100);
        assertEq(ts, uint64(block.timestamp) * 1_000);
        assertEq(abi.decode(caller.readLive(EL1Read.MARK_PX, abi.encode(uint32(0)), 32, 2_000), (uint64)), 65_000_000);
        (h, ts) = caller.requireLiveWithGrace(2_000, 3_600);
        assertEq(h, 100);

        pinAt(101, uint64(block.timestamp) * 1_000 + 3_000);
        EL1Read.CoreStatus memory st = caller.status();
        assertEq(st.status, EL1Read.LIVE);
        assertEq(st.coreAgeMs, 0);
        assertEq(st.coreHeight, 101);

        vm.warp(block.timestamp + 6);
        st = caller.status();
        assertEq(st.status, EL1Read.LAGGING);
        assertEq(st.coreAgeMs, 3_000);
        vm.expectRevert(abi.encodeWithSelector(EL1Read.CoreNotLive.selector, EL1Read.LAGGING, uint64(3_000)));
        caller.requireLiveWithGrace(2_000, 3_600);

        MOCK_CORE.setOutage(EL1Read.REASON_HALTED, uint64(block.timestamp));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.CoreNotLive.selector, EL1Read.HALTED, uint64(3_000)));
        caller.requireLiveWithGrace(2_000, 3_600);

        MOCK_CORE.setOutage(EL1Read.REASON_UNAVAILABLE, uint64(block.timestamp));
        vm.expectRevert(abi.encodeWithSelector(EL1Read.CoreNotLive.selector, EL1Read.DOWN, uint64(3_000)));
        caller.requireLiveWithGrace(2_000, 3_600);

        uint64 recoveredAt = uint64(block.timestamp);
        pinLive(102);
        vm.expectRevert(
            abi.encodeWithSelector(EL1Read.GracePeriodNotOver.selector, recoveredAt, uint256(recoveredAt) + 3_600)
        );
        caller.requireLiveWithGrace(2_000, 3_600);

        vm.warp(block.timestamp + 3_600);
        pinLive(103);
        (h,) = caller.requireLiveWithGrace(2_000, 3_600);
        assertEq(h, 103);
    }

    function test_snapshotsAndResetEpoch() public {
        pinAt(100, uint64(block.timestamp) * 1_000);
        vm.roll(block.number + 1);
        pinAt(105, uint64(block.timestamp) * 1_000);
        vm.roll(block.number + 1);
        pinAt(110, uint64(block.timestamp) * 1_000);

        assertEq(caller.coreBlock(0).height, 110);
        assertEq(caller.coreBlock(0).epoch, 0);
        assertEq(caller.coreBlock(1).height, 105);
        assertEq(caller.coreBlockAt(107).height, 105);
        assertEq(caller.coreBlockAt(110).height, 110);

        vm.expectRevert(abi.encodeWithSelector(IEL1Read.NotAvailable.selector, uint64(111)));
        caller.coreBlockAt(111);

        MOCK_CORE.resetPins(false);
        vm.expectRevert(IEL1Read.NotPinned.selector);
        caller.coreBlock(0);

        pinAt(110, uint64(block.timestamp) * 1_000);
        assertEq(caller.coreBlock(0).epoch, 3);
    }

    function test_readCostAndLiveGasHelper() public {
        (uint64 gas, uint64 cdGas) = EL1Read.readCost(EL1Read.MARK_PX, 32, 32);
        assertEq(gas, 3_112);
        assertEq(cdGas, 2_112);

        // 32-byte floor on outputLen < 32
        (gas, cdGas) = EL1Read.readCost(EL1Read.MARK_PX, 32, 0);
        assertEq(gas, 3_112);
        assertEq(cdGas, 1_056);

        (gas, cdGas) = EL1Read.readCost(EL1Read.L1_BLOCK_NUMBER, 0, 32);
        assertEq(gas, 2_056);
        assertEq(cdGas, 0);

        MOCK_CORE.setReadGas(2_000, 65);
        (gas, cdGas) = EL1Read.readCost(EL1Read.MARK_PX, 32, 32);
        assertEq(gas, 2_000 + 65 * 64);
        assertEq(cdGas, 65 * 64);

        // Typed reads query live 0xE15.readCost automatically and keep working after setReadGas
        mockMarkPx(5, 88_888);
        assertEq(caller.markPx(5), 88_888);
    }

    function test_historyPageHelper() public pure {
        assertEq(EL1Read.historyPage(0), 0);
        assertEq(EL1Read.historyPage(9), 0);
        assertEq(EL1Read.historyPage(10), 1);
        assertEq(EL1Read.historyPage(25), 2);
    }

    function test_fillHistories_0_1_2_and_10_independentRows() public {
        uint256[4] memory counts = [uint256(0), 1, 2, 10];
        for (uint256 c = 0; c < counts.length; c++) {
            uint256 n = counts[c];
            EL1Read.Fill[] memory regular = _independentFills(n, 0);
            EL1Read.Fill[] memory twap = _independentFills(n, 1_000);

            assertEq(abi.encode(regular).length, 64 + 640 * n);
            assertEq(abi.encode(twap).length, 64 + 640 * n);

            mockUserFills(USER, uint64(c), regular);
            mockUserTwapSliceFills(USER, uint64(c), twap);

            EL1Read.Fill[] memory gotRegular = EL1Read.userFills(USER, uint64(c));
            EL1Read.Fill[] memory gotTwap = EL1Read.userTwapSliceFills(USER, uint64(c));
            (bool okReg, EL1Read.Fill[] memory tryReg) = EL1Read.tryUserFills(USER, uint64(c));
            (bool okTwap, EL1Read.Fill[] memory tryTwap) = EL1Read.tryUserTwapSliceFills(USER, uint64(c));

            assertTrue(okReg && okTwap);
            assertEq(gotRegular.length, n);
            assertEq(gotTwap.length, n);
            assertEq(abi.encode(gotRegular), abi.encode(regular));
            assertEq(abi.encode(tryReg), abi.encode(regular));
            assertEq(abi.encode(gotTwap), abi.encode(twap));
            assertEq(abi.encode(tryTwap), abi.encode(twap));

            // Spot-check row 1 (when n >= 2) so any 18-vs-20 word stride mismatch immediately fails.
            if (n >= 2) {
                assertEq(gotRegular[1].asset, 42);
                assertEq(gotRegular[1].sz, 77);
                assertEq(gotRegular[1].builder, address(uint160(0xB100 + 1)));
                assertEq(gotRegular[1].deployerFee, -11);

                assertEq(gotTwap[1].asset, 1_042);
                assertEq(gotTwap[1].sz, 1_077);
                assertEq(gotTwap[1].builder, address(uint160(0xB100 + 1_001)));
                assertEq(gotTwap[1].deployerFee, -1_011);
            }
        }
    }

    function test_requireLiveWithGrace_rejectsUnpinnedZeroCoreHeight() public {
        vm.mockCall(
            EL1Read.CORE_ADDRESS,
            abi.encodeCall(IEL1Read.status, ()),
            abi.encode(EL1Read.LIVE, uint8(0), uint64(0), uint64(0), uint64(0), uint64(0), uint64(0), uint64(1))
        );
        vm.expectRevert(abi.encodeWithSelector(EL1Read.CoreNotLive.selector, EL1Read.LIVE, uint64(0)));
        caller.requireLiveWithGrace(2_000, 3_600);
    }

    function _independentFills(uint256 count, uint256 salt) private pure returns (EL1Read.Fill[] memory fills) {
        fills = new EL1Read.Fill[](count);
        for (uint256 i = 0; i < count; i++) {
            uint256 k = salt + i;
            fills[i] = EL1Read.Fill({
                asset: uint32(41 + k),
                px: uint64(650_000 + k * 13),
                sz: uint64(76 + k),
                isBuy: (i % 2) == 0,
                time: uint64(1_700_000_000_000 + k * 100),
                startPosition: int128(int256(k * 50) - 25),
                dir: (i % 2) == 0 ? EL1Read.DIR_OPEN_LONG : EL1Read.DIR_CLOSE_LONG,
                closedPnl: int64(int256(k * 7) - 3),
                hash: keccak256(abi.encode("fill", k)),
                oid: uint64(10 + k),
                crossed: (i % 2) == 1,
                fee: int64(int256(1_500 + k)),
                tid: uint64(500 + k),
                feeToken: uint64(k % 5),
                twapId: salt == 0 ? 0 : uint64(900 + i),
                cloid: uint128(10_000 + k),
                builderFee: int64(int256(200 + k)),
                liquidatedUser: (i % 3 == 0) ? address(uint160(0xDEAD0000 + k)) : address(0),
                builder: address(uint160(0xB100 + k)),
                deployerFee: -int64(int256(10 + k))
            });
        }
    }
}
