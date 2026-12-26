// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ElysiumTokenLib} from "../src/libraries/ElysiumTokenLib.sol";
import {EL1Read} from "../src/libraries/EL1Read.sol";
import {EL1ReadTestBase} from "./helpers/EL1ReadTestBase.sol";

/// @dev External facade for testing revert conditions on `internal` `ElysiumTokenLib` helpers.
contract ElysiumTokenLibConversionsCaller {
    function evmToCoreWei(uint32 coreToken, uint256 evmAmount) external view returns (uint64) {
        return ElysiumTokenLib.evmToCoreWei(coreToken, evmAmount);
    }

    function coreWeiToEvm(uint32 coreToken, uint64 coreWei) external view returns (uint256) {
        return ElysiumTokenLib.coreWeiToEvm(coreToken, coreWei);
    }

    function szToCoreWei(uint32 coreToken, uint64 sz) external view returns (uint64) {
        return ElysiumTokenLib.szToCoreWei(coreToken, sz);
    }

    function coreWeiToSz(uint32 coreToken, uint64 coreWei) external view returns (uint64) {
        return ElysiumTokenLib.coreWeiToSz(coreToken, coreWei);
    }

    function perpToUsdcWei(
        uint64 perpAmount
    ) external pure returns (uint64) {
        return ElysiumTokenLib.perpToUsdcWei(perpAmount);
    }

    function roundPxToTick1e8(
        uint64 px1e8,
        uint8 szDecimals,
        bool isSpotMarket,
        bool roundUp
    ) external pure returns (uint64) {
        return ElysiumTokenLib.roundPxToTick1e8(px1e8, szDecimals, isSpotMarket, roundUp);
    }

    function markPx1e8(
        uint32 perp
    ) external view returns (uint64) {
        return ElysiumTokenLib.markPx1e8(perp);
    }

    function spotPx1e8(
        uint32 spot
    ) external view returns (uint64) {
        return ElysiumTokenLib.spotPx1e8(spot);
    }

    function spotAssetId(
        uint32 spotIndex
    ) external pure returns (uint32) {
        return ElysiumTokenLib.spotAssetId(spotIndex);
    }

    function hip3PerpAssetId(uint32 dex, uint32 index) external pure returns (uint32) {
        return ElysiumTokenLib.hip3PerpAssetId(dex, index);
    }

    function outcomeSideAssetId(uint32 outcome, uint32 side) external pure returns (uint32) {
        return ElysiumTokenLib.outcomeSideAssetId(outcome, side);
    }

    function perpDex(
        uint32 perp
    ) external pure returns (uint32) {
        return ElysiumTokenLib.perpDex(perp);
    }

    function perpAsset(
        uint32 perp
    ) external pure returns (uint32) {
        return ElysiumTokenLib.perpAsset(perp);
    }

    function assetToPerp(
        uint32 asset
    ) external pure returns (uint32) {
        return ElysiumTokenLib.assetToPerp(asset);
    }

    function assetToSpot(
        uint32 asset
    ) external pure returns (uint32) {
        return ElysiumTokenLib.assetToSpot(asset);
    }

    function assetToOutcome(
        uint32 asset
    ) external pure returns (uint32, uint8) {
        return ElysiumTokenLib.assetToOutcome(asset);
    }

    function fillFeeDecimals(uint32 asset, uint8 feeWei) external pure returns (uint8) {
        return ElysiumTokenLib.fillFeeDecimals(asset, feeWei);
    }

    function fillPnlDecimals(uint32 asset, uint8 quoteWei) external pure returns (uint8) {
        return ElysiumTokenLib.fillPnlDecimals(asset, quoteWei);
    }

    function fillEndPosition(
        uint32 asset,
        int128 startPosition,
        uint64 sz,
        bool isBuy,
        uint8 szDecimals,
        uint8 baseWeiDecimals
    ) external pure returns (int128) {
        return ElysiumTokenLib.fillEndPosition(asset, startPosition, sz, isBuy, szDecimals, baseWeiDecimals);
    }
}

contract ElysiumTokenLibConversionsTest is EL1ReadTestBase {
    ElysiumTokenLibConversionsCaller internal caller;

    function setUp() public override {
        super.setUp();
        caller = new ElysiumTokenLibConversionsCaller();
    }

    // --------------------------------------------------------- EVM <-> Core wei

    function test_evmToCoreWeiAndBack_positiveZeroNegativeExtraDecimals() public {
        // 1. Positive extra decimals (e.g. PURR / KNTQ: weiDecimals=5 or 8, evmDecimals=18, extra=+10)
        EL1Read.TokenInfo memory pos = _tokenInfo(address(0x1111), 2, 8, 10);
        mockTokenInfo(1, pos);
        assertEq(ElysiumTokenLib.evmToCoreWei(uint32(1), 1.5 ether), 150_000_000);
        // Sub-Core-wei dust truncates
        assertEq(ElysiumTokenLib.evmToCoreWei(uint32(1), 1.5 ether + 9_999_999_999), 150_000_000);
        assertEq(ElysiumTokenLib.coreWeiToEvm(uint32(1), 150_000_000), 1.5 ether);

        // 2. Zero extra decimals (e.g. uBTC: weiDecimals=8, evmDecimals=8, extra=0)
        EL1Read.TokenInfo memory zero = _tokenInfo(address(0x2222), 5, 8, 0);
        mockTokenInfo(197, zero);
        assertEq(ElysiumTokenLib.evmToCoreWei(uint32(197), 123_456_789), 123_456_789);
        assertEq(ElysiumTokenLib.coreWeiToEvm(uint32(197), 123_456_789), 123_456_789);

        // 3. Negative extra decimals (e.g. USDC: weiDecimals=8, evmDecimals=6, extra=-2)
        EL1Read.TokenInfo memory neg = _tokenInfo(address(0x3333), 2, 8, -2);
        mockTokenInfo(0, neg);
        assertEq(ElysiumTokenLib.evmToCoreWei(uint32(0), 25_000_000), 2_500_000_000); // 25 USDC (1e6) -> 25e8
        assertEq(ElysiumTokenLib.coreWeiToEvm(uint32(0), 2_500_000_000), 25_000_000);
    }

    function test_hypeMainnetAndTestnetConvertWithoutEvmContract() public {
        // Mainnet HYPE (150): 18 EVM decimals -> 8 Core wei decimals (10**10)
        vm.chainId(99901);
        assertEq(ElysiumTokenLib.evmToCoreWei(ElysiumTokenLib.HYPE_MAINNET, 2 ether), 200_000_000);
        assertEq(ElysiumTokenLib.coreWeiToEvm(ElysiumTokenLib.HYPE_MAINNET, 200_000_000), 2 ether);

        // Testnet HYPE (1105)
        vm.chainId(99801);
        assertEq(ElysiumTokenLib.evmToCoreWei(ElysiumTokenLib.HYPE_TESTNET, 3 ether), 300_000_000);
        assertEq(ElysiumTokenLib.coreWeiToEvm(ElysiumTokenLib.HYPE_TESTNET, 300_000_000), 3 ether);
    }

    function test_evmCoreWeiEdgeCasesRevertCleanly() public {
        // Unlinked token reverts TokenNotLinked
        mockTokenInfo(42, _tokenInfo(address(0), 2, 8, 0));
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.TokenNotLinked.selector, 42));
        caller.evmToCoreWei(42, 100);

        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.TokenNotLinked.selector, 42));
        caller.coreWeiToEvm(42, 100);

        // int8.min (-128) never panics on unary negation — reverts InvalidDecimalDelta
        mockTokenInfo(43, _tokenInfo(address(0x1111), 2, 8, type(int8).min));
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimalDelta.selector, int256(-128)));
        caller.evmToCoreWei(43, 1);

        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimalDelta.selector, int256(-128)));
        caller.coreWeiToEvm(43, 1);

        // Overflow past uint64.max reverts AmountExceedsUint64
        mockTokenInfo(44, _tokenInfo(address(0x1111), 2, 8, 0));
        uint256 tooBig = uint256(type(uint64).max) + 1;
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.AmountExceedsUint64.selector, tooBig));
        caller.evmToCoreWei(44, tooBig);
    }

    // --------------------------------------------------------- sz <-> Core wei & USDC spot <-> perp

    function test_szToCoreWeiAndBack() public {
        EL1Read.TokenInfo memory info = _tokenInfo(address(0x1111), 2, 8, 10);
        mockTokenInfo(1, info);

        assertEq(ElysiumTokenLib.szToCoreWei(uint32(1), 150), 150_000_000); // 1.50 * 10^6
        assertEq(ElysiumTokenLib.coreWeiToSz(uint32(1), 150_999_999), 150);

        // Invalid weiDecimals < szDecimals reverts InvalidDecimalDelta, both ways
        mockTokenInfo(2, _tokenInfo(address(0x1111), 8, 6, 0));
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimalDelta.selector, int256(-2)));
        caller.szToCoreWei(2, 1);
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimalDelta.selector, int256(-2)));
        caller.coreWeiToSz(2, 1);
    }

    function test_usdcSpotToPerpAndBack() public {
        assertEq(ElysiumTokenLib.usdcWeiToPerp(123_456_789), 1_234_567);
        assertEq(ElysiumTokenLib.perpToUsdcWei(1_234_567), 123_456_700);

        uint64 tooBig = type(uint64).max / 100 + 1;
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.AmountExceedsUint64.selector, uint256(tooBig) * 100));
        caller.perpToUsdcWei(tooBig);
    }

    // --------------------------------------------------------- normalized & 1e8 prices

    function test_1e8PricesMatchHyperCoreScaling() public {
        // BTC perp (index 0): szDecimals = 5, raw markPx = 950_000 ($95,000.0 * 10^(6-5) = 950_000)
        mockPerpAssetInfo(
            0,
            EL1Read.PerpAssetInfo({coin: "BTC", marginTableId: 0, szDecimals: 5, maxLeverage: 50, onlyIsolated: false})
        );
        mockMarkPx(0, 950_000);
        mockOraclePx(0, 950_120);

        assertEq(ElysiumTokenLib.markPx1e8(0), 9_500_000_000_000); // $95,000 at 1e8 for limitOrder
        assertEq(ElysiumTokenLib.oraclePx1e8(0), 9_501_200_000_000); // $95,012 at 1e8 for limitOrder

        // Spot pair (index 107, HYPE/USDC): base token 150 has szDecimals = 2, raw spotPx = 25_500_000 ($25.50 * 10^(8-2))
        mockSpotInfo(107, EL1Read.SpotInfo({name: "HYPE/USDC", tokens: [uint64(150), uint64(0)]}));
        mockTokenInfo(150, _tokenInfo(address(0), 2, 8, 10));
        mockSpotPx(107, 25_500_000);

        assertEq(ElysiumTokenLib.spotPx1e8(107), 2_550_000_000); // $25.50 at 1e8 for limitOrder

        // M-10: Out-of-bounds perp/spot IDs and szDecimals revert cleanly
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidId.selector, ElysiumTokenLib.MAX_PERP_INDEX));
        caller.markPx1e8(ElysiumTokenLib.MAX_PERP_INDEX);

        mockPerpAssetInfo(
            1,
            EL1Read.PerpAssetInfo({coin: "BAD", marginTableId: 0, szDecimals: 7, maxLeverage: 10, onlyIsolated: false})
        );
        mockMarkPx(1, 100);
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimals.selector, uint8(7), uint8(6)));
        caller.markPx1e8(1);

        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidId.selector, ElysiumTokenLib.MAX_ORDINARY_SPOT));
        caller.spotPx1e8(ElysiumTokenLib.MAX_ORDINARY_SPOT);

        mockSpotInfo(108, EL1Read.SpotInfo({name: "BAD/USDC", tokens: [uint64(151), uint64(0)]}));
        mockTokenInfo(151, _tokenInfo(address(0), 9, 9, 0));
        mockSpotPx(108, 100);
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimals.selector, uint8(9), uint8(8)));
        caller.spotPx1e8(108);
    }

    function test_roundPxToTick1e8_sigFigsDecimalsAndIntegerExemption() public {
        // Zero stays zero
        assertEq(caller.roundPxToTick1e8(0, 5, false, false), 0);
        assertEq(caller.roundPxToTick1e8(0, 5, false, true), 0);

        // 6-sig-fig non-integer perp prices (e.g. BTC szDecimals = 5 -> maxDec = 1, 5-sig-fig forces $1 ticks >= $10k)
        assertEq(caller.roundPxToTick1e8(4_717_150_000_000, 5, false, false), 4_717_100_000_000); // $47,171.5 -> $47,171
        assertEq(caller.roundPxToTick1e8(4_717_150_000_000, 5, false, true), 4_717_200_000_000); // $47,171.5 -> $47,172
        assertEq(caller.roundPxToTick1e8(9_500_050_000_000, 5, false, false), 9_500_000_000_000); // $95,000.5 -> $95,000
        assertEq(caller.roundPxToTick1e8(9_500_050_000_000, 5, false, true), 9_500_100_000_000); // $95,000.5 -> $95,001

        // >= $100,000: integer exemption preserves $1 ticks (NOT coarsened to $10)
        assertEq(caller.roundPxToTick1e8(10_543_250_000_000, 5, false, false), 10_543_200_000_000); // $105,432.5 -> $105,432
        assertEq(caller.roundPxToTick1e8(10_543_250_000_000, 5, false, true), 10_543_300_000_000); // $105,432.5 -> $105,433
        assertEq(caller.roundPxToTick1e8(10_543_200_000_000, 5, false, false), 10_543_200_000_000); // exact integer unchanged

        // Mid-range perp (SOL szDecimals = 2 -> maxDec = 4, but 5 sig figs at $81.xxxx requires $0.001 ticks)
        assertEq(caller.roundPxToTick1e8(8_123_450_000, 2, false, false), 8_123_400_000); // $81.2345 -> $81.234
        assertEq(caller.roundPxToTick1e8(8_123_450_000, 2, false, true), 8_123_500_000); // $81.2345 -> $81.235

        // Decimal-cap bound (perp szDecimals = 4 -> maxDec = 2 -> $0.01 ticks even though 5 sig figs allows $0.0001)
        assertEq(caller.roundPxToTick1e8(123_456_000, 4, false, false), 123_000_000); // $1.23456 -> $1.23
        assertEq(caller.roundPxToTick1e8(123_456_000, 4, false, true), 124_000_000); // $1.23456 -> $1.24

        // Spot market (maxDecCap = 8): szDecimals = 2 -> maxDec = 6 ($0.000001 ticks); $0.00123456 -> 5 sig figs ($0.0000001) -> maxDec $0.000001
        assertEq(caller.roundPxToTick1e8(123_456, 2, true, false), 123_400); // $0.00123456 -> $0.001234
        assertEq(caller.roundPxToTick1e8(123_456, 2, true, true), 123_500); // $0.00123456 -> $0.001235
        // Spot szDecimals = 0 -> maxDec = 8 (1e0 step), 5 sig figs caps $0.123456 at $0.12345
        assertEq(caller.roundPxToTick1e8(12_345_600, 0, true, false), 12_345_000);
        assertEq(caller.roundPxToTick1e8(12_345_600, 0, true, true), 12_346_000);

        // Power-of-10 rollover on roundUp lands cleanly on 1 sig fig
        assertEq(caller.roundPxToTick1e8(999_995_000_000, 0, false, true), 1_000_000_000_000); // $9,999.95 -> $10,000
        assertEq(caller.roundPxToTick1e8(9_999_950_000, 2, false, true), 10_000_000_000); // $99.9995 -> $100

        // Sub-tick prices: floor -> 0, ceil -> 1 tick
        assertEq(caller.roundPxToTick1e8(50, 0, false, false), 0);
        assertEq(caller.roundPxToTick1e8(50, 0, false, true), 100);

        // Invalid szDecimals reverts InvalidDecimals
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimals.selector, uint8(7), uint8(6)));
        caller.roundPxToTick1e8(1e8, 7, false, false);
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimals.selector, uint8(9), uint8(8)));
        caller.roundPxToTick1e8(1e8, 9, true, false);

        // Overflow on roundUp near type(uint64).max reverts AmountExceedsUint64
        vm.expectRevert(
            abi.encodeWithSelector(
                ElysiumTokenLib.AmountExceedsUint64.selector, ((uint256(type(uint64).max) + 1e8 - 1) / 1e8) * 1e8
            )
        );
        caller.roundPxToTick1e8(type(uint64).max, 0, false, true);
    }

    function testFuzz_roundPxToTick1e8_satisfiesHyperCoreRules(
        uint64 px1e8,
        uint8 szDecimals,
        bool isSpotMarket
    ) public pure {
        uint8 maxDecCap = isSpotMarket ? 8 : 6;
        szDecimals = uint8(bound(szDecimals, 0, maxDecCap));
        // Keep away from uint64.max overflow on roundUp
        px1e8 = uint64(bound(px1e8, 1, type(uint64).max - 1e8));

        uint64 floored = ElysiumTokenLib.roundPxToTick1e8(px1e8, szDecimals, isSpotMarket, false);
        uint64 ceiled = ElysiumTokenLib.roundPxToTick1e8(px1e8, szDecimals, isSpotMarket, true);

        assertLe(floored, px1e8);
        assertGe(ceiled, px1e8);
        if (floored > 0) _assertValidHyperCoreTick(floored, szDecimals, isSpotMarket);
        _assertValidHyperCoreTick(ceiled, szDecimals, isSpotMarket);
    }

    function _assertValidHyperCoreTick(uint64 px1e8, uint8 szDecimals, bool isSpotMarket) internal pure {
        uint8 maxDecCap = isSpotMarket ? 8 : 6;
        uint256 qDec = 10 ** uint256(8 - (maxDecCap - szDecimals));
        assertEq(uint256(px1e8) % qDec, 0, "violates maxDecimals");

        // Integer prices (multiples of 1e8) are exempt from the 5-significant-figure rule.
        if (uint256(px1e8) % 1e8 == 0) return;

        // Strip trailing zeros and count significant digits.
        uint256 v = px1e8;
        while (v % 10 == 0) v /= 10;
        uint256 sigFigs = 0;
        while (v > 0) {
            sigFigs++;
            v /= 10;
        }
        assertLe(sigFigs, 5, "violates 5 sig figs");
    }

    // --------------------------------------------------------- asset ID & fill/funding unit helpers

    function test_assetIdDomainAndUnitHelpers() public {
        assertEq(caller.spotAssetId(0), 10_000);
        assertEq(caller.spotAssetId(107), 10_107);
        assertEq(caller.hip3PerpAssetId(1, 0), 110_000);
        assertEq(caller.hip3PerpAssetId(2, 15), 120_015);
        assertEq(caller.outcomeSideAssetId(0, 0), 100_000_000);
        assertEq(caller.outcomeSideAssetId(42, 1), 100_000_421);

        vm.expectRevert(ElysiumTokenLib.InvalidAssetIdComponent.selector);
        caller.spotAssetId(90_000);

        vm.expectRevert(ElysiumTokenLib.InvalidAssetIdComponent.selector);
        caller.hip3PerpAssetId(0, 0);

        vm.expectRevert(ElysiumTokenLib.InvalidAssetIdComponent.selector);
        caller.hip3PerpAssetId(1, 10_000);

        // Outcome sides >= 2 must revert (binary outcomes only: side 0 or 1)
        vm.expectRevert(ElysiumTokenLib.InvalidAssetIdComponent.selector);
        caller.outcomeSideAssetId(1, 2);

        assertTrue(ElysiumTokenLib.isCorePerp(0));
        assertTrue(ElysiumTokenLib.isPerp(9_999));
        assertTrue(ElysiumTokenLib.isSpot(10_107));
        assertFalse(ElysiumTokenLib.isHip3Perp(100_000)); // reserved gap 100_000..109_999
        assertFalse(ElysiumTokenLib.isPerp(109_999));
        assertTrue(ElysiumTokenLib.isHip3Perp(110_000));
        assertTrue(ElysiumTokenLib.isOutcome(100_000_421));
        assertFalse(ElysiumTokenLib.isOutcome(100_000_422));

        assertEq(caller.perpDex(0), 0);
        assertEq(caller.perpDex(10_005), 1);
        assertEq(caller.perpAsset(0), 0);
        assertEq(caller.perpAsset(10_005), 110_005);
        assertEq(caller.assetToPerp(110_005), 10_005);
        assertEq(caller.assetToSpot(10_107), 107);
        (uint32 oc, uint8 side) = caller.assetToOutcome(100_000_421);
        assertEq(oc, 42);
        assertEq(side, 1);

        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidId.selector, uint32(100_000)));
        caller.assetToPerp(100_000);

        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidId.selector, uint32(100_000_422)));
        caller.assetToOutcome(100_000_422);

        assertEq(caller.fillFeeDecimals(0, 8), 6);
        assertEq(caller.fillFeeDecimals(110_005, 8), 6);
        assertEq(caller.fillFeeDecimals(10_107, 8), 8);
        assertEq(caller.fillPnlDecimals(0, 8), 6);
        assertEq(caller.fillPnlDecimals(100_000_421, 8), 8);

        assertEq(caller.fillEndPosition(0, -100, 40, true, 5, 8), -60);
        assertEq(caller.fillEndPosition(10_107, 1_000_000_000, 50, false, 2, 8), 950_000_000);
        assertEq(caller.fillEndPosition(100_000_421, 0, 7, true, 0, 5), 700_000);

        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.InvalidDecimals.selector, uint8(1), uint8(5)));
        caller.fillEndPosition(100_000_421, 0, 7, true, 1, 5);

        assertEq(ElysiumTokenLib.fundingRateToYearlyBps(125_000), 1_095);
        assertEq(ElysiumTokenLib.fundingRateToYearlyBps(-125_000), -1_095);
    }

    // --------------------------------------------------------- helpers

    function _tokenInfo(
        address evmContract,
        uint8 szDecimals,
        uint8 weiDecimals,
        int8 extra
    ) internal pure returns (EL1Read.TokenInfo memory info) {
        info.evmContract = evmContract;
        info.szDecimals = szDecimals;
        info.weiDecimals = weiDecimals;
        info.evmExtraWeiDecimals = extra;
    }
}
