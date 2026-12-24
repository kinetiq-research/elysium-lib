// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {IBridge, IInbox, IOutbox} from "../../interfaces/IArbitrumBridge.sol";
import {ICoreAccount} from "../../interfaces/ICoreAccount.sol";
import {AgentDerivation} from "../../libraries/hyperevm/AgentDerivation.sol";
import {HyperCoreBridge} from "../../libraries/hyperevm/HyperCoreBridge.sol";
import {L1Read} from "../../libraries/hyperevm/L1Read.sol";
import {L1Write} from "../../libraries/hyperevm/L1Write.sol";

/**
 * @title CoreAccount
 * @notice Default HyperEVM Core-account companion contract linked to an Elysium contract using `EL1Write`.
 *
 * @dev Architecture & security invariants:
 *      - **Programmatic HyperCore account:** `CoreWriter` (`0x3333...3333`) attributes actions to `msg.sender`,
 *        so `address(this)` IS the HyperCore account. Deployable via `CoreAccountFactory` (`CREATE3` + EIP-1167
 *        minimal proxy) at the exact same address as the linked Elysium contract (plain contract, UUPS proxy, or
 *        Diamond) or standalone via `initialize`. Exposes no upgrade function so the HyperEVM Core account stays immutable.
 *      - **Elysium-sovereign two-tier authorization:**
 *        1. `linkedElysium` (via Arbitrum `Bridge` + `Outbox.l2ToL1Sender()`): ALWAYS has full, unconditional
 *           authority over every action (CoreWriter, bridging including deposit wallets, arbitrary `execute`/`executeBatch`,
 *           rotation, `updateShardParent`, `setOwnerActionsEnabled`, and sovereign ownership control via
 *           `transferOwnership` / `renounceOwnership`). This contract is an extension of the linked Elysium contract
 *           and can always immediately revoke or replace a compromised `owner` (clearing any `pendingOwner`).
 *        2. `owner` (OpenZeppelin `Ownable2StepUpgradeable`, optional `address(0)` for 100% Elysium-only mode):
 *           - When `owner == address(0)` (at init or after `renounceOwnership()` by `owner` or `linkedElysium`):
 *             NO HyperEVM key can call any function, including agent rotation or bridging (`ownerActionsEnabled` is forced `false`).
 *           - When `owner != address(0)` and `ownerActionsEnabled == false` (non-custodial ops mode): `owner` can ONLY
 *             call non-ruggable protocol ops:
 *             - Enclave agent rotation & sync (`rotateAndSync`, `syncRotationToElysium`) using Elysium's `parentX`,
 *             - Self-directed bridging (`bridgeToCore` for HYPE/USDC/direct HIP-1 only, `bridgeFromCore`,
 *               `bridgeToElysium`), always crediting `address(this)` or `linkedElysium` and paying retryable fees
 *               from `msg.value`.
 *             `owner` CANNOT move funds outside `{linkedElysium, address(this)}`, bridge Kinetiq deposit-wallet tokens,
 *             invoke CoreWriter, run `execute`, change `parentX`, add arbitrary API wallets, or re-enable `ownerActionsEnabled`.
 *           - When `owner != address(0)` and `ownerActionsEnabled == true` (guarded launch): `owner` also has full
 *             access to privileged actions and may later disable `ownerActionsEnabled` via `setOwnerActionsEnabled(false)`
 *             or renounce ownership completely via `renounceOwnership()`.
 *      - **CoreWriter coverage:** any CoreWriter action goes through `execute` / `executeBatch` with
 *        `target == CORE_WRITER`, e.g. `vaultTransfer` (2), master-only `spotSend` (6), `sendAsset` (13), `approveBuilderFee` (12),
 *        `finalizeEvmContract` (8), or a manual `addApiWallet` (9). Callers are already fully trusted, so no action is
 *        blocked; a manual approval under an empty name replaces the default API wallet, and one under `"cw-a"`/
 *        `"cw-b"`/`"cw-c"` replaces a rotation slot. Agent-signable trading actions are better sent with `EL1Write`.
 *      - **Agent rotation (`EL1Write`):**
 *        - Derives enclave agents on-chain via `AgentDerivation.deriveAgent` (~3.8k gas `ecrecover`).
 *        - Uses unpredictable `blockhash(block.number - 1)` jumps (`JUMP_RANGE = 1 << 16`)
 *          and always chooses `r >= 1` (`baseR + jump`) so `EL1Write.advanceHighestR` never collides with initial `0`.
 *        - Pre-checks `L1Read.coreUserExists(address(this))` (fails fast if unactivated or squatted as another
 *          account's API wallet — activate the predicted address on HyperCore BEFORE deploying; see `docs/CORE_ACCOUNT.md` §6)
 *          and reverts `CandidateDusted` if the drawn agent is already a HyperCore user (dusted); the next block draws a fresh candidate.
 *        - Cycles 3 non-empty names (`"cw-a"`, `"cw-b"`, `"cw-c"`) via monotonic `rotationCount % 3` (strict
 *          round-robin replacing the oldest slot, avoiding `r % 3` collisions under random jumps).
 *        - HyperCore API-wallet approvals expire (up to ~180 days; observed remaining validity as short as ~60 days)
 *          and are dropped if the account's HyperCore balance reaches zero. Watch `extraAgents.validUntil` offchain
 *          and call `rotateAndSync` periodically ahead of expiry; Elysium-only contracts (`owner == address(0)`)
 *          must retain a `_sendToCoreAccount` path to trigger `rotateAndSync` / `syncRotationToElysium`.
 *        - `rotateAndSync` / `syncRotationToElysium` send an `Inbox.unsafeCreateRetryableTicket`
 *          to `elysiumAccount.onAgentRotated(epoch, r, agent)`: the agent the latest rotation approved and the epoch
 *          it was derived under, so `CoreWriter` approval (~350 ms) lands on HyperCore before Elysium moves its link
 *          (~1–2 min) and records `agent` in `knownAgents`.
 */
contract CoreAccount is Initializable, Ownable2StepUpgradeable, ReentrancyGuardTransient, ICoreAccount {
    // --------------------------------------------------------- constants

    /// @notice Unpredictable forward jump range per rotation (`2^16 = 65,536`):
    ///         gives ~131k rotations across `uint32` while keeping pre-dusting ahead economically prohibitive (~$72k/rotation).
    uint32 public constant JUMP_RANGE = 1 << 16;

    /// @notice Number of named API-wallet slots cycled in strict round-robin (`"cw-a"`, `"cw-b"`, `"cw-c"`).
    uint8 public constant NAME_SLOTS = 3;

    // --------------------------------------------------------- ERC-7201 storage

    /// @custom:storage-location erc7201:elysium.storage.CoreAccount
    struct AccountStorage {
        bool parentYOdd;
        uint8 model;
        uint32 epoch;
        uint32 highestR;
        uint32 rotationCount;
        bool ownerActionsEnabled;
        address elysiumAccount;
        bytes32 parentX;
        /// @dev The agent the latest rotation approved, for link `(lastAgentEpoch, highestR, address(this))`, and the
        ///      epoch it was derived under. Syncs ship exactly this triple, so Elysium never links (or names a signer
        ///      for) an agent HyperCore did not approve, even after `updateShardParent` moved `epoch` on.
        address lastAgent;
        uint32 lastAgentEpoch;
    }

    // keccak256(abi.encode(uint256(keccak256("elysium.storage.CoreAccount")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant ACCOUNT_STORAGE_SLOT = 0x8ba036241e336a049ff5009c41c7156da036929c54c80e9e58e8b2b88f447e00;

    function _store() private pure returns (AccountStorage storage $) {
        assembly {
            $.slot := ACCOUNT_STORAGE_SLOT
        }
    }

    // --------------------------------------------------------- modifiers

    modifier onlyAuthorized() {
        _checkAuthorized();
        _;
    }

    modifier onlyOwnerOrElysium() {
        _checkOwnerOrElysium();
        _;
    }

    function _checkAuthorized() private view {
        if (!_isAuthorized(_store())) revert Unauthorized();
    }

    function _checkOwnerOrElysium() private view {
        if (!_isOwnerOrElysium(_store())) revert Unauthorized();
    }

    // --------------------------------------------------------- constructor & initialization

    /// @dev Locks the implementation contract itself so it cannot be initialized directly.
    constructor() {
        _disableInitializers();
    }

    /// @notice Receives native HYPE from withdrawals, Core->EVM exits, or direct funding.
    receive() external payable {}

    /// @inheritdoc ICoreAccount
    function initialize(address elysiumAccount_, InitConfig calldata cfg_) external payable override initializer {
        if (elysiumAccount_ == address(0)) revert ZeroAddress();

        if (cfg_.owner != address(0)) {
            __Ownable_init(cfg_.owner);
        }

        AccountStorage storage $ = _store();
        $.elysiumAccount = elysiumAccount_;
        $.epoch = cfg_.epoch;
        $.parentX = cfg_.parentX;
        $.parentYOdd = cfg_.parentYOdd;
        $.model = cfg_.model;
        $.ownerActionsEnabled = cfg_.owner != address(0) && cfg_.ownerActionsEnabled;

        // Validate that `(parentX, parentYOdd)` lies on secp256k1 before committing state.
        agentFor(1);

        emit AccountInitialized(elysiumAccount_, cfg_.owner, cfg_.epoch, AgentDerivation.shardFor(address(this)));
    }

    // --------------------------------------------------------- configuration (linked Elysium, or owner if ownerActionsEnabled)

    /// @notice Updates enclave shard parent public key for a strictly newer epoch (e.g. shard key migration).
    function updateShardParent(uint32 newEpoch, bytes32 newParentX, bool newParentYOdd) external onlyAuthorized {
        AccountStorage storage $ = _store();
        if (newEpoch <= $.epoch) revert EpochNotMonotonic(newEpoch, $.epoch);
        $.epoch = newEpoch;
        $.parentX = newParentX;
        $.parentYOdd = newParentYOdd;

        // Validate range (`ParentXOutOfRange`) and on-curve (`RecoveryFailed`) before committing.
        agentFor($.highestR == type(uint32).max ? $.highestR : $.highestR + 1);
        emit ShardParentUpdated(newEpoch, newParentX, newParentYOdd);
    }

    /// @notice Enables or disables `owner`'s privileged actions.
    /// @dev Once set to `false`, `owner` can no longer re-enable it; only the linked Elysium contract can. While
    ///      `owner() == address(0)` it is normalized to `false` so any later owner appointment starts non-custodial.
    function setOwnerActionsEnabled(
        bool enabled
    ) external onlyAuthorized {
        bool effective = owner() != address(0) && enabled;
        _store().ownerActionsEnabled = effective;
        emit OwnerActionsEnabledUpdated(effective);
    }

    // --------------------------------------------------------- ownership (standard 2-step for owner; sovereign for linked Elysium)

    /// @notice Starts a 2-step ownership transfer (when called by `owner`), or immediately sets/revokes `owner`
    ///         (when called by the sovereign `linkedElysium` via Arbitrum `Bridge`/`Outbox`).
    /// @dev Direct 1-step replacement by `linkedElysium` atomically evicts any compromised `owner` and clears any
    ///      `pendingOwner` so a rogue `owner` cannot cancel or hijack the transfer. Passing `address(0)` from
    ///      `linkedElysium` also disables `ownerActionsEnabled` so any later owner appointment starts non-custodial.
    function transferOwnership(
        address newOwner
    ) public override {
        AccountStorage storage $ = _store();
        if (_isLinkedElysiumCaller($)) {
            _transferOwnership(newOwner);
            if (newOwner == address(0)) _disableOwnerActions($);
            return;
        }
        super.transferOwnership(newOwner);
    }

    /// @notice Revokes `owner` to `address(0)`, clears any `pendingOwner`, and disables `ownerActionsEnabled`.
    /// @dev Callable by either `owner` or the sovereign `linkedElysium` (via Arbitrum `Bridge`/`Outbox`),
    ///      transitioning the account into 100% Elysium-only mode where no HyperEVM key can call any function
    ///      (including agent rotation).
    function renounceOwnership() public override {
        AccountStorage storage $ = _store();
        if (!_isLinkedElysiumCaller($)) {
            _checkOwner();
        }
        _transferOwnership(address(0));
        _disableOwnerActions($);
    }

    function _disableOwnerActions(
        AccountStorage storage $
    ) private {
        if ($.ownerActionsEnabled) {
            $.ownerActionsEnabled = false;
            emit OwnerActionsEnabledUpdated(false);
        }
    }

    // --------------------------------------------------------- agent rotation (non-custodial: linked Elysium or owner)
    // A rotation always syncs: approving agents without telling Elysium would, by the third rotation, replace the name
    // slot of the agent Elysium still links to, and the enclave would sign for a deregistered agent.

    /// @inheritdoc ICoreAccount
    function rotateAndSync(
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external payable override onlyOwnerOrElysium nonReentrant returns (address agent, uint32 r, uint256 ticketId) {
        (agent, r) = _rotate();
        ticketId = _dispatchRotationSync(maxSubmissionCost, gasLimit, maxFeePerGas);
    }

    /// @inheritdoc ICoreAccount
    function syncRotationToElysium(
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external payable override onlyOwnerOrElysium nonReentrant returns (uint256 ticketId) {
        if (_store().lastAgent == address(0)) revert NoAgentApproved();
        return _dispatchRotationSync(maxSubmissionCost, gasLimit, maxFeePerGas);
    }

    /// @dev Ships the latest approval exactly as made: `(lastAgentEpoch, highestR, lastAgent)`. Never the current
    ///      `epoch`, which `updateShardParent` may have moved past the approval (that would link an agent derived from
    ///      the new parent key, which nobody approved).
    ///      Authorized callers (`linkedElysium`, or `owner` with `ownerActionsEnabled`) may pay retryable fees from
    ///      contract HYPE balance; non-custodial `owner` must cover fees via `msg.value`.
    function _dispatchRotationSync(
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) private returns (uint256 ticketId) {
        if (gasLimit == 0 || maxFeePerGas == 0) revert InvalidRetryableParams();
        AccountStorage storage $ = _store();
        uint256 fee = maxSubmissionCost + (gasLimit * maxFeePerGas);
        uint256 valueToSend;
        if (_isAuthorized($)) {
            _requireBalance(fee); // any shortfall in `msg.value` is drawn from the contract's HYPE balance
            valueToSend = msg.value > fee ? msg.value : fee;
        } else {
            if (msg.value < fee) revert InsufficientHypeBalance(fee, msg.value);
            valueToSend = msg.value;
        }

        address target = $.elysiumAccount;
        bytes memory data =
            abi.encodeWithSignature("onAgentRotated(uint32,uint32,address)", $.lastAgentEpoch, $.highestR, $.lastAgent);
        ticketId = IInbox(HyperCoreBridge.configForChain().inbox).unsafeCreateRetryableTicket{value: valueToSend}(
            target, 0, maxSubmissionCost, target, target, gasLimit, maxFeePerGas, data
        );
        emit RotationSyncedToElysium($.lastAgentEpoch, $.highestR, $.lastAgent, ticketId);
    }

    function _rotate() private returns (address agent, uint32 r) {
        AccountStorage storage $ = _store();

        // Fail fast if this contract has not been activated on HyperCore yet (otherwise CoreWriter silently drops addApiWallet).
        if (!L1Read.coreUserExists(address(this))) revert CoreAccountNotActivated();

        bytes32 parentHash = blockhash(block.number - 1);
        if (parentHash == bytes32(0)) revert NoEntropy();

        uint32 baseR = $.highestR;
        uint256 entropy = uint256(keccak256(abi.encodePacked(parentHash, address(this), baseR)));
        r = baseR + uint32(entropy % JUMP_RANGE) + 1; // checked: reverts on `uint32` overflow
        agent = agentFor(r);

        // A HyperCore user can never become an agent, so an attacker who dusted this address blocks it for good.
        // Retrying in the next block draws a fresh candidate from a new `blockhash`.
        if (L1Read.coreUserExists(agent)) revert CandidateDusted(agent);

        uint32 count = $.rotationCount;
        string memory name = _nameForSlot(count % NAME_SLOTS);

        // Update state before external CoreWriter call.
        $.highestR = r;
        $.rotationCount = count + 1;
        $.lastAgent = agent;
        $.lastAgentEpoch = $.epoch;

        L1Write.sendAddApiWallet(agent, name);
        emit AgentApproved(r, agent, name, count + 1);
    }

    // --------------------------------------------------------- arbitrary calls (including every CoreWriter action:
    // `execute(CORE_WRITER, 0, abi.encodeCall(ICoreWriter.sendRawAction, (L1Write.encodeAction(id, data))))`)

    /// @inheritdoc ICoreAccount
    function execute(
        address target,
        uint256 value,
        bytes calldata data
    ) external payable override onlyAuthorized nonReentrant returns (bytes memory result) {
        result = _executeCall(0, target, value, data);
    }

    /// @inheritdoc ICoreAccount
    function executeBatch(
        Call[] calldata calls
    ) external payable override onlyAuthorized nonReentrant returns (bytes[] memory results) {
        results = new bytes[](calls.length);
        for (uint256 i = 0; i < calls.length; i++) {
            results[i] = _executeCall(i, calls[i].target, calls[i].value, calls[i].data);
        }
    }

    function _executeCall(
        uint256 index,
        address target,
        uint256 value,
        bytes calldata data
    ) private returns (bytes memory result) {
        bool ok;
        (ok, result) = target.call{value: value}(data);
        if (!ok) revert CallFailed(index, result);
    }

    // --------------------------------------------------------- bridging (self-directed: non-custodial ops or authorized)

    /// @inheritdoc ICoreAccount
    function bridgeToCore(
        address token,
        uint64 coreToken,
        uint256 evmAmount,
        uint32 destinationDex
    ) external payable override onlyOwnerOrElysium nonReentrant returns (uint256 bridgedAmount) {
        AccountStorage storage $ = _store();
        bool authorized = _isAuthorized($);
        bool sweepAll = evmAmount == type(uint256).max;

        if (sweepAll) evmAmount = token == address(0) ? address(this).balance : _tokenBalance(token);

        bridgedAmount = HyperCoreBridge.bridgeTokenToCore(
            token, coreToken, address(this), evmAmount, destinationDex, sweepAll, authorized
        );
        if (bridgedAmount == 0) revert HyperCoreBridge.ZeroAmount();

        emit BridgedToCore(token, coreToken, bridgedAmount, destinationDex);
    }

    /// @inheritdoc ICoreAccount
    function bridgeFromCore(
        uint64 coreToken,
        uint64 coreWei,
        uint32 sourceDex
    ) external override onlyOwnerOrElysium nonReentrant {
        HyperCoreBridge.bridgeFromCore(coreToken, coreWei, sourceDex);
    }

    /// @inheritdoc ICoreAccount
    function bridgeToElysium(
        address token,
        address refundTo,
        uint256 amount,
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external payable override onlyOwnerOrElysium nonReentrant returns (uint256 bridgedAmount) {
        AccountStorage storage $ = _store();
        bool authorized = _isAuthorized($);
        uint256 fee = maxSubmissionCost + (gasLimit * maxFeePerGas);
        if (!authorized && msg.value < fee) revert InsufficientHypeBalance(fee, msg.value);

        if (token == address(0)) {
            if (amount == type(uint256).max) {
                if (address(this).balance <= fee) revert HyperCoreBridge.ZeroAmount();
                amount = address(this).balance - fee;
            } else {
                _requireBalance(amount + fee);
            }
            HyperCoreBridge.bridgeHypeToElysium($.elysiumAccount, amount, maxSubmissionCost, gasLimit, maxFeePerGas);
        } else {
            _requireBalance(fee);
            if (amount == type(uint256).max) {
                amount = _tokenBalance(token);
                if (amount == 0) revert HyperCoreBridge.ZeroAmount();
            }
            HyperCoreBridge.bridgeErc20ToElysium(
                token, $.elysiumAccount, refundTo, amount, maxSubmissionCost, gasLimit, maxFeePerGas
            );
        }

        bridgedAmount = amount;
        emit BridgedToElysium(token, $.elysiumAccount, bridgedAmount);
    }

    /// @dev Clear error instead of a bare revert when the contract's own HYPE must cover a value transfer.
    function _requireBalance(
        uint256 required
    ) private view {
        if (address(this).balance < required) revert InsufficientHypeBalance(required, address(this).balance);
    }

    function _tokenBalance(
        address token
    ) private view returns (uint256) {
        return IERC20(token).balanceOf(address(this));
    }

    // --------------------------------------------------------- views & diagnostics

    /// @inheritdoc ICoreAccount
    function elysiumAccount() external view override returns (address) {
        return _store().elysiumAccount;
    }

    /// @dev Strict round-robin API-wallet name for slot `0..2`. Never empty.
    function _nameForSlot(
        uint256 slot
    ) private pure returns (string memory) {
        uint256 s = slot % NAME_SLOTS;
        if (s == 0) return "cw-a";
        if (s == 1) return "cw-b";
        return "cw-c";
    }

    /// @inheritdoc ICoreAccount
    function agentFor(
        uint32 r
    ) public view override returns (address) {
        AccountStorage storage $ = _store();
        return AgentDerivation.deriveAgent(
            $.parentX,
            $.parentYOdd,
            HyperCoreBridge.configForChain().elysiumChainId,
            AgentDerivation.shardFor(address(this)),
            $.elysiumAccount,
            address(this),
            r,
            $.model
        );
    }

    /// @inheritdoc ICoreAccount
    function accountState() external view override returns (AccountState memory st) {
        AccountStorage storage $ = _store();
        st.elysiumAccount = $.elysiumAccount;
        st.ownerActionsEnabled = $.ownerActionsEnabled;
        st.epoch = $.epoch;
        st.shard = AgentDerivation.shardFor(address(this));
        st.parentX = $.parentX;
        st.parentYOdd = $.parentYOdd;
        st.model = $.model;
        st.highestR = $.highestR;
        st.rotationCount = $.rotationCount;
        st.lastAgent = $.lastAgent; // as approved: re-deriving after `updateShardParent` names an unapproved key
        st.lastAgentEpoch = $.lastAgentEpoch;
    }

    // --------------------------------------------------------- internal auth helpers

    function _isAuthorized(
        AccountStorage storage $
    ) private view returns (bool) {
        // `msg.sender` is never `address(0)`, so this is `false` while `owner() == address(0)`.
        return _isLinkedElysiumCaller($) || ($.ownerActionsEnabled && msg.sender == owner());
    }

    function _isOwnerOrElysium(
        AccountStorage storage $
    ) private view returns (bool) {
        return _isLinkedElysiumCaller($) || msg.sender == owner();
    }

    function _isLinkedElysiumCaller(
        AccountStorage storage $
    ) private view returns (bool) {
        address b = HyperCoreBridge.configForChain().bridge; // reverts `UnsupportedChain` off HyperEVM
        if (msg.sender != b) return false;
        address outbox = IBridge(b).activeOutbox();
        if (outbox == address(0)) return false;
        return IOutbox(outbox).l2ToL1Sender() == $.elysiumAccount;
    }
}
