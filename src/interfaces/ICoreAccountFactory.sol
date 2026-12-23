// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICoreAccount} from "./ICoreAccount.sol";

/// @title ICoreAccountFactory
/// @notice HyperEVM-side factory for `CoreAccount` proxies. Deployed only on HyperEVM, at the same address `F`
///         as the Elysium `IElysiumAccountFactory` (different code, same address). It can only deploy the canonical
///         `coreAccountImplementation`.
interface ICoreAccountFactory {
    event CoreAccountDeployed(
        address indexed proxy, address indexed elysiumAccount, bytes32 indexed salt, bool sameAddress
    );

    error ZeroAddress();
    error Unauthorized();
    error InvalidImplementation(address impl);

    function coreAccountImplementation() external view returns (address);

    /// @notice Same-address `A` for `(deployer, userSalt)`; equals `IElysiumAccountFactory(F).computeAddress` on Elysium.
    function computeAddress(address deployer, bytes32 userSalt) external view returns (address);

    function computeDirectExistingAccountAddress(
        address deployer,
        address elysiumAccount,
        bytes32 userSalt
    ) external view returns (address);

    /// @notice Outbox-only: deploys the Core account at `A = computeAddress(deployer, userSalt)` for the Elysium
    ///         contract at `A` (requires `l2ToL1Sender() == A`).
    function deployFromElysium(
        address deployer,
        bytes32 userSalt,
        ICoreAccount.InitConfig calldata cfg
    ) external payable returns (address proxy);

    /// @notice Deploys the Core account at `A = computeAddress(msg.sender, userSalt)` directly on HyperEVM.
    function deployCoreAccount(
        bytes32 userSalt,
        ICoreAccount.InitConfig calldata cfg
    ) external payable returns (address proxy);

    /// @notice Direct separate-address Core account for `elysiumAccount`, salted by `msg.sender`.
    function deployDirectForExistingElysium(
        address elysiumAccount,
        bytes32 userSalt,
        ICoreAccount.InitConfig calldata cfg
    ) external payable returns (address proxy);
}
