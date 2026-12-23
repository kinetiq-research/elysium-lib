// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CREATE3} from "solady/utils/CREATE3.sol";
import {IElysiumAccountFactory} from "../interfaces/IElysiumAccountFactory.sol";

/**
 * @title ElysiumAccountFactory
 * @notice Elysium-side same-address factory: deploys any contract (plain contract with a normal `constructor` and
 *         `immutable`s, UUPS `ERC1967Proxy`, Diamond, ...) via Solady `CREATE3` at an address that is also reserved
 *         for its HyperEVM `CoreAccount`.
 *
 * @dev Same address, different code: this contract is deployed only on Elysium, at the same address `F` as the
 *      HyperEVM-side `CoreAccountFactory` (both are deployed through a caller-bound `CREATE3` deployer with the same
 *      salt, so `F` does not depend on either bytecode). Child addresses depend only on `F` and the salt
 *      `keccak256(abi.encode(deployer, userSalt))`, which `CoreAccountFactory` derives identically, so a contract
 *      deployed here at `A = computeAddress(deployer, userSalt)` gets its Core account at `A` on HyperEVM.
 *
 *      The contract at `A` requests its Core account with `ArbSys.sendTxToL1(F, deployFromElysium(...))`
 *      (see `ElysiumCoreLinked._deployCoreAccountAtSameAddress`); `F` on HyperEVM is the `CoreAccountFactory`.
 *      `elysiumDeployment` lets `ElysiumCoreLinked` verify, even inside a constructor, that `address(this)` was
 *      placed by this factory.
 */
contract ElysiumAccountFactory is IElysiumAccountFactory {
    struct Deployment {
        address deployer;
        bytes32 userSalt;
    }

    mapping(address => Deployment) private _deployments;

    /// @inheritdoc IElysiumAccountFactory
    function elysiumDeployment(
        address account
    ) external view override returns (address deployer, bytes32 userSalt) {
        Deployment storage d = _deployments[account];
        return (d.deployer, d.userSalt);
    }

    /// @inheritdoc IElysiumAccountFactory
    function computeAddress(address deployer, bytes32 userSalt) external view override returns (address) {
        return CREATE3.predictDeterministicAddress(_salt(deployer, userSalt));
    }

    /// @inheritdoc IElysiumAccountFactory
    /// @dev The address is independent of `creationCode`. Note `msg.sender` inside the constructor is the `CREATE3`
    ///      stub, so pass owners/admins explicitly as constructor args.
    function deployElysium(
        bytes32 userSalt,
        bytes calldata creationCode
    ) external payable override returns (address deployed) {
        bytes32 salt = _salt(msg.sender, userSalt);
        address predicted = CREATE3.predictDeterministicAddress(salt);

        // Record before deploying so `elysiumDeployment(address(this))` already answers inside the constructor (and
        // is rolled back if deployment reverts). Solady reverts `DeploymentFailed` if the address is taken or the
        // creation code leaves no runtime code.
        _deployments[predicted] = Deployment({deployer: msg.sender, userSalt: userSalt});
        deployed = CREATE3.deployDeterministic(msg.value, creationCode, salt);
        emit ElysiumAccountDeployed(deployed, msg.sender, userSalt, keccak256(creationCode));
    }

    /// @dev Binds `deployer` so no third party can claim its addresses. Must match `CoreAccountFactory`.
    function _salt(address deployer, bytes32 userSalt) private pure returns (bytes32) {
        return keccak256(abi.encode(deployer, userSalt));
    }
}
