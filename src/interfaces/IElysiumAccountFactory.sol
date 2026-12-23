// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IElysiumAccountFactory
/// @notice Elysium-side same-address `CREATE3` factory. Deployed only on Elysium, at the same address `F` as the
///         HyperEVM `ICoreAccountFactory` (different code, same address).
interface IElysiumAccountFactory {
    event ElysiumAccountDeployed(
        address indexed deployed, address indexed deployer, bytes32 indexed userSalt, bytes32 creationCodeHash
    );

    /// @notice The `(deployer, userSalt)` used to deploy `account` via `deployElysium`, or `(0, 0)` if not deployed
    ///         here. Already set while `account`'s constructor runs.
    function elysiumDeployment(
        address account
    ) external view returns (address deployer, bytes32 userSalt);

    /// @notice Same-address `A` for `(deployer, userSalt)`; equals `ICoreAccountFactory(F).computeAddress` on HyperEVM.
    function computeAddress(address deployer, bytes32 userSalt) external view returns (address);

    /// @notice Deploys any `creationCode` (plain contract, UUPS proxy, Diamond, ...) at `computeAddress(msg.sender, userSalt)`.
    function deployElysium(bytes32 userSalt, bytes calldata creationCode) external payable returns (address deployed);
}
