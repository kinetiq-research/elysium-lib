// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EL1Read} from "elysium-lib/libraries/EL1Read.sol";
import {ElysiumTokenLib} from "elysium-lib/libraries/ElysiumTokenLib.sol";
import {EL1Actions} from "elysium-lib/libraries/el1write/EL1Actions.sol";
import {EL1Write} from "elysium-lib/libraries/el1write/EL1Write.sol";
import {FillStreamLib} from "elysium-lib/libraries/el1write/FillStreamLib.sol";
import {VerdictLib} from "elysium-lib/libraries/el1write/VerdictLib.sol";
import {IEL1Write} from "elysium-lib/interfaces/IEL1Write.sol";
import {IEL1WriteFillReceiver, IEL1WriteVerdictReceiver} from "elysium-lib/interfaces/IEL1WriteCallback.sol";

/// @title QuickstartTrader
/// @notice End-to-end minimal example for `docs/QUICKSTART.md`:
///         1. Links a HyperCore account on `0x3335` (`REGISTRY`) and verifies `linkOf` / `submitterInForce`.
///         2. Guards liveness (`EL1Read.requireLive`), reads `ElysiumTokenLib.markPx1e8`, quotes callbacks with a
///            positive `callbackGasPrice`, reserves escrow, emits an order, and records the emit-time agent.
///         3. Receives `onVerdict` and `onFillVerdict` callbacks (verifying `intentId` / `f.placedBy` against the
///            emit-time agent, checking gas before settling, and tracking fills via `FillStreamLib`).
///         4. Reconciles pending orders via `EL1Read.orderByCloid`, `openOrders`, and `userFillsInfo` before retrying
///            after silence, `STATUS_UNKNOWN` (`6`), or a `FILL_STOPPED` (`8`) fill report.
contract QuickstartTrader is IEL1WriteVerdictReceiver, IEL1WriteFillReceiver {
    using FillStreamLib for FillStreamLib.Store;

    uint64 public constant MAX_CORE_AGE_MS = 2_000;
    uint64 public constant CALLBACK_GAS_LIMIT = 200_000;
    uint64 public constant FILL_GAS_LIMIT = 150_000;
    uint256 public constant VERDICT_REACTION_GAS = 40_000;
    uint256 public constant VERDICT_OVERHEAD_GAS = 65_000;
    /// @notice Recommended `1.5x` cap headroom over bare `EL1Write.quoteCallback` (`> 9/8` deliverer poster margin).
    uint256 public constant FEE_HEADROOM_NUM = 3;
    uint256 public constant FEE_HEADROOM_DEN = 2;

    address public immutable owner;
    address public currentAgent;

    mapping(bytes32 intentId => address agent) public intentAgents;
    mapping(bytes32 intentId => uint128 cloid) public intentCloids;

    event OrderEmitted(bytes32 indexed intentId, uint128 indexed cloid, uint32 indexed perp, uint256 reserved);
    event VerdictSettled(bytes32 indexed intentId, uint8 rawStatus, uint8 normalizedStatus, uint128 filledSz);

    error NotOwner();
    error ZeroAgent();
    error CoreAccountNotActive(address coreAccount);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        address initialAgent
    ) {
        if (initialAgent == address(0)) revert ZeroAgent();
        owner = msg.sender;
        currentAgent = initialAgent;
    }

    receive() external payable {}

    // --------------------------------------------------------- 1. Link & Escrow Setup

    /// @notice Links this contract to an already-funded, agent-approved HyperCore account on `0x3335`.
    /// @dev Approve the derived enclave agent on HyperCore for `(address(this), coreAccount, highestR)` FIRST.
    function configureLink(
        uint32 epoch,
        uint32 highestR,
        address coreAccount,
        address activeAgent
    ) external onlyOwner {
        if (activeAgent == address(0)) revert ZeroAgent();
        if (!EL1Read.coreUserExists(coreAccount)) revert CoreAccountNotActive(coreAccount);
        EL1Write.setLink(epoch, highestR, coreAccount);
        currentAgent = activeAgent;
    }

    /// @notice Rotates the active agent tracked for subsequent emits; earlier intents keep their emit-time agent.
    function advanceLink(uint32 newHighestR, address newAgent) external onlyOwner {
        if (newAgent == address(0)) revert ZeroAgent();
        EL1Write.advanceHighestR(newHighestR);
        currentAgent = newAgent;
    }

    /// @notice Verifies the active `0x3335` link and `0x3333` (`CANONICAL`) submitter in force.
    function linkAndSubmitter()
        external
        view
        returns (uint32 epoch, uint32 highestR, address coreAccount, bytes32 submitter)
    {
        (epoch, highestR, coreAccount) = EL1Write.linkOf(address(this));
        submitter = EL1Write.CANONICAL.submitterInForce(address(this));
    }

    function fundEscrow() external payable onlyOwner {
        EL1Write.CANONICAL.fundCallbacks{value: msg.value}(address(this));
    }

    /// @notice Withdraws available HYPE from `callbackBalanceOf(address(this))` (including settled refunds) and
    ///         forwards it to `owner`.
    function withdrawEscrow(
        uint256 amount
    ) external onlyOwner {
        EL1Write.CANONICAL.withdrawCallbacks(amount);
        (bool ok,) = owner.call{value: amount}("");
        require(ok, "QuickstartTrader: hype transfer failed");
    }

    /// @return available  Uncharged escrow in `callbackBalanceOf` (withdrawable via `withdrawEscrow`).
    /// @return refundable Outstanding unsettled charges in `callbackRefundableOf` held by the collector
    ///                    (not directly withdrawable; unused portion returns to `available` on settlement).
    function escrowStatus() external view returns (uint256 available, uint256 refundable) {
        available = EL1Write.CANONICAL.callbackBalanceOf(address(this));
        refundable = EL1Write.CANONICAL.callbackRefundableOf(address(this));
    }

    // --------------------------------------------------------- 2. Guarded Read + Quote + Emit

    /// @notice Places a GTC limit order priced at the live `1e8` mark price (rounded to a valid HyperCore tick) with
    ///         sealed verdict & optional fill callbacks.
    /// @dev Pass `callbackGasPrice >= REGISTRY.minCallbackGasPrice()`. When sending this tx, populate `tx.accessList`
    ///      via `eth_createAccessList` because it reads `EL1Read` (`markPx` + `perpAssetInfo`). Converts `perp` index
    ///      to unified `asset` via `ElysiumTokenLib.perpAsset(perp)` so HIP-3 perps never collide with spot IDs.
    function placeLimitOrderAtMark(
        uint32 perp,
        bool isBuy,
        uint64 sz1e8,
        uint64 callbackGasPrice,
        uint8 maxFills
    ) external payable onlyOwner returns (bytes32 intentId, uint128 cloid, uint256 totalReserve) {
        // 1. Guard oracle freshness once at the entrypoint, then read and tick-round the 1e8 mark price.
        EL1Read.requireLive(MAX_CORE_AGE_MS);
        bytes memory action;
        {
            uint64 limitPx1e8 = ElysiumTokenLib.roundPxToTick1e8(
                ElysiumTokenLib.markPx1e8(perp), EL1Read.perpAssetInfo(perp).szDecimals, false, !isBuy
            );
            require(limitPx1e8 > 0, "QuickstartTrader: zero limitPx");

            // 2. Convert perp index -> unified asset ID and encode with cloid == 0 so the precompile fills cloidFor(intentId).
            action = EL1Actions.limitOrder(
                ElysiumTokenLib.perpAsset(perp), isBuy, limitPx1e8, sz1e8, false, EL1Actions.TIF_GTC, 0
            );
        }

        // 3. Build options with a positive callbackGasPrice (>= 2x floor recommended) BEFORE quoting.
        uint256 recommendedGasPrice = EL1Write.REGISTRY.minCallbackGasPrice() * 2;
        uint64 effectiveGasPrice =
            uint256(callbackGasPrice) >= recommendedGasPrice ? callbackGasPrice : uint64(recommendedGasPrice);
        IEL1Write.IntentOptions memory opts = IEL1Write.IntentOptions({
            confirmations: 1,
            callbackTo: address(this),
            callbackGasLimit: CALLBACK_GAS_LIMIT,
            callbackGasPrice: effectiveGasPrice,
            callbackPriorityFee: 0,
            maxVerdictFee: 0,
            maxFillFee: 0,
            blocking: false,
            maxFills: maxFills,
            fillGasLimit: maxFills > 0 ? FILL_GAS_LIMIT : 0,
            minFillNotional: 0,
            addFills: 0
        });

        // 4. Quote minimum reserve and apply 1.5x headroom (> 9/8 deliverer poster margin); unused escrow is refunded.
        (uint256 vCost, uint256 fCost,) = EL1Write.quoteCallback(action, opts);
        opts.maxVerdictFee = (vCost * FEE_HEADROOM_NUM) / FEE_HEADROOM_DEN;
        opts.maxFillFee = (fCost * FEE_HEADROOM_NUM) / FEE_HEADROOM_DEN;
        totalReserve = opts.maxVerdictFee + opts.maxFillFee * uint256(maxFills);

        // 5. Emit (sending msg.value to top up escrow inline, or 0 if pre-funded via fundEscrow).
        intentId = EL1Write.CANONICAL.emitIntentWithOptions{value: msg.value}(action, opts);
        intentAgents[intentId] = currentAgent;
        cloid = EL1Write.cloidFor(intentId);
        intentCloids[intentId] = cloid;

        emit OrderEmitted(intentId, cloid, perp, totalReserve);
    }

    // --------------------------------------------------------- 3. Callbacks (Verdict + Fills)

    /// @inheritdoc IEL1WriteVerdictReceiver
    function onVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata signature
    ) external override {
        // Verify against the emit-time agent; unfamiliar nonzero verdict statuses verify over the raw wire status.
        VerdictLib.requireSignedBy(intentAgents[intentId], intentId, status, coreHeight, filledSz, signature);
        VerdictLib.requireGas(VerdictLib.forwardable(VERDICT_REACTION_GAS, VERDICT_OVERHEAD_GAS));

        FillStreamLib.defaultStore().notePlace(intentId, status, filledSz);
        emit VerdictSettled(intentId, status, VerdictLib.statusOrUnknown(status), filledSz);
    }

    /// @inheritdoc IEL1WriteFillReceiver
    function onFillVerdict(bytes32 intentId, bytes calldata fill, bytes calldata signature) external override {
        // Decode first so we verify against the emit-time agent of `f.placedBy` (which survives rotations).
        VerdictLib.Fill memory f = VerdictLib.decodeFill(fill);
        VerdictLib.requireFillSignedBy(intentAgents[f.placedBy], intentId, fill, signature);
        FillStreamLib.defaultStore().applyFill(intentId, f);
    }

    // --------------------------------------------------------- 4. Reconciliation Before Retry

    /// @notice Inspects HyperCore via `EL1Read` before retrying after silence, `STATUS_UNKNOWN` (6), or `FILL_STOPPED` (8).
    function reconcileOrder(
        uint32 asset,
        uint128 cloid
    )
        external
        view
        returns (
            bool working,
            EL1Read.Order memory order,
            uint64 orderHeight,
            uint64 completeSinceMs,
            uint256 restingOnAsset,
            uint64 fillsNextSeq
        )
    {
        EL1Read.requireLive(MAX_CORE_AGE_MS);
        address coreAccount = EL1Write.coreAccountOf(address(this));
        (working, order, orderHeight, completeSinceMs) = EL1Read.orderByCloid(coreAccount, asset, cloid);
        (EL1Read.Order[] memory open,,) = EL1Read.openOrders(coreAccount, asset, 10);
        restingOnAsset = open.length;
        (, fillsNextSeq,,,) = EL1Read.userFillsInfo(coreAccount);
    }

    function rungPosition(
        bytes32 intentId
    ) external view returns (FillStreamLib.Rung memory) {
        return FillStreamLib.defaultStore().rungOf(intentId, 0);
    }
}
