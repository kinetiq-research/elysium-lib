// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CREATE3} from "solady/utils/CREATE3.sol";
import {IBridge, IOutbox} from "../../interfaces/IArbitrumBridge.sol";
import {ICoreAccountFactory} from "../../interfaces/ICoreAccountFactory.sol";
import {ICoreAccount} from "../../interfaces/ICoreAccount.sol";
import {HyperCoreBridge} from "../../libraries/hyperevm/HyperCoreBridge.sol";

/**
 * @title CoreAccountFactory
 * @notice HyperEVM-side factory that deploys immutable EIP-1167 minimal proxies (clones) of the canonical
 *         `CoreAccount` implementation via Solady `CREATE3`.
 *
 * @dev Same address, different code: this contract is deployed only on HyperEVM, at the same address `F` as the
 *      Elysium-side `ElysiumAccountFactory` (both are deployed through a caller-bound `CREATE3` deployer with the
 *      same salt, so `F` does not depend on either bytecode). Child addresses depend only on `F` and the salt, and
 *      both factories derive the same-address salt as `keccak256(abi.encode(deployer, userSalt))`, so
 *      `computeAddress` agrees on both chains.
 *
 *      This factory has no way to deploy arbitrary bytecode: every contract it creates is a 45-byte EIP-1167 minimal
 *      proxy pointing permanently at `coreAccountImplementation` and initialized atomically in the same transaction.
 *      Arbitrary deployments exist only on the Elysium factory.
 *
 *      Entrypoints:
 *      - `deployFromElysium`: Outbox-authenticated (`l2ToL1Sender() == A`); called by the Elysium contract at `A`
 *        through `ArbSys.sendTxToL1(F, ...)`.
 *      - `deployCoreAccount`: direct, by the same `deployer` that used `deployElysium` on Elysium.
 *      - `deployDirectForExistingElysium`: separate-address Core account for an Elysium contract that was not
 *        deployed via `deployElysium` (domain-separated salt bound to the caller, so it cannot be front-run; the
 *        Elysium contract chooses which Core account it links to).
 */
contract CoreAccountFactory is ICoreAccountFactory {
    bytes32 private constant DIRECT_EXISTING_SALT_DOMAIN = keccak256("elysium-direct-existing-account/v1");

    /// @inheritdoc ICoreAccountFactory
    address public immutable override coreAccountImplementation;

    constructor(
        address coreAccountImplementation_
    ) {
        if (coreAccountImplementation_.code.length == 0) revert InvalidImplementation(coreAccountImplementation_);
        coreAccountImplementation = coreAccountImplementation_;
    }

    // --------------------------------------------------------- address prediction

    /// @inheritdoc ICoreAccountFactory
    function computeAddress(address deployer, bytes32 userSalt) public view override returns (address) {
        return CREATE3.predictDeterministicAddress(_sameAddressSalt(deployer, userSalt));
    }

    /// @inheritdoc ICoreAccountFactory
    function computeDirectExistingAccountAddress(
        address deployer,
        address elysiumAccount,
        bytes32 userSalt
    ) public view override returns (address) {
        return CREATE3.predictDeterministicAddress(_directExistingAccountSalt(deployer, elysiumAccount, userSalt));
    }

    // --------------------------------------------------------- deployments

    /// @inheritdoc ICoreAccountFactory
    /// @dev Called via Arbitrum `Outbox.executeTransaction` (so `msg.sender == bridge`). Authenticates
    ///      `l2ToL1Sender() == computeAddress(deployer, userSalt)`, so only the Elysium contract living at `A` (which
    ///      only the Elysium factory at `F` can place there) can deploy the Core account at `A`.
    function deployFromElysium(
        address deployer,
        bytes32 userSalt,
        ICoreAccount.InitConfig calldata cfg
    ) external payable override returns (address proxy) {
        bytes32 salt = _sameAddressSalt(deployer, userSalt);
        address predicted = CREATE3.predictDeterministicAddress(salt);
        if (_l2Sender() != predicted) revert Unauthorized();

        proxy = _deployCoreProxy(salt, predicted, cfg);
        emit CoreAccountDeployed(proxy, predicted, salt, true);
    }

    /// @inheritdoc ICoreAccountFactory
    /// @dev The salt binds `msg.sender`, so only the deployer that owns `A` on Elysium can deploy at `A` here.
    function deployCoreAccount(
        bytes32 userSalt,
        ICoreAccount.InitConfig calldata cfg
    ) external payable override returns (address proxy) {
        bytes32 salt = _sameAddressSalt(msg.sender, userSalt);
        address predicted = CREATE3.predictDeterministicAddress(salt);

        proxy = _deployCoreProxy(salt, predicted, cfg);
        emit CoreAccountDeployed(proxy, predicted, salt, true);
    }

    /// @inheritdoc ICoreAccountFactory
    /// @dev Binds `msg.sender` into the salt so no third party can front-run the caller's predicted address.
    function deployDirectForExistingElysium(
        address elysiumAccount,
        bytes32 userSalt,
        ICoreAccount.InitConfig calldata cfg
    ) external payable override returns (address proxy) {
        if (elysiumAccount == address(0)) revert ZeroAddress();

        bytes32 salt = _directExistingAccountSalt(msg.sender, elysiumAccount, userSalt);
        proxy = _deployCoreProxy(salt, elysiumAccount, cfg);
        emit CoreAccountDeployed(proxy, elysiumAccount, salt, false);
    }

    // --------------------------------------------------------- internals

    function _deployCoreProxy(
        bytes32 salt,
        address elysiumAccount,
        ICoreAccount.InitConfig calldata cfg
    ) private returns (address proxy) {
        // Canonical 55-byte EIP-1167 initcode deploying the 45-byte minimal proxy pointing to `coreAccountImplementation`.
        // Solady reverts `DeploymentFailed` if the address is taken; the address matches `computeAddress` by construction.
        bytes memory creationCode = abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73",
            coreAccountImplementation,
            hex"5af43d82803e903d91602b57fd5bf3"
        );
        proxy = CREATE3.deployDeterministic(0, creationCode, salt);
        ICoreAccount(proxy).initialize{value: msg.value}(elysiumAccount, cfg);
    }

    /// @dev Binds `deployer` so no third party can claim its addresses. Must match `ElysiumAccountFactory`.
    function _sameAddressSalt(address deployer, bytes32 userSalt) private pure returns (bytes32) {
        return keccak256(abi.encode(deployer, userSalt));
    }

    function _directExistingAccountSalt(
        address deployer,
        address elysiumAccount,
        bytes32 userSalt
    ) private pure returns (bytes32) {
        return keccak256(abi.encode(DIRECT_EXISTING_SALT_DOMAIN, deployer, elysiumAccount, userSalt));
    }

    function _l2Sender() private view returns (address) {
        address b = HyperCoreBridge.configForChain().bridge; // reverts `UnsupportedChain` off HyperEVM
        if (msg.sender != b) revert Unauthorized();
        address outbox = IBridge(b).activeOutbox();
        if (outbox == address(0)) revert Unauthorized();
        return IOutbox(outbox).l2ToL1Sender();
    }
}
