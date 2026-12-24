// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {HyperCoreBridge} from "../libraries/hyperevm/HyperCoreBridge.sol";

/// @title ICoreAccount
/// @notice Interface for HyperEVM Core-account companion contracts linked to Elysium `EL1Write` contracts.
interface ICoreAccount {
    struct InitConfig {
        /// @notice Initial owner (EOA, Safe, Timelock, or `address(0)` for immutable Elysium-only control).
        address owner;
        /// @notice Enclave derivation epoch (`uint32`, matching `EL1Write.REGISTRY`).
        uint32 epoch;
        /// @notice Enclave shard parent public key X-coordinate (`< secp256k1.N`).
        bytes32 parentX;
        /// @notice Enclave shard parent public key Y-parity (`true` = odd / `0x03`, `false` = even / `0x02`).
        bool parentYOdd;
        /// @notice Enclave derivation model byte (`0` = Model A, `1` = Model B).
        uint8 model;
        /// @notice Allow `owner` to invoke custodial/privileged actions (CoreWriter, deposit-wallet bridging, arbitrary
        ///         calls, config). When `false`, only `linkedElysium` has full control, and `owner` is restricted to
        ///         non-custodial ops (agent rotation/sync and self-directed bridging for HYPE, USDC, direct HIP-1,
        ///         HyperCore -> HyperEVM, and HyperEVM -> `linkedElysium`, paying retryable fees from `msg.value`).
        ///         Forced `false` when `owner == address(0)` (100% Elysium-only mode).
        bool ownerActionsEnabled;
    }

    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    /// @notice Everything the account stores, for offchain verification and enclave syncing. HyperCore state and
    ///         balances are not included: read them with `L1Read` or RPC.
    struct AccountState {
        address elysiumAccount;
        /// @notice Whether `owner` may call privileged actions (always `false` while `owner() == address(0)`).
        bool ownerActionsEnabled;
        /// @notice Current derivation epoch and shard parent key; `agentFor(r)` derives under these.
        uint32 epoch;
        uint16 shard;
        bytes32 parentX;
        bool parentYOdd;
        uint8 model;
        uint32 highestR;
        uint32 rotationCount;
        /// @notice The agent the latest rotation approved and the epoch it was derived under (which can be below
        ///         `epoch` after `updateShardParent`), or `address(0)` before the first rotation.
        address lastAgent;
        uint32 lastAgentEpoch;
    }

    // --------------------------------------------------------- events

    event AccountInitialized(address indexed elysiumAccount, address indexed owner, uint32 epoch, uint16 shard);
    event AgentApproved(uint32 indexed r, address indexed agent, string name, uint32 rotationCount);
    /// @notice A retryable to `elysiumAccount.onAgentRotated(epoch, r, agent)`: `agent` was approved for that link.
    event RotationSyncedToElysium(uint32 indexed epoch, uint32 indexed r, address agent, uint256 indexed ticketId);
    event ShardParentUpdated(uint32 indexed epoch, bytes32 parentX, bool parentYOdd);
    event OwnerActionsEnabledUpdated(bool enabled);
    event BridgedToCore(address indexed token, uint64 indexed coreToken, uint256 amount, uint32 destinationDex);
    event BridgedToElysium(address indexed token, address indexed elysiumAccount, uint256 amount);

    // --------------------------------------------------------- errors

    error ZeroAddress();
    error Unauthorized();
    error EpochNotMonotonic(uint32 proposed, uint32 current);
    error NoAgentApproved();
    error InvalidRetryableParams();
    /// @notice Reverts when `L1Read.coreUserExists(address(this))` is false. Activate the predicted address on
    ///         HyperCore BEFORE deploying; an address already approved as another account's API wallet (`userRole ==
    ///         Agent`) can never become a HyperCore `User` (check `userRole(address(this))` offchain before funding).
    error CoreAccountNotActivated();
    error NoEntropy();
    error CandidateDusted(address agent);
    error InsufficientHypeBalance(uint256 required, uint256 available);
    error CallFailed(uint256 index, bytes reason);

    // --------------------------------------------------------- initialization

    function initialize(address elysiumAccount_, InitConfig calldata cfg_) external payable;

    // --------------------------------------------------------- configuration

    /// @notice Updates the enclave shard parent public key for a strictly newer epoch (e.g. an enclave root-key
    ///         migration). Callable by `linkedElysium` (via Outbox) or by `owner` while `ownerActionsEnabled` is
    ///         `true`. Once `ownerActionsEnabled` is `false` (or ownership is renounced), only `linkedElysium` can
    ///         call this — keep an Elysium-side governance/admin path dispatching it via `_sendToCoreAccount`.
    function updateShardParent(uint32 newEpoch, bytes32 newParentX, bool newParentYOdd) external;

    // --------------------------------------------------------- agent rotation

    /// @notice Approves a fresh enclave agent on HyperCore and syncs it to `elysiumAccount` in one call, so Elysium
    ///         always learns each approval.
    function rotateAndSync(
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external payable returns (address agent, uint32 r, uint256 ticketId);

    /// @notice Re-sends the latest approval to Elysium, e.g. after its retryable failed or expired.
    function syncRotationToElysium(
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external payable returns (uint256 ticketId);

    // --------------------------------------------------------- arbitrary calls
    // CoreWriter actions go through `execute(CORE_WRITER, 0, sendRawAction(payload))`.

    function execute(address target, uint256 value, bytes calldata data) external payable returns (bytes memory);

    function executeBatch(
        Call[] calldata calls
    ) external payable returns (bytes[] memory);

    // --------------------------------------------------------- bridging (self-directed: address(this) <-> Core / linkedElysium)

    /// @notice Bridges an asset from `address(this)` on HyperEVM into `address(this)` on HyperCore.
    /// @dev Pass `evmAmount == type(uint256).max` to bridge the entire balance (native HYPE when `token == address(0)`,
    ///      including any `msg.value`), flooring sub-Core-wei dust. Non-custodial `owner` (`ownerActionsEnabled ==
    ///      false`) may bridge HYPE, Circle USDC, and direct HIP-1 ERC-20s, while Kinetiq `HyperCoreDepositWallet`
    ///      tokens require full authority.
    function bridgeToCore(
        address token,
        uint64 coreToken,
        uint256 evmAmount,
        uint32 destinationDex
    ) external payable returns (uint256 bridgedAmount);

    /// @notice Bridges an asset from `address(this)` on HyperCore back to `address(this)` on HyperEVM.
    function bridgeFromCore(uint64 coreToken, uint64 coreWei, uint32 sourceDex) external;

    /// @notice Bridges native HYPE (`token == address(0)`) or an ERC-20 from `address(this)` on HyperEVM
    ///         to `elysiumAccount()` on Elysium.
    /// @dev Pass `amount == type(uint256).max` to bridge all HYPE minus the retryable fee (`token == address(0)`) or
    ///      the entire ERC-20 balance (`token != address(0)`). Fees: authorized callers may draw them from the
    ///      contract's HYPE balance; non-custodial `owner` must send `msg.value >= fee`.
    ///      `refundTo` is the L2 excess-fee refund EOA for ERC-20 bridges and is unused for native HYPE (pass `address(0)`).
    function bridgeToElysium(
        address token,
        address refundTo,
        uint256 amount,
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external payable returns (uint256 bridgedAmount);

    // --------------------------------------------------------- views

    function elysiumAccount() external view returns (address);
    function agentFor(
        uint32 r
    ) external view returns (address);
    function accountState() external view returns (AccountState memory);
}
