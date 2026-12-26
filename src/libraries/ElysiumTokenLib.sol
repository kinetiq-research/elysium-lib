// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IArbToken, IBeaconProxyFactory, IL2GatewayRouter, ITokenGateway} from "../interfaces/IArbitrumBridge.sol";
import {ICoreTokenRegistry} from "../interfaces/ICoreTokenRegistry.sol";
import {IElysiumBridgeFactory} from "../interfaces/IElysiumBridgeFactory.sol";
import {IElysiumBridgeWallet} from "../interfaces/IElysiumBridgeWallet.sol";
import {EL1Read} from "./EL1Read.sol";

/**
 * @title ElysiumTokenLib
 * @notice Stateless library for three-layer token resolution (`HyperCore <-> HyperEVM <-> Elysium`)
 *         and decimal, unit, price, and asset-ID conversions across EVM ERC-20s, HyperCore spot `wei` / `sz`,
 *         HyperCore perp `1e6` USD, and `EL1Actions` `1e8` order units.
 *
 * @dev Resolution layers:
 * - `HyperEVM <-> Elysium`: pure stateless reads against Elysium's Arbitrum gateway router, allowlisted
 *   canonical gateways (`STANDARD`, `WHYPE`, `CUSTOM`), and `ElysiumBridgeFactory` + `MIRROR_GATEWAY`
 *   (automatically unwrapping `ElysiumBridgeWallet` escrow adapters and verifying CREATE2 provenance).
 * - `HyperCore <-> HyperEVM / Elysium`: reads `CORE_TOKEN_REGISTRY` (`coreToHyperEvm`, `coreToElysium`,
 *   `hyperEvmToCore`, `elysiumToCore`, `evmContractToCore`) and composes it with the `HyperEVM <-> Elysium`
 *   resolvers below so protocols do not need to reference `CoreTokenRegistry` directly.
 *
 * Network addresses come from `configForChain()` (Elysium mainnet `99901` / testnet `99801`); every other chain
 * reverts `UnsupportedChain`. Unregistered, undeployed, disabled, invalid, or native-HYPE lookups fail closed:
 * - Address-returning functions return `address(0)`.
 * - Index-returning functions return `(false, 0)` (explicit `exists` bool because Circle USDC has index `0`).
 *
 * Canonical routes take precedence in `elysiumToHyperEvm` so double-bridged mirrors (`H -> E -> H'`)
 * cannot hijack `E -> H`. Mirror routes take precedence in `hyperEvmToElysium` so stale standard shells
 * (`A''`) cannot shadow `A' -> A`.
 *
 * NOTE (many-to-one resolution):
 * - `hyperEvmToElysium` is intentionally **many-to-one**: multiple HyperEVM addresses can resolve to the
 *   same Elysium ERC-20 (for example, both a canonical HyperEVM token `H` and a permissionless reverse
 *   mirror `H'` of `E` resolve to `E`, or multiple mirrors of a metadata-mutating Elysium token).
 * - `elysiumToHyperEvm` is **injective** (at most one Elysium address resolves to any given HyperEVM
 *   address, because `router.getGateway(h)` selects a single active gateway and CREATE2 wallet salts
 *   commit to a unique underlying). However, because `hyperEvmToElysium` can be many-to-one, callers
 *   must NOT assume `elysiumToHyperEvm(hyperEvmToElysium(h)) == h` for non-canonical mirrors `H'`;
 *   if strict round-trip canonicality is required, verify `elysiumToHyperEvm(l2) == h`.
 */
library ElysiumTokenLib {
    uint256 internal constant UNTRUSTED_CALL_GAS = 50_000;
    uint256 internal constant UNTRUSTED_MIRROR_CALL_GAS = 150_000;
    uint32 internal constant HYPE_MAINNET = 150;
    uint32 internal constant HYPE_TESTNET = 1105;

    /// @notice Native HYPE has 18 EVM decimals and 8 HyperCore `wei` decimals (`18 - 8 = 10`).
    uint8 internal constant HYPE_EVM_EXTRA_DECIMALS = 10;

    /// @notice Spot USDC uses 8 `wei` decimals while Perp USD (`usdClassTransfer`, `updateIsolatedMargin`, etc.) uses 6.
    uint64 internal constant USDC_SPOT_TO_PERP_FACTOR = 100;

    /// @notice Deterministic CREATE2 address of `CoreTokenRegistry`, deployed on Elysium testnet.
    /// @dev Not yet deployed on Elysium mainnet: registry-backed lookups revert there until it is.
    address internal constant CORE_TOKEN_REGISTRY = 0x1EB4ed82F4997D4f181e9706aeA925AeCbA62B4A;

    /// @notice HyperCore integer scales matching `hlcore` (`scales.rs`).
    uint8 internal constant PERP_USD_DECIMALS = 6;
    uint64 internal constant PERP_USD_SCALE = 1e6;
    uint8 internal constant FUNDING_RATE_DECIMALS = 10;
    uint64 internal constant FUNDING_RATE_SCALE = 1e10;
    uint8 internal constant OUTCOME_WEI_DECIMALS = 5;
    uint8 internal constant OUTCOME_PX_DECIMALS = 8;
    uint64 internal constant OUTCOME_SETTLED_SCALE = 1e8;

    /// @notice Unified asset ID boundaries matching `hlcore` (`scales.rs`).
    uint32 internal constant SPOT_ASSET_OFFSET = 10_000;
    uint32 internal constant HIP3_PERP_OFFSET = 100_000;
    uint32 internal constant FIRST_HIP3_ASSET = 110_000;
    uint32 internal constant HIP3_DEX_STRIDE = 10_000;
    uint32 internal constant OUTCOME_ASSET_OFFSET = 100_000_000;
    uint32 internal constant OUTCOME_STRIDE = 10;
    uint32 internal constant MAX_PERP_INDEX = 99_900_000;
    uint32 internal constant MAX_ORDINARY_SPOT = 90_000;
    uint8 internal constant MAX_OUTCOME_SIDE = 1;

    struct BridgeConfig {
        address router;
        address standardGateway;
        address whypeGateway;
        address customGateway;
        address mirrorGateway;
        address bridgeFactory;
        address l2WalletProxyFactory;
    }

    error UnsupportedChain(uint256 chainId);
    error CoreTokenRegistryNotSet();
    error TokenNotLinked(uint32 coreToken);
    error InvalidDecimalDelta(int256 delta);
    error AmountExceedsUint64(uint256 amount);
    error InvalidAssetIdComponent();
    error InvalidId(uint32 id);
    error InvalidDecimals(uint8 szDecimals, uint8 baseWeiDecimals);
    error InsufficientGasForCall(uint256 available, uint256 required);

    // --------------------------------------------------------- config

    /// @notice Returns verified bridge gateway/factory addresses for the active Elysium chain (`99901` / `99801`).
    function configForChain() internal view returns (BridgeConfig memory) {
        if (block.chainid == 99901) {
            return BridgeConfig({
                router: 0x61EbbC3A29f1970aF2Ce862bA9c5364832E14d17,
                standardGateway: 0x5DC84e4Cb0F9082246E92a5585C5395592B1aF1f,
                whypeGateway: 0xb916e67307ad52955d37B6C123CF1A79c10855B6,
                customGateway: 0x8c0A6E1A8126f880D0DaD46F7b7106Ee48397432,
                mirrorGateway: 0xeab2615dB8D4b6620Be32aCC51D72bae9b478Cd4,
                bridgeFactory: 0x209B0476ec33841c661f41C0C260A3b8aF94164A,
                l2WalletProxyFactory: 0xd8cA9aa1C61edb5c02d75930192D0Be640733A58
            });
        }
        if (block.chainid == 99801) {
            return BridgeConfig({
                router: 0x89659883a9d980925733B0A698F117AAb65ac718,
                standardGateway: 0x30545d8b24185DdFe83E75aB6939f867b664e2E1,
                whypeGateway: 0x1F8be963E0cf8315Fc703cF415bA642DfcAEeDEf,
                customGateway: 0xffBC87A98926ef35b781FaBf7028Cfa37896F5bc,
                mirrorGateway: 0x7255150a0340852Fe4B4B5657C5AcE6c09a4F959,
                bridgeFactory: 0xb94A38a4aC46970559E89E566f2486a3Fc56BE5a,
                l2WalletProxyFactory: 0x3063d6d06cc3c0912192F1b1D6bC04c6e90C4430
            });
        }
        revert UnsupportedChain(block.chainid);
    }

    // --------------------------------------------------------- 1. HyperEVM <-> Elysium resolution

    /// @notice Resolves a HyperEVM ERC-20 address to its canonical Elysium ERC-20 address,
    ///         or `address(0)` if undeployed, unregistered, disabled, or invalid.
    function hyperEvmToElysium(
        address hyperEvmToken
    ) internal view returns (address) {
        if (hyperEvmToken == address(0)) return address(0);
        BridgeConfig memory cfg = configForChain();

        address activeGw = IL2GatewayRouter(cfg.router).getGateway(hyperEvmToken);

        // 1. Mirror (Elysium-origin native token)
        if (activeGw == cfg.mirrorGateway) {
            address wallet = ITokenGateway(activeGw).calculateL2TokenAddress(hyperEvmToken);
            (bool uOk, address underlying) = _tryCallAddress(wallet, IElysiumBridgeWallet.underlying.selector);
            if (!uOk || !_isFactoryWallet(cfg, underlying, hyperEvmToken, wallet)) return address(0);
            return underlying;
        }

        // Reject A' -> A'' if `mirrorGateway` already registered `hyperEvmToken` (split-retryable window).
        if (ITokenGateway(cfg.mirrorGateway).calculateL2TokenAddress(hyperEvmToken) != address(0)) return address(0);

        // 2. Canonical bridge (HyperEVM-origin token)
        if (!_isAllowlistedCanonicalGateway(cfg, activeGw)) return address(0);

        address l2Token = ITokenGateway(activeGw).calculateL2TokenAddress(hyperEvmToken);
        (bool backOk, address backL1) = _tryCallAddress(l2Token, IArbToken.l1Address.selector);
        return (backOk && backL1 == hyperEvmToken) ? l2Token : address(0);
    }

    /// @notice Resolves an Elysium ERC-20 address to its canonical HyperEVM ERC-20 address,
    ///         or `address(0)` if undeployed, unregistered, disabled, or invalid.
    function elysiumToHyperEvm(
        address elysiumToken
    ) internal view returns (address) {
        if (elysiumToken == address(0) || elysiumToken.code.length == 0) return address(0);
        BridgeConfig memory cfg = configForChain();

        IL2GatewayRouter router = IL2GatewayRouter(cfg.router);

        // 1. Canonical bridge first (so H -> E -> H' can never hijack E -> H)
        (bool l1Ok, address l1) = _tryCallAddress(elysiumToken, IArbToken.l1Address.selector);
        if (l1Ok && l1 != address(0)) {
            address activeGw = router.getGateway(l1);
            if (
                _isAllowlistedCanonicalGateway(cfg, activeGw)
                    && ITokenGateway(activeGw).calculateL2TokenAddress(l1) == elysiumToken
            ) {
                // Reject A'' -> A' if `mirrorGateway` already registered `l1` (split-retryable window).
                if (ITokenGateway(cfg.mirrorGateway).calculateL2TokenAddress(l1) != address(0)) return address(0);
                return l1;
            }
            // Fail closed if `elysiumToken` matches an allowlisted canonical gateway for `l1` even when the
            // router disabled/migrated `l1`, so a permissionless reverse mirror (H') can never hijack E -> H.
            if (_matchesAnyCanonicalGateway(cfg, l1, elysiumToken)) return address(0);
        }

        // 2. Mirror bridge (Elysium-origin native token)
        _requireForwardableGas(UNTRUSTED_MIRROR_CALL_GAS);
        address mirror;
        try IElysiumBridgeFactory(cfg.bridgeFactory).expectedL1Mirror{gas: UNTRUSTED_MIRROR_CALL_GAS}(elysiumToken)
        returns (address m) {
            mirror = m;
        } catch {
            // Also rejects non-IERC20Metadata contracts such as ElysiumBridgeWallet escrow adapters.
            return address(0);
        }

        address wallet = ITokenGateway(cfg.mirrorGateway).calculateL2TokenAddress(mirror);
        if (!_isFactoryWallet(cfg, elysiumToken, mirror, wallet)) return address(0);
        if (router.getGateway(mirror) != cfg.mirrorGateway) return address(0);

        return mirror;
    }

    // --------------------------------------------------------- 2. HyperCore <-> HyperEVM / Elysium resolution

    /// @notice Returns `true` if `coreToken` is native HYPE on the active Elysium chain (`99901` / `99801`).
    function isHype(
        uint32 coreToken
    ) internal view returns (bool) {
        if (block.chainid == 99901) return coreToken == HYPE_MAINNET;
        if (block.chainid == 99801) return coreToken == HYPE_TESTNET;
        revert UnsupportedChain(block.chainid);
    }

    /// @notice Resolves a HyperCore `uint32` token index to its HyperEVM ERC-20 address,
    ///         or `address(0)` if native HYPE or unregistered.
    function coreToHyperEvm(
        uint32 coreToken
    ) internal view returns (address) {
        return _registry().coreToHyperEvm(coreToken);
    }

    /// @notice Resolves a HyperCore `uint32` token index to its Elysium ERC-20 address,
    ///         or `address(0)` if native HYPE, unregistered, or not bridged to Elysium.
    function coreToElysium(
        uint32 coreToken
    ) internal view returns (address) {
        address hyperEvmToken = _registry().coreToHyperEvm(coreToken);
        return hyperEvmToken == address(0) ? address(0) : hyperEvmToElysium(hyperEvmToken);
    }

    /// @notice Resolves a HyperEVM ERC-20 address to its HyperCore `uint32` token index.
    /// @return exists `true` iff registered (disambiguates Circle USDC at index `0`).
    /// @return coreToken The HyperCore spot token index (valid iff `exists` is `true`).
    function hyperEvmToCore(
        address hyperEvmToken
    ) internal view returns (bool exists, uint32 coreToken) {
        ICoreTokenRegistry reg = _registry();
        if (hyperEvmToken == address(0)) return (false, 0);
        return reg.hyperEvmToCore(hyperEvmToken);
    }

    /// @notice Resolves an Elysium ERC-20 address to its HyperCore `uint32` token index.
    /// @return exists `true` iff the Elysium token resolves to a registered HyperEVM token.
    /// @return coreToken The HyperCore spot token index (valid iff `exists` is `true`).
    function elysiumToCore(
        address elysiumToken
    ) internal view returns (bool exists, uint32 coreToken) {
        ICoreTokenRegistry reg = _registry();
        address hyperEvmToken = elysiumToHyperEvm(elysiumToken);
        if (hyperEvmToken == address(0)) return (false, 0);
        return reg.hyperEvmToCore(hyperEvmToken);
    }

    /// @notice Resolves a raw HyperCore `tokenInfo.evmContract` (deposit wallet or direct ERC-20) to its `coreToken`.
    function evmContractToCore(
        address evmContract
    ) internal view returns (bool exists, uint32 coreToken) {
        ICoreTokenRegistry reg = _registry();
        if (evmContract == address(0)) return (false, 0);
        return reg.evmContractToCore(evmContract);
    }

    // --------------------------------------------------------- 3. EVM ERC-20 <-> HyperCore wei

    /// @notice Converts an EVM ERC-20 amount to HyperCore `wei` (`uint64`) using live `EL1Read.tokenInfo(coreToken)`.
    /// @dev Handles positive, zero, and negative `evmExtraWeiDecimals` as well as native HYPE (`10**10`).
    ///      Truncates sub-Core-wei dust when `evmExtraWeiDecimals > 0`; reverts `AmountExceedsUint64` on overflow.
    function evmToCoreWei(uint32 coreToken, uint256 evmAmount) internal view returns (uint64) {
        if (_isHype(coreToken)) {
            return _toUint64(evmAmount / (10 ** uint256(HYPE_EVM_EXTRA_DECIMALS)));
        }
        int256 extra = _evmExtraWeiDecimals(coreToken);
        if (extra == 0) return _toUint64(evmAmount);
        if (extra > 0) return _toUint64(evmAmount / (10 ** uint256(extra)));
        return _toUint64(evmAmount * (10 ** uint256(-extra)));
    }

    /// @notice Converts HyperCore `wei` (`uint64`) to EVM ERC-20 units (`uint256`) using live `EL1Read.tokenInfo`.
    /// @dev Handles positive, zero, and negative `evmExtraWeiDecimals` as well as native HYPE (`10**10`).
    function coreWeiToEvm(uint32 coreToken, uint64 coreWei) internal view returns (uint256) {
        if (_isHype(coreToken)) {
            return uint256(coreWei) * (10 ** uint256(HYPE_EVM_EXTRA_DECIMALS));
        }
        int256 extra = _evmExtraWeiDecimals(coreToken);
        if (extra == 0) return uint256(coreWei);
        if (extra > 0) return uint256(coreWei) * (10 ** uint256(extra));
        return uint256(coreWei) / (10 ** uint256(-extra));
    }

    /// @dev `tokenInfo(coreToken).evmExtraWeiDecimals`, reverting `TokenNotLinked` for a token with no EVM contract and
    ///      `InvalidDecimalDelta` outside `[-77, 77]` (beyond that `10**|extra|` overflows `uint256`).
    function _evmExtraWeiDecimals(
        uint32 coreToken
    ) private view returns (int256 extra) {
        EL1Read.TokenInfo memory info = EL1Read.tokenInfo(coreToken);
        if (info.evmContract == address(0)) revert TokenNotLinked(coreToken);
        extra = int256(info.evmExtraWeiDecimals);
        if (extra > 77 || extra < -77) revert InvalidDecimalDelta(extra);
    }

    // --------------------------------------------------------- 4. HyperCore sz <-> HyperCore wei

    /// @notice Converts HyperCore `sz`-decimal units to HyperCore `wei` (`sz * 10**(weiDecimals - szDecimals)`).
    function szToCoreWei(uint32 coreToken, uint64 sz) internal view returns (uint64) {
        return _toUint64(uint256(sz) * (10 ** _szToWeiShift(coreToken)));
    }

    /// @notice Converts HyperCore `wei` to `sz`-decimal units (`coreWei / 10**(weiDecimals - szDecimals)`).
    function coreWeiToSz(uint32 coreToken, uint64 coreWei) internal view returns (uint64) {
        return uint64(uint256(coreWei) / (10 ** _szToWeiShift(coreToken)));
    }

    /// @dev `weiDecimals - szDecimals` from `tokenInfo(coreToken)`, reverting `InvalidDecimalDelta` if negative or
    ///      above 19 (`10**20` exceeds `uint64`).
    function _szToWeiShift(
        uint32 coreToken
    ) private view returns (uint256) {
        EL1Read.TokenInfo memory info = EL1Read.tokenInfo(coreToken);
        if (info.weiDecimals < info.szDecimals) {
            revert InvalidDecimalDelta(int256(uint256(info.weiDecimals)) - int256(uint256(info.szDecimals)));
        }
        uint256 diff = uint256(info.weiDecimals - info.szDecimals);
        if (diff > 19) revert InvalidDecimalDelta(int256(diff));
        return diff;
    }

    // --------------------------------------------------------- 5. USDC spot (1e8) <-> perp (1e6)

    /// @notice Converts HyperCore spot USDC (`1e8`) to Perp USD (`1e6`, used by `usdClassTransfer` / `updateIsolatedMargin`).
    function usdcWeiToPerp(
        uint64 amountWei
    ) internal pure returns (uint64) {
        return amountWei / USDC_SPOT_TO_PERP_FACTOR;
    }

    /// @notice Converts Perp USD (`1e6`) to HyperCore spot USDC (`1e8`), reverting on `uint64` overflow.
    function perpToUsdcWei(
        uint64 perpAmount
    ) internal pure returns (uint64) {
        return _toUint64(uint256(perpAmount) * uint256(USDC_SPOT_TO_PERP_FACTOR));
    }

    // --------------------------------------------------------- 6. CoreWriter (1e8) prices & tick rounding

    /// @notice Raw perp mark price in **`1e8` fixed-point**.
    /// @dev Does not check `EL1Read.requireLive`; guard at your entrypoint with your protocol's freshness policy.
    ///      Raw mark prices can exceed HyperCore's 5-significant-figure / `maxDecimals` order tick rule (e.g.
    ///      `$47,171.5`); pass through {roundPxToTick1e8} before submitting to `EL1Actions.limitOrder` / `modifyOrder`.
    function markPx1e8(
        uint32 perp
    ) internal view returns (uint64) {
        return _toUint64(uint256(EL1Read.markPx(perp)) * _perpPxScale(perp));
    }

    /// @notice Raw perp oracle price in **`1e8` fixed-point**.
    /// @dev Does not check `EL1Read.requireLive`; guard at your entrypoint with your protocol's freshness policy.
    ///      Pass through {roundPxToTick1e8} before submitting to `EL1Actions.limitOrder` / `modifyOrder`.
    function oraclePx1e8(
        uint32 perp
    ) internal view returns (uint64) {
        return _toUint64(uint256(EL1Read.oraclePx(perp)) * _perpPxScale(perp));
    }

    /// @notice Raw spot price in **`1e8` fixed-point** (`spotPx * 10**baseSzDecimals`).
    /// @dev Does not check `EL1Read.requireLive`; guard at your entrypoint with your protocol's freshness policy.
    ///      Pass through {roundPxToTick1e8} before submitting to `EL1Actions.limitOrder` / `modifyOrder`.
    function spotPx1e8(
        uint32 spot
    ) internal view returns (uint64) {
        if (spot >= MAX_ORDINARY_SPOT && !isOutcome(spot)) revert InvalidId(spot);
        EL1Read.SpotInfo memory sInfo = EL1Read.spotInfo(spot);
        uint64 baseToken = sInfo.tokens[0];
        if (baseToken > type(uint32).max) revert InvalidAssetIdComponent();
        uint8 baseSzDecimals = EL1Read.tokenInfo(uint32(baseToken)).szDecimals;
        if (baseSzDecimals > 8) revert InvalidDecimals(baseSzDecimals, 8);
        return _toUint64(uint256(EL1Read.spotPx(spot)) * (10 ** uint256(baseSzDecimals)));
    }

    /// @notice Rounds a `1e8` fixed-point price to a valid HyperCore order tick.
    /// @dev Enforces both HyperCore tick constraints:
    ///      - At most `(isSpotMarket ? 8 : 6) - szDecimals` decimal places (`szDecimals` must be `<= maxDecCap`).
    ///      - At most **5 significant figures**, except integer prices (`multiple of 1e8`, e.g. `$100,001`), which
    ///        HyperCore always allows regardless of significant-figure count.
    ///      Pass `roundUp = false` (floor) to cap a buy price and `roundUp = true` (ceil) to floor a sell price.
    ///      Returns `0` when `px1e8 == 0` or when flooring a sub-tick price below one tick; reverts
    ///      `InvalidDecimals` if `szDecimals > maxDecCap` and `AmountExceedsUint64` if rounding up overflows `uint64`.
    function roundPxToTick1e8(
        uint64 px1e8,
        uint8 szDecimals,
        bool isSpotMarket,
        bool roundUp
    ) internal pure returns (uint64) {
        if (px1e8 == 0) return 0;
        uint8 maxDecCap = isSpotMarket ? 8 : 6;
        if (szDecimals > maxDecCap) revert InvalidDecimals(szDecimals, maxDecCap);

        // Decimal-place tick step in 1e8 units: 10^(8 - (maxDecCap - szDecimals)).
        uint256 qDec = 10 ** uint256(8 - (maxDecCap - szDecimals));

        // 5-significant-figure tick step in 1e8 units.
        uint256 v = px1e8;
        uint256 digits = 0;
        while (v > 0) {
            digits++;
            v /= 10;
        }
        uint256 qSig = digits > 5 ? 10 ** (digits - 5) : 1;

        // Clamp step at 1e8 ($1) so >= $100,000 prices keep $1 integer ticks (integers are exempt from 5-sig-fig).
        uint256 q = qDec > qSig ? qDec : qSig;
        if (q > 1e8) q = 1e8;

        uint256 rounded = roundUp ? ((uint256(px1e8) + q - 1) / q) * q : (uint256(px1e8) / q) * q;
        return _toUint64(rounded);
    }

    // --------------------------------------------------------- 7. Unified asset ID & fill/funding unit helpers

    /// @notice Encodes a HyperCore spot market asset id (`10_000 + spotIndex`).
    function spotAssetId(
        uint32 spotIndex
    ) internal pure returns (uint32) {
        if (spotIndex >= MAX_ORDINARY_SPOT) revert InvalidAssetIdComponent();
        return SPOT_ASSET_OFFSET + spotIndex;
    }

    /// @notice Encodes a HIP-3 perp asset id (`100_000 + dex * 10_000 + index`, for `dex >= 1`).
    /// @dev Validator main-dex perps (`dex == 0`) use raw `index` (`0..9_999`), not `100_000 + index`.
    function hip3PerpAssetId(uint32 dex, uint32 index) internal pure returns (uint32) {
        if (
            dex == 0 || index >= HIP3_DEX_STRIDE
                || dex > (OUTCOME_ASSET_OFFSET - HIP3_PERP_OFFSET - 1) / HIP3_DEX_STRIDE
        ) {
            revert InvalidAssetIdComponent();
        }
        return HIP3_PERP_OFFSET + dex * HIP3_DEX_STRIDE + index;
    }

    /// @notice Encodes an outcome side asset id (`100_000_000 + outcome * 10 + side`, for `side <= 1`).
    function outcomeSideAssetId(uint32 outcome, uint32 side) internal pure returns (uint32) {
        if (side > MAX_OUTCOME_SIDE || outcome > (type(uint32).max - OUTCOME_ASSET_OFFSET - side) / OUTCOME_STRIDE) {
            revert InvalidAssetIdComponent();
        }
        return OUTCOME_ASSET_OFFSET + outcome * OUTCOME_STRIDE + side;
    }

    /// @notice True if `asset` is a core perp unified asset id (`0..9_999`).
    function isCorePerp(
        uint32 asset
    ) internal pure returns (bool) {
        return asset < SPOT_ASSET_OFFSET;
    }

    /// @notice True if `asset` is an ordinary spot unified asset id (`10_000..99_999`).
    function isSpot(
        uint32 asset
    ) internal pure returns (bool) {
        return asset >= SPOT_ASSET_OFFSET && asset < HIP3_PERP_OFFSET;
    }

    /// @notice True if `asset` is a HIP-3 perp unified asset id (`110_000..99_999_999`).
    /// @dev HIP-3 dex indices start at `1`, so `100_000..109_999` is unused and returns false.
    function isHip3Perp(
        uint32 asset
    ) internal pure returns (bool) {
        return asset >= FIRST_HIP3_ASSET && asset < OUTCOME_ASSET_OFFSET;
    }

    /// @notice True if `asset` is any valid perp unified asset id (core or HIP-3).
    function isPerp(
        uint32 asset
    ) internal pure returns (bool) {
        return isCorePerp(asset) || isHip3Perp(asset);
    }

    /// @notice True if `asset` is a valid outcome side id (`>= 100_000_000`, `side <= 1`).
    function isOutcome(
        uint32 asset
    ) internal pure returns (bool) {
        return asset >= OUTCOME_ASSET_OFFSET && (asset - OUTCOME_ASSET_OFFSET) % OUTCOME_STRIDE <= MAX_OUTCOME_SIDE;
    }

    /// @notice Perp dex index (`0` for core perps, `perp / 10_000` for HIP-3 perps).
    function perpDex(
        uint32 perp
    ) internal pure returns (uint32) {
        if (perp >= MAX_PERP_INDEX) revert InvalidId(perp);
        return perp / HIP3_DEX_STRIDE;
    }

    /// @notice Unified asset id for a perp index (`perp` for core, `100_000 + perp` for HIP-3).
    function perpAsset(
        uint32 perp
    ) internal pure returns (uint32) {
        if (perp >= MAX_PERP_INDEX) revert InvalidId(perp);
        return perp < SPOT_ASSET_OFFSET ? perp : HIP3_PERP_OFFSET + perp;
    }

    /// @notice Perp index (`dex * 10_000 + idx`) for a unified perp asset id.
    function assetToPerp(
        uint32 asset
    ) internal pure returns (uint32) {
        if (isCorePerp(asset)) return asset;
        if (isHip3Perp(asset)) return asset - HIP3_PERP_OFFSET;
        revert InvalidId(asset);
    }

    /// @notice Ordinary spot index (`asset - 10_000`) for a unified spot asset id.
    function assetToSpot(
        uint32 asset
    ) internal pure returns (uint32) {
        if (!isSpot(asset)) revert InvalidId(asset);
        return asset - SPOT_ASSET_OFFSET;
    }

    /// @notice `(outcome, side)` pair for a unified outcome side id (`outcomeStatus` input).
    function assetToOutcome(
        uint32 asset
    ) internal pure returns (uint32 outcome, uint8 side) {
        if (!isOutcome(asset)) revert InvalidId(asset);
        uint32 offset = asset - OUTCOME_ASSET_OFFSET;
        outcome = offset / OUTCOME_STRIDE;
        side = uint8(offset % OUTCOME_STRIDE);
    }

    /// @notice Decimal scale for `EL1Read.Fill.fee`, `builderFee`, and `deployerFee`.
    /// @dev Perp and HIP-3 fills always scale fees in USD at `1e6`; spot/outcome fills use `feeTokenWeiDecimals`.
    function fillFeeDecimals(uint32 asset, uint8 feeTokenWeiDecimals) internal pure returns (uint8) {
        return _fillDecimals(asset, feeTokenWeiDecimals);
    }

    /// @notice Decimal scale for `EL1Read.Fill.closedPnl` (`1e6` for perps; quote token `weiDecimals` for spot/outcomes).
    function fillPnlDecimals(uint32 asset, uint8 quoteTokenWeiDecimals) internal pure returns (uint8) {
        return _fillDecimals(asset, quoteTokenWeiDecimals);
    }

    /// @notice Pre-fee position after applying a fill's `sz` to `startPosition`, in `startPosition` units
    ///         (`10^szDecimals` on perps; base token `10^baseWeiDecimals` on spot and outcomes).
    function fillEndPosition(
        uint32 asset,
        int128 startPosition,
        uint64 sz,
        bool isBuy,
        uint8 szDecimals,
        uint8 baseWeiDecimals
    ) internal pure returns (int128) {
        int128 signedDelta;
        if (isPerp(asset)) {
            signedDelta = int128(int256(uint256(sz)));
        } else if (isSpot(asset) || isOutcome(asset)) {
            if (isOutcome(asset) && (szDecimals != 0 || baseWeiDecimals != OUTCOME_WEI_DECIMALS)) {
                revert InvalidDecimals(szDecimals, baseWeiDecimals);
            }
            if (baseWeiDecimals < szDecimals || baseWeiDecimals - szDecimals > 18) {
                revert InvalidDecimals(szDecimals, baseWeiDecimals);
            }
            uint256 scaled = uint256(sz) * (10 ** uint256(baseWeiDecimals - szDecimals));
            if (scaled > uint256(uint128(type(int128).max))) {
                revert InvalidDecimals(szDecimals, baseWeiDecimals);
            }
            signedDelta = int128(int256(scaled));
        } else {
            revert InvalidId(asset);
        }
        return isBuy ? startPosition + signedDelta : startPosition - signedDelta;
    }

    /// @notice Converts an hourly funding rate at `1e10` (`EL1Read.Funding.rate`) to an approximate annualized rate in
    ///         integer basis points (`1e4`), truncating toward zero.
    function fundingRateToYearlyBps(
        int64 hourlyRateE10
    ) internal pure returns (int256) {
        return (int256(hourlyRateE10) * 8_760) / 1e6;
    }

    // --------------------------------------------------------- internals

    function _fillDecimals(uint32 asset, uint8 weiDecimals) private pure returns (uint8) {
        if (isPerp(asset)) return PERP_USD_DECIMALS;
        if (isSpot(asset) || isOutcome(asset)) return weiDecimals;
        revert InvalidId(asset);
    }

    function _isAllowlistedCanonicalGateway(BridgeConfig memory cfg, address gw) private pure returns (bool) {
        if (gw == address(0)) return false;
        return gw == cfg.standardGateway || gw == cfg.whypeGateway || gw == cfg.customGateway;
    }

    function _matchesAnyCanonicalGateway(
        BridgeConfig memory cfg,
        address l1,
        address expectedL2
    ) private view returns (bool) {
        return ITokenGateway(cfg.standardGateway).calculateL2TokenAddress(l1) == expectedL2
            || ITokenGateway(cfg.whypeGateway).calculateL2TokenAddress(l1) == expectedL2
            || ITokenGateway(cfg.customGateway).calculateL2TokenAddress(l1) == expectedL2;
    }

    function _isFactoryWallet(
        BridgeConfig memory cfg,
        address underlying,
        address l1Mirror,
        address candidateWallet
    ) private view returns (bool) {
        if (underlying == address(0) || underlying.code.length == 0 || candidateWallet.code.length == 0) return false;
        bytes32 salt = keccak256(abi.encode(underlying, l1Mirror));
        return IBeaconProxyFactory(cfg.l2WalletProxyFactory).calculateExpectedAddress(cfg.bridgeFactory, salt)
            == candidateWallet;
    }

    /// @dev Enforces EIP-150 63/64 headroom so a caller cannot starve a gas-capped subcall into returning `false`.
    function _requireForwardableGas(
        uint256 requiredGas
    ) private view {
        uint256 available = gasleft();
        if (available < 3_000 || ((available - 3_000) * 63) / 64 < requiredGas) {
            revert InsufficientGasForCall(available, requiredGas);
        }
    }

    /// @dev Bounded 32-byte copy prevents returndata bombs while EIP-150 headroom prevents gas-starvation coercion.
    function _tryCallAddress(address target, bytes4 selector) private view returns (bool ok, address result) {
        if (target.code.length == 0) return (false, address(0));
        _requireForwardableGas(UNTRUSTED_CALL_GAS);
        uint256 word;
        uint256 rds;
        assembly ("memory-safe") {
            mstore(0x00, selector)
            ok := staticcall(UNTRUSTED_CALL_GAS, target, 0x00, 0x04, 0x00, 0x20)
            rds := returndatasize()
            word := mload(0x00)
        }
        if (!ok || rds < 32 || (word >> 160) != 0) return (false, address(0));
        return (true, address(uint160(word)));
    }

    function _isHype(
        uint32 coreToken
    ) private view returns (bool) {
        if (block.chainid == 99901) return coreToken == HYPE_MAINNET;
        if (block.chainid == 99801) return coreToken == HYPE_TESTNET;
        return false;
    }

    /// @dev Perp prices are `px * 10**szDecimals` at 6 decimals; `* 100` lifts them to `1e8`.
    function _perpPxScale(
        uint32 perp
    ) private view returns (uint256) {
        if (perp >= MAX_PERP_INDEX) revert InvalidId(perp);
        uint8 szDecimals = EL1Read.perpAssetInfo(perp).szDecimals;
        if (szDecimals > 6) revert InvalidDecimals(szDecimals, 6);
        return (10 ** uint256(szDecimals)) * 100;
    }

    function _registry() private pure returns (ICoreTokenRegistry) {
        if (CORE_TOKEN_REGISTRY == address(0)) revert CoreTokenRegistryNotSet();
        return ICoreTokenRegistry(CORE_TOKEN_REGISTRY);
    }

    function _toUint64(
        uint256 value
    ) private pure returns (uint64) {
        if (value > type(uint64).max) revert AmountExceedsUint64(value);
        return uint64(value);
    }
}
