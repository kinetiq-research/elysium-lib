// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ElysiumCoreLinked} from "elysium-lib/contracts/ElysiumCoreLinked.sol";
import {ICoreAccount} from "elysium-lib/interfaces/ICoreAccount.sol";
import {IEL1Write} from "elysium-lib/interfaces/IEL1Write.sol";
import {IEL1WriteVerdictReceiver} from "elysium-lib/interfaces/IEL1WriteCallback.sol";
import {EL1Actions} from "elysium-lib/libraries/el1write/EL1Actions.sol";
import {EL1Write} from "elysium-lib/libraries/el1write/EL1Write.sol";
import {FillStreamLib} from "elysium-lib/libraries/el1write/FillStreamLib.sol";
import {VerdictLib} from "elysium-lib/libraries/el1write/VerdictLib.sol";

/// @title CoreLinkedProtocol
/// @notice Minimal Elysium protocol contract paired with a HyperEVM `CoreAccount` via `ElysiumCoreLinked`.
///         Supports both factory deployment paths documented in `docs/CORE_ACCOUNT.md`:
///         1. **Same-address (`CREATE3`)**: deploy via `ElysiumAccountFactory.deployElysium(userSalt, creationCode)`
///            with `accountFactory_ != address(0)` and `coreAccount_ == address(0)` (links `address(this)` in the
///            constructor), then deploy the companion `CoreAccount` at the exact same address via
///            `CoreAccountFactory.deployCoreAccount(userSalt, cfg)` on HyperEVM.
///         2. **Separate-address (existing contract)**: deploy directly (`accountFactory_ == address(0)`,
///            `coreAccount_ == address(0)`), deploy the HyperEVM `CoreAccount` via
///            `CoreAccountFactory.deployDirectForExistingElysium(address(this), userSalt, cfg)`, and call
///            `linkExistingCoreAccount(epoch, coreAccount)`.
/// @dev Pass `owner_` explicitly as a constructor argument — under `ElysiumAccountFactory.deployElysium`, `msg.sender`
///      in the constructor is Solady's `CREATE3` stub, not the deploying EOA.
contract CoreLinkedProtocol is ElysiumCoreLinked, IEL1WriteVerdictReceiver {
    using FillStreamLib for FillStreamLib.Store;

    uint64 public constant CALLBACK_GAS_LIMIT = 200_000;
    uint256 public constant VERDICT_REACTION_GAS = 40_000;
    uint256 public constant VERDICT_OVERHEAD_GAS = 30_000;
    /// @notice Recommended `1.5x` cap headroom over bare `EL1Write.quoteCallback` (`> 9/8` deliverer poster margin).
    uint256 public constant FEE_HEADROOM_NUM = 3;
    uint256 public constant FEE_HEADROOM_DEN = 2;

    address public immutable owner;

    event OrderEmitted(bytes32 indexed intentId, uint128 indexed cloid, uint32 indexed perp, uint256 reserved);
    event VerdictSettled(bytes32 indexed intentId, uint8 rawStatus, uint8 normalizedStatus, uint128 filledSz);

    error NotOwner();
    error CoreLinkAlreadyInitialized();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param owner_ Protocol admin address (passed explicitly; never `msg.sender` under `CREATE3`).
    /// @param epoch_ Initial enclave shard key epoch.
    /// @param accountFactory_ Elysium `ElysiumAccountFactory` address (`F`) for same-address deployments, or
    ///                        `address(0)` when deploying standalone for an existing/separate-address `CoreAccount`.
    /// @param coreAccount_ Optional pre-deployed separate-address HyperEVM `CoreAccount`; pass `address(0)` when
    ///                     deploying same-address (`accountFactory_ != address(0)`) or linking later via
    ///                     `linkExistingCoreAccount`.
    constructor(address owner_, uint32 epoch_, address accountFactory_, address coreAccount_) {
        if (owner_ == address(0)) revert CoreLinkZeroAddress();
        owner = owner_;

        if (accountFactory_ != address(0)) {
            // Same-address path: verifies `ElysiumAccountFactory.elysiumDeployment(address(this))` and links `address(this)`.
            _initCoreLink(epoch_, address(this), accountFactory_);
        } else if (coreAccount_ != address(0)) {
            // Separate-address path with pre-known CoreAccount.
            _initCoreLink(epoch_, coreAccount_, address(0));
        }
    }

    // --------------------------------------------------------- separate-address linking & admin

    /// @notice Links this standalone Elysium contract to a separate-address HyperEVM `CoreAccount` deployed via
    ///         `CoreAccountFactory.deployDirectForExistingElysium`.
    function linkExistingCoreAccount(uint32 epoch_, address coreAccount_) external onlyOwner {
        if (coreAccount() != address(0)) revert CoreLinkAlreadyInitialized();
        _initCoreLink(epoch_, coreAccount_, address(0));
    }

    /// @notice Dispatches an Outbox-authenticated call (`CoreAccount.execute`, `bridgeFromCore`, etc.) via `ArbSys`.
    function dispatchToCoreAccount(
        bytes calldata callData
    ) external payable onlyOwner returns (uint256 withdrawalId) {
        return _sendToCoreAccount(callData, msg.value);
    }

    /// @notice Authorizes an enclave shard parent key migration on HyperEVM via Arbitrum Outbox.
    /// @dev Required once `CoreAccount.ownerActionsEnabled` is `false` (or ownership is renounced), because the
    ///      HyperEVM `owner` can no longer call `updateShardParent` directly. Follow up with `rotateAndSync`
    ///      once the Outbox message executes on HyperEVM so HyperCore approves an agent under `newEpoch`.
    function migrateShardParent(
        uint32 newEpoch,
        bytes32 newParentX,
        bool newParentYOdd
    ) external onlyOwner returns (uint256 withdrawalId) {
        return _sendToCoreAccount(
            abi.encodeCall(ICoreAccount.updateShardParent, (newEpoch, newParentX, newParentYOdd)), 0
        );
    }

    /// @notice Revokes a compromised enclave agent key so its verdict/fill signatures are immediately rejected.
    function revokeAgent(
        address agent
    ) external onlyOwner {
        _revokeAgent(agent);
    }

    // --------------------------------------------------------- EL1Write emit & sealed verdict receiver

    /// @notice Emits a GTC limit order with a sealed `onVerdict` callback using the synced `CoreAccount` agent.
    function placeLimitOrder(
        uint32 perp,
        bool isBuy,
        uint64 limitPx1e8,
        uint64 sz1e8,
        uint64 callbackGasPrice
    ) external payable onlyOwner returns (bytes32 intentId, uint128 cloid, uint256 totalReserve) {
        bytes memory action = EL1Actions.limitOrder(perp, isBuy, limitPx1e8, sz1e8, false, EL1Actions.TIF_GTC, 0);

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
            maxFills: 0,
            fillGasLimit: 0,
            minFillNotional: 0,
            addFills: 0
        });

        (uint256 vCost,,) = EL1Write.quoteCallback(action, opts);
        opts.maxVerdictFee = (vCost * FEE_HEADROOM_NUM) / FEE_HEADROOM_DEN;
        totalReserve = opts.maxVerdictFee;

        intentId = EL1Write.CANONICAL.emitIntentWithOptions{value: msg.value}(action, opts);
        _recordIntentAgent(intentId);
        cloid = EL1Write.cloidFor(intentId);

        emit OrderEmitted(intentId, cloid, perp, totalReserve);
    }

    /// @inheritdoc IEL1WriteVerdictReceiver
    function onVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata signature
    ) external override {
        VerdictLib.requireSignedBy(_activeIntentAgent(intentId), intentId, status, coreHeight, filledSz, signature);
        VerdictLib.requireGas(VerdictLib.forwardable(VERDICT_REACTION_GAS, VERDICT_OVERHEAD_GAS));

        FillStreamLib.defaultStore().notePlace(intentId, status, filledSz);
        emit VerdictSettled(intentId, status, VerdictLib.statusOrUnknown(status), filledSz);
    }

    // --------------------------------------------------------- diagnostics

    /// @notice Returns the live `0x3335` link, synced agent, and expected aliased HyperEVM retryable sender.
    function linkStatus()
        external
        view
        returns (uint32 epoch, uint32 highestR, address linkedCore, address activeAgent, address aliasedCore)
    {
        (epoch, highestR, linkedCore) = EL1Write.linkOf(address(this));
        activeAgent = currentAgent();
        aliasedCore = aliasedCoreAccount();
    }
}
