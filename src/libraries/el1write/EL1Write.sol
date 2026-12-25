// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IEL1Write} from "../../interfaces/IEL1Write.sol";
import {IEL1WriteRegistry} from "../../interfaces/IEL1WriteRegistry.sol";

/**
 * @title EL1Write
 * @notice Precompile constants and lightweight helpers for Elysium's `EL1Write` stack.
 *
 * @dev Three precompiles work together (none of them is HyperEVM's `0x3333...3333`):
 *      - `EL1Write.CANONICAL` (`0x0000...3333`): canonical proof lane (sequencer-feed proof).
 *      - `EL1Write.ATTESTED`  (`0x0000...3334`): attested proof lane (DVN-attested proof).
 *      - `EL1Write.REGISTRY`  (`0x0000...3335`): shared account links, callback cost quotes, and lane config.
 *
 *      Pair with `EL1Actions` (typed action encoders) and `VerdictLib` (sealed callback verification).
 */
library EL1Write {
    /// @notice Canonical lane precompile address (`0x0000...3333`, sequencer-feed proof).
    address internal constant CANONICAL_ADDRESS = address(0x3333);

    /// @notice Attested lane precompile address (`0x0000...3334`, DVN-attested proof).
    address internal constant ATTESTED_ADDRESS = address(0x3334);

    /// @notice Shared registry precompile address (`0x0000...3335`: account links & callback quotes).
    address internal constant REGISTRY_ADDRESS = address(0x3335);

    IEL1Write internal constant CANONICAL = IEL1Write(CANONICAL_ADDRESS);
    IEL1Write internal constant ATTESTED = IEL1Write(ATTESTED_ADDRESS);
    IEL1WriteRegistry internal constant REGISTRY = IEL1WriteRegistry(REGISTRY_ADDRESS);

    /// @notice Maximum confirmation depth accepted at emit time on both lanes (`ConfirmationsTooDeep`).
    uint8 internal constant MAX_CONFIRMATIONS = 64;

    // --------------------------------------------------------- account link helpers (via 0x3335 REGISTRY)

    /// @notice Self-declares the calling contract's HyperCore account link (`epoch << 192 | highestR << 160 | core`).
    /// @dev Stored on `REGISTRY` (`0x3335`) and shared across `0x3333` and `0x3334`. `highestR` cannot decrease,
    ///      changing `core` requires strictly increasing `highestR`, and `epoch` fits in `uint32` (224-bit link word).
    ///      Does NOT check that `core` is activated on HyperCore or that its enclave agent is approved. Until both are
    ///      done, intents still emit successfully but never reach HyperCore (see `docs/EL1WRITE.md`, Account Setup).
    function setLink(uint32 epoch, uint32 highestR, address core) internal {
        REGISTRY.setLink(encodeLink(epoch, highestR, core));
    }

    /// @notice Retires agent indices below `highestR` for the calling contract (`highestR` must strictly increase).
    function advanceHighestR(
        uint32 highestR
    ) internal {
        REGISTRY.advanceHighestR(highestR);
    }

    /// @notice Returns the self-declared HyperCore account address linked to `account`, or `address(0)` if unset.
    function coreAccountOf(
        address account
    ) internal view returns (address) {
        return address(uint160(REGISTRY.linkOf(account)));
    }

    /// @notice Returns the decoded `(epoch, highestR, core)` link for `account`.
    function linkOf(
        address account
    ) internal view returns (uint32 epoch, uint32 highestR, address core) {
        return decodeLink(REGISTRY.linkOf(account));
    }

    /// @notice Pack a 224-bit HyperCore account link word: `epoch << 192 | highestR << 160 | core`.
    function encodeLink(uint32 epoch, uint32 highestR, address core) internal pure returns (uint256) {
        return (uint256(epoch) << 192) | (uint256(highestR) << 160) | uint256(uint160(core));
    }

    /// @notice Unpack a 224-bit HyperCore account link word into `(epoch, highestR, core)`.
    function decodeLink(
        uint256 link
    ) internal pure returns (uint32 epoch, uint32 highestR, address core) {
        epoch = uint32(link >> 192);
        highestR = uint32(link >> 160);
        core = address(uint160(link));
    }

    // --------------------------------------------------------- callback fee quoting (via 0x3335 REGISTRY)

    /// @notice Quotes the exact on-chain minimum verdict cost, per-fill cost, and escrow reserve for `action` + `opts`.
    /// @dev Uses `REGISTRY.callbackCostOf(action, callbackGasLimit, gasPrice)` (exact for both scalar & batch actions)
    ///      and `REGISTRY.fillCallbackCost(fillGasLimit, gasPrice)` (accounts for the 64-byte larger `onFillVerdict`).
    ///      Requires a positive `opts.callbackGasPrice >= REGISTRY.minCallbackGasPrice()` (reverts
    ///      `CallbackGasPriceBelowFloor` otherwise) so callers cannot quote with `0` and later revert on emit.
    ///      Returns `(0, 0, 0)` when `opts.callbackTo == address(0)`.
    ///
    ///      **Recommended headroom:** `0x3335` quotes L1 poster data gas at `1.0x`, whereas the off-chain deliverer
    ///      sizes delivery transactions with a `9/8` (`1.125x`) poster-price margin and holds any
    ///      callback whose worst-case delivery cost exceeds `maxVerdictFee` or `maxFillFee` (batch verdicts are most
    ///      sensitive because L1 data gas is a larger share of the quote). Integrators choose their own caps; set
    ///      `opts.callbackGasPrice` to at least `1.5x–2x` `REGISTRY.minCallbackGasPrice()` and set `opts.maxVerdictFee`
    ///      / `opts.maxFillFee` to `1.5x` the quoted `verdictCost` / `fillCostPerCopy` (`> 1.125x` to clear the poster
    ///      margin plus L1 data-price movement between emit and delivery). Unused reserve is refunded back to escrow.
    /// @param action The encoded action payload about to be emitted (used to size batch verdict calldata & modify count).
    /// @param opts The `IntentOptions` struct (uses `callbackTo`, `callbackGasLimit`, `callbackGasPrice`, `maxFills`, `addFills`, `fillGasLimit`).
    /// @return verdictCost Minimum on-chain verdict callback cost at `gasPrice` (set `opts.maxVerdictFee >= verdictCost`; `1.5x` recommended).
    /// @return fillCostPerCopy Minimum on-chain cost of one fill callback at `gasPrice` (set `opts.maxFillFee >= fillCostPerCopy`; `1.5x` recommended), or `0` if no fills.
    /// @return totalReserve Minimum HYPE reserved from escrow at bare `1.0x` caps (`verdictCost + fillCostPerCopy * fillCopies`); scale to match any headroom applied to `maxVerdictFee` / `maxFillFee`.
    function quoteCallback(
        bytes memory action,
        IEL1Write.IntentOptions memory opts
    ) internal view returns (uint256 verdictCost, uint256 fillCostPerCopy, uint256 totalReserve) {
        if (opts.callbackTo == address(0)) return (0, 0, 0);

        uint256 floorPrice = REGISTRY.minCallbackGasPrice();
        uint64 gasPrice = opts.callbackGasPrice;
        if (gasPrice == 0 || uint256(gasPrice) < floorPrice) {
            revert IEL1Write.CallbackGasPriceBelowFloor(gasPrice, floorPrice);
        }

        verdictCost = REGISTRY.callbackCostOf(action, opts.callbackGasLimit, gasPrice);
        totalReserve = verdictCost;

        uint256 fillCopies = uint256(opts.maxFills);
        if (opts.addFills > 0) {
            fillCopies += uint256(opts.addFills) * _modifyElements(action);
        }
        if (fillCopies > 0) {
            fillCostPerCopy = REGISTRY.fillCallbackCost(opts.fillGasLimit, gasPrice);
            totalReserve += fillCostPerCopy * fillCopies;
        }
    }

    // --------------------------------------------------------- cloid & intentId derivation

    /// @notice Client order id filled by the precompile for a zero-cloid scalar order (`top 128 bits`, or `1` if zero).
    function cloidFor(
        bytes32 intentId
    ) internal pure returns (uint128) {
        uint128 top = uint128(uint256(intentId) >> 128);
        return top == 0 ? 1 : top;
    }

    /// @notice Client order id derived by the enclave for a zero-cloid batch element at `index`.
    function batchCloid(bytes32 intentId, uint32 index) internal pure returns (uint128) {
        uint128 top = uint128(uint256(keccak256(abi.encodePacked(intentId, index))) >> 128);
        return top == 0 ? 1 : top;
    }

    /// @notice Derives all `count` element cloids for a batch intent in order.
    function batchCloids(bytes32 intentId, uint32 count) internal pure returns (uint128[] memory) {
        uint128[] memory cloids = new uint128[](count);
        for (uint32 i = 0; i < count; i++) {
            cloids[i] = batchCloid(intentId, i);
        }
        return cloids;
    }

    // --------------------------------------------------------- internals

    function _modifyElements(
        bytes memory action
    ) private pure returns (uint256) {
        if (action.length < 4) return 0;
        uint24 id = (uint24(uint8(action[1])) << 16) | (uint24(uint8(action[2])) << 8) | uint24(uint8(action[3]));
        if (id == 0x010000) return 1; // MODIFY_ORDER
        if ((id == 0x010103 || id == 0x010105) && action.length >= 36) {
            uint256 count;
            assembly ("memory-safe") {
                count := mload(add(action, 36))
            }
            return count;
        }
        return 0;
    }
}
