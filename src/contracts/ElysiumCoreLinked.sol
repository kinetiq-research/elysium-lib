// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IArbSys} from "../interfaces/IArbitrumBridge.sol";
import {ICoreAccountFactory} from "../interfaces/ICoreAccountFactory.sol";
import {IElysiumAccountFactory} from "../interfaces/IElysiumAccountFactory.sol";
import {ICoreAccount} from "../interfaces/ICoreAccount.sol";
import {EL1Write} from "../libraries/el1write/EL1Write.sol";
import {AgentDerivation} from "../libraries/hyperevm/AgentDerivation.sol";

/**
 * @title ElysiumCoreLinked
 * @notice Minimal, ERC-7201-namespaced Elysium-side mixin for protocols paired with a HyperEVM `CoreAccount`.
 *
 * @dev Provides:
 *      1. Setup / deployment helpers (`_initCoreLink` for direct HyperEVM deploys, `_deployCoreAccountAtSameAddress`
 *         for L2 -> L1 withdrawal deploys). Linking to `address(this)` strictly requires `address(this)` to be
 *         deployed via `ElysiumAccountFactory.deployElysium` (works for both plain contracts and proxies). The
 *         Elysium `ElysiumAccountFactory` and the HyperEVM `CoreAccountFactory` share the same address `F`, so the
 *         `deployFromElysium` withdrawal is sent to `F` and executes on the HyperEVM factory.
 *      2. Authenticated L1 -> L2 retryable receiver `onAgentRotated(epoch, highestR, agent)` that verifies
 *         `msg.sender == _applyL1ToL2Alias(coreAccount)`, records `agent` as `currentAgent` and in `knownAgents`,
 *         and advances `EL1Write`.
 *      3. Emit-time verdict/fill signer binding: record `_recordIntentAgent(intentId)` at emit, verify verdicts
 *         against `_activeIntentAgent(intentId)` (or `_requireIntentAgent(intentId, VerdictLib.recover*(...))`),
 *         and verify fill reports against `f.placedBy` (`_activeIntentAgent(f.placedBy)` /
 *         `_requireIntentAgent(f.placedBy, VerdictLib.recoverFill(...))`). Call `_revokeAgent(agent)` from a gated
 *         admin function if an old key ever needs to be invalidated.
 *      4. Outbox command dispatch (`_sendToCoreAccount`) via `ArbSys.sendTxToL1`.
 */
abstract contract ElysiumCoreLinked {
    /// @notice Arbitrum Nitro `ArbSys` precompile on Elysium (`0x64`).
    address internal constant ARB_SYS = address(0x64);

    /// @notice Standard Arbitrum L1 -> L2 contract address alias offset (`0x1111...1111`).
    uint160 internal constant L1_TO_L2_ALIAS_OFFSET = uint160(0x1111000000000000000000000000000000001111);

    /// @custom:storage-location erc7201:elysium.storage.ElysiumCoreLinked
    struct CoreLinkedStorage {
        address coreAccount;
        mapping(address => bool) knownAgents;
        address currentAgent;
        mapping(bytes32 intentId => address agent) intentAgents;
    }

    // keccak256(abi.encode(uint256(keccak256("elysium.storage.ElysiumCoreLinked")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant CORE_LINKED_STORAGE_SLOT =
        0x5d867894247a613e308c2e75d27eebbdfa7f85e38a3d1caf2b9d6037010e4d00;

    event CoreAccountDeploymentRequested(
        address indexed coreAccount, uint256 indexed withdrawalId, uint256 initialHype
    );
    event CoreAccountActionDispatched(
        address indexed coreAccount, uint256 indexed withdrawalId, bytes4 indexed selector
    );
    event AgentRotationSynced(uint32 indexed epoch, uint32 indexed newHighestR, address indexed agent);
    event KnownAgentAdded(address indexed agent);
    event AgentRevoked(address indexed agent);

    error CoreLinkZeroAddress();
    error CoreLinkNotInitialized();
    error OnlyAliasedCoreAccount(address caller, address expected);
    error NotFactoryDeployment(address self, address accountFactory);
    error InvalidCoreAccountConfig();
    error UnknownAgent(address signer);
    error CurrentAgentNotSet();
    error IntentAgentAlreadyRecorded(bytes32 intentId);
    error WrongIntentAgent(bytes32 intentId, address recovered, address expected);

    /// @notice Allows receiving native HYPE from HyperEVM `bridgeToElysium(address(0), ...)` retryable tickets.
    receive() external payable virtual {}

    function _coreLinkedStore() private pure returns (CoreLinkedStorage storage $) {
        assembly {
            $.slot := CORE_LINKED_STORAGE_SLOT
        }
    }

    // --------------------------------------------------------- views

    /// @notice Linked HyperEVM `CoreAccount` address (equals `address(this)` in same-address deployments).
    function coreAccount() public view returns (address) {
        return _coreLinkedStore().coreAccount;
    }

    /// @notice Expected `msg.sender` on Elysium when `coreAccount` sends a retryable ticket from HyperEVM.
    function aliasedCoreAccount() public view returns (address) {
        address core = _coreLinkedStore().coreAccount;
        return core == address(0) ? address(0) : _applyL1ToL2Alias(core);
    }

    /// @notice Returns `true` if `agent` is currently an authorized verdict/fill signer for this contract.
    function isKnownAgent(
        address agent
    ) public view returns (bool) {
        return _coreLinkedStore().knownAgents[agent];
    }

    /// @notice Returns the active agent synced for new emits (`address(0)` before the first sync or if revoked).
    function currentAgent() public view returns (address) {
        return _coreLinkedStore().currentAgent;
    }

    /// @notice Returns the emit-time agent recorded for `intentId` (`address(0)` if never recorded).
    function intentAgent(
        bytes32 intentId
    ) public view returns (address) {
        return _coreLinkedStore().intentAgents[intentId];
    }

    // --------------------------------------------------------- retryable receiver (HyperEVM -> Elysium)

    /// @notice Receives `rotateAndSync` / `syncRotationToElysium` retryable tickets from
    ///         `coreAccount` on HyperEVM: `agent` was approved on HyperCore for `(newEpoch, newHighestR, coreAccount)`
    ///         before the ticket was sent.
    /// @dev Moves the `EL1Write` link strictly forward, sets `currentAgent = agent`, and records `agent` in
    ///      `knownAgents`. Stale, duplicate, or out-of-order tickets
    ///      (`newEpoch < curEpoch || newHighestR <= curHighestR`) return cleanly without advancing the link or
    ///      re-adding a previously revoked agent.
    function onAgentRotated(uint32 newEpoch, uint32 newHighestR, address agent) external virtual {
        CoreLinkedStorage storage $ = _coreLinkedStore();
        address core = $.coreAccount;
        if (core == address(0)) revert CoreLinkNotInitialized();
        address expected = _applyL1ToL2Alias(core);
        if (msg.sender != expected) revert OnlyAliasedCoreAccount(msg.sender, expected);
        if (agent == address(0)) revert CoreLinkZeroAddress();

        (uint32 curEpoch, uint32 curHighestR, address curCore) = EL1Write.linkOf(address(this));
        if (newEpoch < curEpoch || newHighestR <= curHighestR) return;

        $.knownAgents[agent] = true;
        $.currentAgent = agent;

        if (newEpoch == curEpoch && curCore == core) {
            EL1Write.advanceHighestR(newHighestR);
        } else {
            EL1Write.setLink(newEpoch, newHighestR, core);
        }
        emit AgentRotationSynced(newEpoch, newHighestR, agent);
        _afterAgentRotated(newEpoch, newHighestR, agent);
    }

    /// @dev Optional hook for subclasses, run after the link moved to `(newEpoch, newHighestR, coreAccount)`.
    function _afterAgentRotated(uint32 newEpoch, uint32 newHighestR, address agent) internal virtual {}

    // --------------------------------------------------------- agent verification & management

    /// @notice Records `currentAgent` as the expected signer for `intentId` at emit time.
    /// @dev Call in the same transaction that emits a place or modify intent.
    function _recordIntentAgent(
        bytes32 intentId
    ) internal returns (address agent) {
        agent = _coreLinkedStore().currentAgent;
        if (agent == address(0)) revert CurrentAgentNotSet();
        _recordIntentAgent(intentId, agent);
    }

    /// @notice Records an explicit `agent` as the expected signer for `intentId` at emit time.
    function _recordIntentAgent(bytes32 intentId, address agent) internal {
        if (agent == address(0)) revert CoreLinkZeroAddress();
        CoreLinkedStorage storage $ = _coreLinkedStore();
        if ($.intentAgents[intentId] != address(0)) revert IntentAgentAlreadyRecorded(intentId);
        $.intentAgents[intentId] = agent;
    }

    /// @notice Returns the emit-time agent recorded for `intentId` if still authorized (not revoked),
    ///         else `address(0)` (so `VerdictLib.require*SignedBy` reverts `AgentNotSet`).
    /// @dev Pass `intentId` for scalar/batch verdicts and `f.placedBy` for fill reports.
    function _activeIntentAgent(
        bytes32 intentId
    ) internal view returns (address) {
        CoreLinkedStorage storage $ = _coreLinkedStore();
        address expected = $.intentAgents[intentId];
        return (expected != address(0) && $.knownAgents[expected]) ? expected : address(0);
    }

    /// @notice Verifies that `signer` matches the active (non-revoked) emit-time agent recorded for `intentId`.
    /// @dev Pass `intentId` for scalar/batch verdicts (`VerdictLib.recover` / `recoverBatch`) and `f.placedBy`
    ///      for fill reports (`VerdictLib.recoverFill` after `VerdictLib.decodeFill`).
    function _requireIntentAgent(bytes32 intentId, address signer) internal view {
        address expected = _activeIntentAgent(intentId);
        if (expected == address(0)) revert UnknownAgent(signer);
        if (signer != expected) revert WrongIntentAgent(intentId, signer, expected);
    }

    /// @notice Reverts `UnknownAgent` if `signer` is zero or not in `knownAgents`.
    /// @dev Prefer `_recordIntentAgent` + `_activeIntentAgent` / `_requireIntentAgent` (using `f.placedBy`
    ///      for fills) so each intent is bound strictly to its emit-time agent.
    function _requireKnownAgent(
        address signer
    ) internal view {
        if (signer == address(0) || !_coreLinkedStore().knownAgents[signer]) {
            revert UnknownAgent(signer);
        }
    }

    /// @notice Manually sets `currentAgent` and marks `agent` in `knownAgents` (e.g. for an agent approved
    ///         outside `CoreAccount`). Gate callers carefully: this decides whose signatures are accepted.
    function _setCurrentAgent(
        address agent
    ) internal {
        if (agent == address(0)) revert CoreLinkZeroAddress();
        CoreLinkedStorage storage $ = _coreLinkedStore();
        $.currentAgent = agent;
        if (!$.knownAgents[agent]) {
            $.knownAgents[agent] = true;
            emit KnownAgentAdded(agent);
        }
    }

    /// @notice Manually adds `agent` to `knownAgents` (e.g. for an agent approved outside `CoreAccount`).
    ///         Gate callers carefully: this decides whose verdict/fill signatures are accepted.
    function _addKnownAgent(
        address agent
    ) internal {
        if (agent == address(0)) revert CoreLinkZeroAddress();
        _coreLinkedStore().knownAgents[agent] = true;
        emit KnownAgentAdded(agent);
    }

    /// @notice Removes `agent` from `knownAgents` (and clears `currentAgent` if it matched) so its signatures
    ///         are no longer accepted.
    function _revokeAgent(
        address agent
    ) internal {
        CoreLinkedStorage storage $ = _coreLinkedStore();
        delete $.knownAgents[agent];
        if ($.currentAgent == agent) delete $.currentAgent;
        emit AgentRevoked(agent);
    }

    // --------------------------------------------------------- setup & cross-chain deployment

    /// @notice Stores `coreAccount_` and registers `EL1Write.setLink(epoch_, 0, coreAccount_)`.
    /// @dev When `coreAccount_ == address(this)` (same-address mode), verifies `address(this)` was deployed via
    ///      `accountFactory_.deployElysium` (works inside a plain contract's constructor or a proxy's initializer).
    ///      For separate-address Core accounts, `accountFactory_` is unused (pass `address(0)`).
    function _initCoreLink(uint32 epoch_, address coreAccount_, address accountFactory_) internal {
        if (coreAccount_ == address(0)) revert CoreLinkZeroAddress();
        if (coreAccount_ == address(this)) _requireFactoryDeployment(accountFactory_);
        _coreLinkedStore().coreAccount = coreAccount_;
        EL1Write.setLink(epoch_, 0, coreAccount_);
    }

    /// @notice Verifies `address(this)` was deployed by `accountFactory_.deployElysium`, sets the `EL1Write`
    ///         link, and requests HyperEVM `CoreAccount` deployment at `address(this)` via `ArbSys.sendTxToL1`.
    /// @dev `accountFactory_` is the Elysium `ElysiumAccountFactory` at `F`; the withdrawal targets the HyperEVM
    ///      `CoreAccountFactory`, which lives at the same address `F`.
    function _deployCoreAccountAtSameAddress(
        address accountFactory_,
        ICoreAccount.InitConfig memory cfg_,
        uint256 initialHype_
    ) internal returns (uint256 withdrawalId) {
        _initCoreLink(cfg_.epoch, address(this), accountFactory_);
        _validateCoreConfig(cfg_);

        (address deployer, bytes32 userSalt) = IElysiumAccountFactory(accountFactory_).elysiumDeployment(address(this));

        bytes memory data = abi.encodeCall(ICoreAccountFactory.deployFromElysium, (deployer, userSalt, cfg_));
        withdrawalId = IArbSys(ARB_SYS).sendTxToL1{value: initialHype_}(accountFactory_, data);
        emit CoreAccountDeploymentRequested(address(this), withdrawalId, initialHype_);
    }

    // --------------------------------------------------------- command dispatch (Elysium -> HyperEVM)

    /// @notice Dispatches an authenticated call (`execute` of a CoreWriter action, `bridgeFromCore`, etc.)
    ///         from this Elysium contract to its linked HyperEVM `CoreAccount` via `ArbSys.sendTxToL1`.
    function _sendToCoreAccount(bytes memory callData, uint256 value) internal returns (uint256 withdrawalId) {
        address core = _coreLinkedStore().coreAccount;
        if (core == address(0)) revert CoreLinkNotInitialized();

        withdrawalId = IArbSys(ARB_SYS).sendTxToL1{value: value}(core, callData);
        bytes4 sel;
        if (callData.length >= 4) {
            assembly {
                sel := mload(add(callData, 32))
            }
        }
        emit CoreAccountActionDispatched(core, withdrawalId, sel);
    }

    // --------------------------------------------------------- internal helpers

    /// @notice The address an L1 (HyperEVM) contract appears as when it calls Elysium through a retryable ticket.
    /// @dev Same as Arbitrum's `AddressAliasHelper.applyL1ToL2Alias`
    ///      (OffchainLabs/nitro-contracts `src/libraries/AddressAliasHelper.sol`), inlined rather than imported.
    function _applyL1ToL2Alias(
        address l1Address
    ) internal pure returns (address l2Address) {
        unchecked {
            l2Address = address(uint160(l1Address) + L1_TO_L2_ALIAS_OFFSET);
        }
    }

    function _requireFactoryDeployment(
        address accountFactory_
    ) private view {
        if (accountFactory_ == address(0)) revert CoreLinkZeroAddress();
        (address deployer,) = IElysiumAccountFactory(accountFactory_).elysiumDeployment(address(this));
        if (deployer == address(0)) revert NotFactoryDeployment(address(this), accountFactory_);
    }

    function _validateCoreConfig(
        ICoreAccount.InitConfig memory cfg_
    ) private pure {
        if (cfg_.parentX == bytes32(0) || uint256(cfg_.parentX) >= AgentDerivation.N) revert InvalidCoreAccountConfig();
    }
}
