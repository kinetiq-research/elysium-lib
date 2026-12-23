// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IInbox, IL1GatewayRouter} from "../../interfaces/IArbitrumBridge.sol";
import {IHyperCoreAsset} from "../../interfaces/IHyperCoreAsset.sol";
import {IHyperCoreDepositFactory} from "../../interfaces/IHyperCoreDepositFactory.sol";
import {IHyperCoreDepositWallet} from "../../interfaces/IHyperCoreDepositWallet.sol";
import {L1Read} from "./L1Read.sol";
import {L1Write} from "./L1Write.sol";

/**
 * @title HyperCoreBridge
 * @notice HyperEVM bridging library supporting:
 *         1. HyperEVM -> HyperCore across all 4 asset shapes:
 *            - Native HYPE (`0x2222...2222`, enforcing `1e10` Core alignment)
 *            - Circle USDC (`coreToken == 0` via Circle `CoreDepositWallet.deposit` / `depositFor`)
 *            - Kinetiq `HyperCoreDepositWallet` tokens (`info.evmContract != token`, verified via `underlying()` + `tickerIndex()`)
 *            - Direct HIP-1 linked ERC-20s (`info.evmContract == token`, enforcing `evmExtraWeiDecimals` alignment + `uint64` max)
 *         2. HyperCore -> HyperEVM via `L1Write.sendSpot` (spot) or `L1Write.sendAsset` (perp DEX).
 *         3. HyperEVM -> Elysium via `Inbox.unsafeCreateRetryableTicket` (HYPE, safe for same-address contracts without
 *            refund aliasing) and `L1GatewayRouter.outboundTransferCustomRefund` (canonical & mirror ERC-20s).
 */
library HyperCoreBridge {
    using SafeERC20 for IERC20;
    /// @notice HyperCore system address for native HYPE (`18 -> 8` decimal scaling).

    address internal constant HYPE_SYSTEM_ADDRESS = 0x2222222222222222222222222222222222222222;

    /// @notice Scaling factor between HyperEVM native HYPE (`1e18`) and HyperCore HYPE wei (`1e8`).
    uint256 internal constant HYPE_ALIGNMENT = 1e10;

    /// @notice HyperCore token index for Circle USDC (`0` on both mainnet and testnet).
    uint64 internal constant USDC_CORE_TOKEN = 0;

    /// @notice Network-specific HyperCore HYPE token indices.
    uint64 internal constant HYPE_CORE_TOKEN_MAINNET = 150;
    uint64 internal constant HYPE_CORE_TOKEN_TESTNET = 1105;

    // --------------------------------------------------------- verified HyperEVM Mainnet (999) addresses

    address internal constant MAINNET_BRIDGE = 0x503D572157113fAaaD4DbeD2647Bb10b949216B6;
    address internal constant MAINNET_INBOX = 0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff;
    address internal constant MAINNET_L1_GATEWAY_ROUTER = 0x5D24f760DD7664b4214bDD4B04a3f62B9edd68c0;
    address internal constant MAINNET_L1_REVERSE_GATEWAY = 0x9a8560FAcBb4B0967B719a70Da2b003112C433aE;
    address internal constant MAINNET_USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address internal constant MAINNET_CIRCLE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    address internal constant MAINNET_DEPOSIT_FACTORY = 0x9aD2639eB48FD7dd0f6F310F04aF5A9f7937cf6c;

    // --------------------------------------------------------- verified HyperEVM Testnet (998) addresses

    address internal constant TESTNET_BRIDGE = 0x36dAbc3CEE2E1084B7d04c8015Ef68Cac78f4f37;
    address internal constant TESTNET_INBOX = 0x11178Df40CBf87a4343f4B3F8B09B366ceFA8Ec0;
    address internal constant TESTNET_L1_GATEWAY_ROUTER = 0x1aAE2caD8B0249905492087EF230FcCEa3707C45;
    address internal constant TESTNET_L1_REVERSE_GATEWAY = 0x08922Faa84aC2a54aa3cFD3725b03ca256F52Da2;
    address internal constant TESTNET_USDC = 0x2B3370eE501B4a559b57D449569354196457D8Ab;
    address internal constant TESTNET_CIRCLE_DEPOSIT_WALLET = 0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206;
    address internal constant TESTNET_DEPOSIT_FACTORY = 0x3eE2213b911014BF4A38d469205A1D9ea6B4a0f6;

    // --------------------------------------------------------- config & errors

    struct Config {
        uint256 elysiumChainId;
        uint64 hypeCoreToken;
        address bridge;
        address inbox;
        address l1GatewayRouter;
        address l1ReverseGateway;
        address usdc;
        address circleDepositWallet;
        address depositFactory;
    }

    error UnsupportedChain(uint256 chainId);
    error ZeroAmount();
    error ZeroAddress();
    error TokenNotLinked(uint64 coreToken);
    error TokenMismatch(uint64 coreToken, address expectedToken, address actualToken);
    error DepositWalletMismatch(address depositWallet, address expectedUnderlying, uint64 expectedTicker);
    error DepositWalletNotAllowed(address depositWallet, address underlying, uint64 coreToken);
    error DirectBridgeRequiresSelfRecipient(address recipient);
    error DirectBridgeSpotOnly(uint32 destinationDex);
    error AmountNotCoreAligned(uint256 amount, uint256 alignment);
    error AmountExceedsCoreMax(uint256 amount);
    error ExtraWeiDecimalsOutOfRange(int8 extraWeiDecimals);
    error HypeTransferFailed();
    error RefundToHasCodeOnL1(address refundTo);
    error InvalidRetryableParams();

    // --------------------------------------------------------- chain config & system address

    /// @notice Returns verified HyperEVM bridge & USDC addresses for HyperEVM Mainnet (`999`) or Testnet (`998`).
    function configForChain() internal view returns (Config memory) {
        if (block.chainid == 999) {
            return Config({
                elysiumChainId: 99901,
                hypeCoreToken: HYPE_CORE_TOKEN_MAINNET,
                bridge: MAINNET_BRIDGE,
                inbox: MAINNET_INBOX,
                l1GatewayRouter: MAINNET_L1_GATEWAY_ROUTER,
                l1ReverseGateway: MAINNET_L1_REVERSE_GATEWAY,
                usdc: MAINNET_USDC,
                circleDepositWallet: MAINNET_CIRCLE_DEPOSIT_WALLET,
                depositFactory: MAINNET_DEPOSIT_FACTORY
            });
        }
        if (block.chainid == 998) {
            return Config({
                elysiumChainId: 99801,
                hypeCoreToken: HYPE_CORE_TOKEN_TESTNET,
                bridge: TESTNET_BRIDGE,
                inbox: TESTNET_INBOX,
                l1GatewayRouter: TESTNET_L1_GATEWAY_ROUTER,
                l1ReverseGateway: TESTNET_L1_REVERSE_GATEWAY,
                usdc: TESTNET_USDC,
                circleDepositWallet: TESTNET_CIRCLE_DEPOSIT_WALLET,
                depositFactory: TESTNET_DEPOSIT_FACTORY
            });
        }
        revert UnsupportedChain(block.chainid);
    }

    /// @notice Computes the HyperCore system address for `coreToken` (`0x2222...2222` for HYPE, `0x20 || uint152(coreToken)` otherwise).
    function systemAddress(uint64 coreToken, uint64 hypeCoreToken) internal pure returns (address) {
        if (coreToken > type(uint32).max) revert TokenNotLinked(coreToken);
        if (coreToken == hypeCoreToken) return HYPE_SYSTEM_ADDRESS;
        return address(uint160((uint256(0x20) << 152) | uint256(coreToken)));
    }

    // --------------------------------------------------------- HyperEVM -> HyperCore

    /// @notice Bridges native HYPE from `address(this)` on HyperEVM into `address(this)`'s HyperCore spot account.
    /// @dev Enforces exact `1e10` alignment and `uint64` Core wei ceiling so zero dust is lost.
    function bridgeHypeToCore(
        uint256 evmAmount
    ) internal returns (uint64 coreWei) {
        if (evmAmount == 0) revert ZeroAmount();
        if (evmAmount % HYPE_ALIGNMENT != 0) revert AmountNotCoreAligned(evmAmount, HYPE_ALIGNMENT);
        uint256 scaled = evmAmount / HYPE_ALIGNMENT;
        if (scaled > type(uint64).max) revert AmountExceedsCoreMax(scaled);

        (bool ok,) = payable(HYPE_SYSTEM_ADDRESS).call{value: evmAmount}("");
        if (!ok) revert HypeTransferFailed();
        return uint64(scaled);
    }

    /// @notice Bridges Circle USDC from `address(this)` on HyperEVM to `recipient` on HyperCore (`destinationDex`).
    /// @dev Uses `deposit` when `recipient == address(this)` and `depositFor` otherwise.
    function _bridgeUsdcToCore(
        Config memory cfg,
        address recipient,
        uint256 evmAmount,
        uint32 destinationDex
    ) private {
        if (evmAmount == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        if (evmAmount > type(uint64).max / 100) revert AmountExceedsCoreMax(evmAmount);

        IERC20(cfg.usdc).forceApprove(cfg.circleDepositWallet, evmAmount);
        if (recipient == address(this)) {
            IHyperCoreDepositWallet(cfg.circleDepositWallet).deposit(evmAmount, destinationDex);
        } else {
            IHyperCoreDepositWallet(cfg.circleDepositWallet).depositFor(recipient, evmAmount, destinationDex);
        }
    }

    /// @notice Bridges any HyperEVM asset from `address(this)` to HyperCore.
    /// @dev **SECURITY (Deposit-Wallet Multi-Mapping):** For `HyperCoreDepositWallet` tokens (`evmContract != token`),
    ///      `cfg.depositFactory.walletFor(...)` proves the wallet is genuine Kinetiq bytecode, NOT that `coreToken` is
    ///      the canonical HyperCore ticker for `token`. Because `HyperCoreDepositFactory.createWallet` is permissionless,
    ///      multiple genuine deposit wallets can exist for the same HyperEVM ERC-20 under attacker-created HIP-1 tickers.
    ///      Bridging a real ERC-20 into an attacker-controlled `coreToken` escrows the real ERC-20 in exchange for a
    ///      worthless Core token (allowing the attacker to withdraw the underlying ERC-20). Callers MUST only pass
    ///      trusted/canonical `(token, coreToken)` pairs — never expose deposit-wallet bridging with an untrusted
    ///      caller-supplied `coreToken`. Pass `allowDepositWallet = false` for non-custodial callers.
    ///      See `docs/CORE_ACCOUNT.md` §7.
    /// @param token HyperEVM ERC-20 address, or `address(0)` for native HYPE.
    /// @param coreToken HyperCore spot token index (`0` for USDC, `cfg.hypeCoreToken` for HYPE).
    /// @param recipient HyperCore account to credit. Direct HIP-1 ERC-20s and native HYPE require `recipient == address(this)`.
    /// @param evmAmount Amount in EVM token units.
    /// @param destinationDex Destination DEX (`L1Write.SPOT_DEX` for spot; perp DEXes supported by Circle `CoreDepositWallet`).
    /// @param floorDust When `true`, floors unaligned direct-bridge amounts (HYPE / positive `evmExtraWeiDecimals` HIP-1)
    ///                  instead of reverting, returning `0` without bridging if the floored amount is zero.
    /// @param allowDepositWallet When `false`, reverts `DepositWalletNotAllowed` on `HyperCoreDepositWallet` tokens so
    ///                           non-custodial callers cannot route ERC-20s into an arbitrary `coreToken` deposit wallet.
    /// @return bridgedAmount Actual EVM amount bridged (`0` only when `floorDust == true` and balance is pure dust).
    function bridgeTokenToCore(
        address token,
        uint64 coreToken,
        address recipient,
        uint256 evmAmount,
        uint32 destinationDex,
        bool floorDust,
        bool allowDepositWallet
    ) internal returns (uint256 bridgedAmount) {
        if (evmAmount == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        if (coreToken > type(uint32).max) revert TokenNotLinked(coreToken);
        Config memory cfg = configForChain();

        // 1. Native HYPE
        if (token == address(0) || coreToken == cfg.hypeCoreToken) {
            if (token != address(0) || coreToken != cfg.hypeCoreToken) {
                revert TokenMismatch(coreToken, address(0), token);
            }
            if (recipient != address(this)) revert DirectBridgeRequiresSelfRecipient(recipient);
            if (destinationDex != L1Write.SPOT_DEX) revert DirectBridgeSpotOnly(destinationDex);
            if (floorDust) {
                evmAmount = (evmAmount / HYPE_ALIGNMENT) * HYPE_ALIGNMENT;
                if (evmAmount == 0) return 0;
            }
            bridgeHypeToCore(evmAmount);
            return evmAmount;
        }

        // 2. Circle USDC (index 0) — enforce bijective binding so USDC can never enter branch 3
        if (coreToken == USDC_CORE_TOKEN || token == cfg.usdc) {
            if (coreToken != USDC_CORE_TOKEN || token != cfg.usdc) {
                revert TokenMismatch(coreToken, cfg.usdc, token);
            }
            _bridgeUsdcToCore(cfg, recipient, evmAmount, destinationDex);
            return evmAmount;
        }

        // 3. Read live HyperCore tokenInfo to distinguish direct HIP-1 ERC-20 vs HyperCoreDepositWallet
        (address evmContract, int8 evmExtraWeiDecimals) = L1Read.tokenEvmLink(uint32(coreToken));
        if (evmContract == address(0)) revert TokenNotLinked(coreToken);

        if (floorDust && evmExtraWeiDecimals > 0) {
            if (evmExtraWeiDecimals > 30) revert ExtraWeiDecimalsOutOfRange(evmExtraWeiDecimals);
            uint256 alignment = 10 ** uint256(uint8(evmExtraWeiDecimals));
            evmAmount = (evmAmount / alignment) * alignment;
            if (evmAmount == 0) return 0;
        }

        if (evmContract == token) {
            // Direct HIP-1 linked ERC-20: system-address transfer credits msg.sender (address(this)) on Core spot
            if (recipient != address(this)) revert DirectBridgeRequiresSelfRecipient(recipient);
            if (destinationDex != L1Write.SPOT_DEX) revert DirectBridgeSpotOnly(destinationDex);
            _validateAndScaleToCore(evmAmount, evmExtraWeiDecimals);
            IERC20(token).safeTransfer(systemAddress(coreToken, cfg.hypeCoreToken), evmAmount);
            return evmAmount;
        } else {
            // Authentic Kinetiq HyperCoreDepositWallet: MUST be allowed by caller policy and verified against trusted
            // `cfg.depositFactory` so a malicious permissionless HIP-1 link can never drain or hijack ERC-20s.
            if (!allowDepositWallet) {
                revert DepositWalletNotAllowed(evmContract, token, coreToken);
            }
            if (cfg.depositFactory == address(0)) {
                revert DepositWalletMismatch(evmContract, token, coreToken);
            }
            address finalizer = IHyperCoreAsset(evmContract).getHyperCoreDeployer();
            if (IHyperCoreDepositFactory(cfg.depositFactory).walletFor(token, coreToken, finalizer) != evmContract) {
                revert DepositWalletMismatch(evmContract, token, coreToken);
            }
            IHyperCoreDepositWallet wallet = IHyperCoreDepositWallet(evmContract);
            if (wallet.underlying() != token || wallet.tickerIndex() != coreToken) {
                revert DepositWalletMismatch(evmContract, token, coreToken);
            }
            IERC20(token).forceApprove(evmContract, evmAmount);
            if (recipient == address(this)) {
                wallet.deposit(evmAmount, destinationDex);
            } else {
                wallet.depositFor(recipient, evmAmount, destinationDex);
            }
            return evmAmount;
        }
    }

    // --------------------------------------------------------- HyperCore -> HyperEVM

    /// @notice Initiates a HyperCore -> HyperEVM withdrawal from `address(this)`'s HyperCore account via `CoreWriter`.
    /// @dev Uses `L1Write.sendSpot` when `sourceDex == L1Write.SPOT_DEX`, or `L1Write.sendAsset` from a perp DEX.
    ///      Verifies `L1Read.tokenEvmLink(coreToken).evmContract != address(0)` for non-HYPE, non-USDC tokens so an
    ///      unlinked token index or wrong-chain HYPE ID can never be permanently burned to a dead system address.
    ///      Note: withdrawing non-HYPE tokens from HyperCore requires a small HYPE spot balance on HyperCore for gas.
    function bridgeFromCore(uint64 coreToken, uint64 coreWei, uint32 sourceDex) internal {
        if (coreWei == 0) revert ZeroAmount();
        if (coreToken > type(uint32).max) revert TokenNotLinked(coreToken);
        Config memory cfg = configForChain();
        if (coreToken != cfg.hypeCoreToken && coreToken != USDC_CORE_TOKEN) {
            (address evmContract,) = L1Read.tokenEvmLink(uint32(coreToken));
            if (evmContract == address(0)) revert TokenNotLinked(coreToken);
        }
        address sysAddr = systemAddress(coreToken, cfg.hypeCoreToken);
        if (sourceDex == L1Write.SPOT_DEX) {
            L1Write.sendSpot(sysAddr, coreToken, coreWei);
        } else {
            L1Write.sendAsset(sysAddr, address(0), sourceDex, L1Write.SPOT_DEX, coreToken, coreWei);
        }
    }

    // --------------------------------------------------------- HyperEVM -> Elysium

    /// @notice Bridges native HYPE from HyperEVM to `recipient` on Elysium via `Inbox.unsafeCreateRetryableTicket`.
    /// @dev Uses `unsafeCreateRetryableTicket` so `recipient` is NOT aliased even when `recipient` has code on HyperEVM
    ///      (essential when Elysium and HyperEVM share the exact same contract address).
    function bridgeHypeToElysium(
        address recipient,
        uint256 amount,
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) internal returns (uint256 ticketId) {
        if (amount == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        if (gasLimit == 0 || maxFeePerGas == 0) revert InvalidRetryableParams();
        uint256 totalValue = amount + maxSubmissionCost + (gasLimit * maxFeePerGas);
        return IInbox(configForChain().inbox).unsafeCreateRetryableTicket{value: totalValue}(
            recipient, amount, maxSubmissionCost, recipient, recipient, gasLimit, maxFeePerGas, ""
        );
    }

    /// @notice Bridges a HyperEVM ERC-20 (canonical or mirror) to `recipient` on Elysium via `L1GatewayRouter`.
    /// @dev Skips ERC-20 approval when routed through `l1ReverseGateway` (mirror tokens burn unilaterally via `bridgeBurn`).
    function bridgeErc20ToElysium(
        address token,
        address recipient,
        address refundTo,
        uint256 amount,
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) internal returns (bytes memory result) {
        if (amount == 0) revert ZeroAmount();
        if (token == address(0) || recipient == address(0) || refundTo == address(0)) revert ZeroAddress();
        if (gasLimit == 0 || maxFeePerGas == 0) revert InvalidRetryableParams();
        // `L1GatewayRouter.outboundTransferCustomRefund` calls `Inbox.createRetryableTicket`, which aliases
        // `refundTo` when it has code on HyperEVM — stranding excess gas refunds at `applyL1ToL2Alias(refundTo)`.
        if (refundTo.code.length != 0) revert RefundToHasCodeOnL1(refundTo);

        IL1GatewayRouter router;
        {
            Config memory cfg = configForChain();
            router = IL1GatewayRouter(cfg.l1GatewayRouter);
            address gateway = router.getGateway(token);
            if (gateway == address(0)) revert ZeroAddress();
            if (gateway != cfg.l1ReverseGateway) IERC20(token).forceApprove(gateway, amount);
        }

        uint256 fee = maxSubmissionCost + (gasLimit * maxFeePerGas);
        return router.outboundTransferCustomRefund{value: fee}(
            token, refundTo, recipient, amount, gasLimit, maxFeePerGas, abi.encode(maxSubmissionCost, bytes(""))
        );
    }

    // --------------------------------------------------------- scaling helper

    function _validateAndScaleToCore(uint256 evmAmount, int8 extraWeiDecimals) private pure returns (uint64) {
        if (extraWeiDecimals > 30 || extraWeiDecimals < -19) {
            revert ExtraWeiDecimalsOutOfRange(extraWeiDecimals);
        }
        uint256 scaled;
        if (extraWeiDecimals == 0) {
            scaled = evmAmount;
        } else if (extraWeiDecimals > 0) {
            uint256 alignment = 10 ** uint256(uint8(extraWeiDecimals));
            if (evmAmount % alignment != 0) revert AmountNotCoreAligned(evmAmount, alignment);
            scaled = evmAmount / alignment;
        } else {
            uint256 factor = 10 ** uint256(uint8(-extraWeiDecimals));
            if (evmAmount > type(uint64).max / factor) revert AmountExceedsCoreMax(type(uint256).max);
            scaled = evmAmount * factor;
        }
        if (scaled == 0) revert ZeroAmount();
        if (scaled > type(uint64).max) revert AmountExceedsCoreMax(scaled);
        return uint64(scaled);
    }
}
