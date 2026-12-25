// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {ICoreAccount} from "elysium-lib/interfaces/ICoreAccount.sol";
import {ICoreAccountFactory} from "elysium-lib/interfaces/ICoreAccountFactory.sol";
import {IEL1WriteRegistry} from "elysium-lib/interfaces/IEL1WriteRegistry.sol";
import {IElysiumAccountFactory} from "elysium-lib/interfaces/IElysiumAccountFactory.sol";
import {EL1Write} from "elysium-lib/libraries/el1write/EL1Write.sol";
import {AgentDerivation} from "elysium-lib/libraries/hyperevm/AgentDerivation.sol";
import {CoreLinkedProtocol} from "./CoreLinkedProtocol.sol";

/// @title DeployCoreAccount
/// @notice End-to-end Foundry deployment script covering both `CoreAccount` factory paths against the canonical
///         testnet factory pair (`0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` on Elysium testnet `99801` and HyperEVM
///         testnet `998`; override `FACTORY` for mainnet or custom deployments).
///
///         Path 1 — Same-address `CREATE3` deployment (`A` on Elysium == `A` on HyperEVM):
///           1. `predictSameAddress()`       (read-only, prints predicted `A` and its shard `0..31`)
///           2. Activate `A` on HyperCore BEFORE deploying so nobody can squat `A` as an API wallet
///              (send any small amount of USDC to `A` on HyperCore; the sender pays a one-time 1 USDC fee on top)
///           3. `deploySameAddressElysium()` (broadcast on Elysium `99801`)
///           4. `deploySameAddressHyperEvm()`(broadcast on HyperEVM `998`, same deployer & `USER_SALT`)
///
///         Path 2 — Separate-address deployment for an existing Elysium contract:
///           1. `deployExistingElysium()`    (optional: deploys a standalone `CoreLinkedProtocol` on Elysium `99801`)
///           2. `predictForExisting()`       (read-only, prints predicted `CoreAccount` address and shard)
///           3. Activate the predicted `CoreAccount` address on HyperCore BEFORE deploying (anti-squat)
///           4. `deployForExistingHyperEvm()`(broadcast on HyperEVM `998`)
///           5. `linkExistingElysium()`      (broadcast on Elysium `99801` to link `ELYSIUM_ACCOUNT` -> `CORE_ACCOUNT`)
///
///         Required environment variables:
///           - `PRIVATE_KEY`           Deployer private key (uint256 hex `0x...`; must match across both chains for Path 1)
///           - `USER_SALT`             `bytes32` deployment salt (default: `keccak256("elysium-core-account-demo-v1")`)
///           - `FACTORY`               Factory address `F` (default: `TESTNET_FACTORY`)
///           - `OWNER`                 Protocol / `CoreAccount` owner address (default: deployer EOA)
///           - `CORE_EPOCH`            Enclave shard key epoch (default: `0`)
///           - `SHARD_PARENT_X`        `bytes32` x-coordinate of the compressed secp256k1 parent pubkey for the account's shard (see `config/shards/testnet-99801.json`)
///           - `SHARD_PARENT_Y_ODD`    `bool` parity of the parent pubkey (`true` for `0x03`, `false` for `0x02`; see `config/shards/testnet-99801.json`)
///           - `OWNER_ACTIONS_ENABLED` `bool` guarded-launch flag (`true` = full owner ops, `false` = non-custodial ops; default: `false`)
///           - `ELYSIUM_ACCOUNT`       (Path 2 only) Existing Elysium contract address
///           - `CORE_ACCOUNT`          (Path 2 `linkExistingElysium` only) Deployed HyperEVM `CoreAccount` address
contract DeployCoreAccount is Script {
    /// @notice Canonical same-address factory pair deployed on Elysium Testnet (`99801`) and HyperEVM Testnet (`998`).
    address public constant TESTNET_FACTORY = 0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7;

    bytes32 public constant DEFAULT_SALT = keccak256("elysium-core-account-demo-v1");

    // --------------------------------------------------------- Path 1: Same-Address Deployment

    /// @notice Predicts the deterministic same-address `A` and prints its enclave shard (`0..31`).
    function predictSameAddress() external view returns (address predicted, uint16 shard) {
        address factory = _factory();
        address deployer = _deployer();
        bytes32 salt = _userSalt();

        predicted = IElysiumAccountFactory(factory).computeAddress(deployer, salt);
        shard = AgentDerivation.shardFor(predicted);

        console2.log("Factory (F)          :", factory);
        console2.log("Deployer             :", deployer);
        console2.logBytes32(salt);
        console2.log("Predicted address (A):", predicted);
        console2.log("Enclave shard (0..31):", shard);
    }

    /// @notice Step 1 (Elysium): Deploys `CoreLinkedProtocol` at `A` via `ElysiumAccountFactory.deployElysium`.
    function deploySameAddressElysium() external returns (address deployed) {
        address deployer = _deployer();
        address factory = _factory();
        address owner = vm.envOr("OWNER", deployer);
        uint32 epoch = uint32(vm.envOr("CORE_EPOCH", uint256(0)));
        bytes32 salt = _userSalt();

        address predicted = IElysiumAccountFactory(factory).computeAddress(deployer, salt);
        bytes memory creationCode =
            abi.encodePacked(type(CoreLinkedProtocol).creationCode, abi.encode(owner, epoch, factory, address(0)));

        _mockElysiumRegistryIfStub(predicted, epoch, predicted);
        _startBroadcast();
        deployed = IElysiumAccountFactory(factory).deployElysium(salt, creationCode);
        vm.stopBroadcast();

        require(deployed == predicted, "DeployCoreAccount: predicted address mismatch");
        (uint32 linkedEpoch, uint32 highestR, address linkedCore,,) = CoreLinkedProtocol(payable(deployed)).linkStatus();

        console2.log("Elysium CoreLinkedProtocol (A):", deployed);
        console2.log("Enclave shard (0..31)         :", AgentDerivation.shardFor(deployed));
        console2.log("0x3335 link epoch / highestR  :", linkedEpoch, highestR);
        console2.log("0x3335 linked coreAccount     :", linkedCore);
    }

    /// @notice Step 2 (HyperEVM): Deploys the 45-byte EIP-1167 `CoreAccount` at the exact same address `A`.
    function deploySameAddressHyperEvm() external returns (address proxy) {
        address deployer = _deployer();
        address factory = _factory();
        bytes32 salt = _userSalt();
        ICoreAccount.InitConfig memory cfg = _initConfig(deployer);

        address predicted = ICoreAccountFactory(factory).computeAddress(deployer, salt);

        _startBroadcast();
        proxy = ICoreAccountFactory(factory).deployCoreAccount(salt, cfg);
        vm.stopBroadcast();

        require(proxy == predicted, "DeployCoreAccount: predicted address mismatch");
        _logCoreAccount(factory, proxy);
    }

    // --------------------------------------------------------- Path 2: Separate-Address Deployment (Existing Contract)

    /// @notice Optional Step 1 (Elysium): Deploys a standalone `CoreLinkedProtocol` (simulating an existing contract).
    function deployExistingElysium() external returns (address deployed) {
        address deployer = _deployer();
        address owner = vm.envOr("OWNER", deployer);
        uint32 epoch = uint32(vm.envOr("CORE_EPOCH", uint256(0)));

        _startBroadcast();
        deployed = address(new CoreLinkedProtocol(owner, epoch, address(0), address(0)));
        vm.stopBroadcast();

        console2.log("Standalone Elysium contract:", deployed);
    }

    /// @notice Predicts the separate-address `CoreAccount` and its enclave shard for an existing `ELYSIUM_ACCOUNT`.
    function predictForExisting() external view returns (address predicted, uint16 shard) {
        address factory = _factory();
        address deployer = _deployer();
        address elysiumAccount = vm.envAddress("ELYSIUM_ACCOUNT");
        bytes32 salt = _userSalt();

        predicted = ICoreAccountFactory(factory).computeDirectExistingAccountAddress(deployer, elysiumAccount, salt);
        shard = AgentDerivation.shardFor(predicted);

        console2.log("Factory (F)                 :", factory);
        console2.log("Existing Elysium contract   :", elysiumAccount);
        console2.log("Predicted CoreAccount address:", predicted);
        console2.log("Enclave shard (0..31)       :", shard);
    }

    /// @notice Step 2 (HyperEVM): Deploys a separate-address `CoreAccount` bound to an existing `ELYSIUM_ACCOUNT`.
    function deployForExistingHyperEvm() external returns (address proxy) {
        address deployer = _deployer();
        address factory = _factory();
        address elysiumAccount = vm.envAddress("ELYSIUM_ACCOUNT");
        bytes32 salt = _userSalt();
        ICoreAccount.InitConfig memory cfg = _initConfig(deployer);

        address predicted =
            ICoreAccountFactory(factory).computeDirectExistingAccountAddress(deployer, elysiumAccount, salt);

        _startBroadcast();
        proxy = ICoreAccountFactory(factory).deployDirectForExistingElysium(elysiumAccount, salt, cfg);
        vm.stopBroadcast();

        require(proxy == predicted, "DeployCoreAccount: predicted address mismatch");
        _logCoreAccount(factory, proxy);
    }

    /// @notice Step 3 (Elysium): Links an existing `CoreLinkedProtocol` (`ELYSIUM_ACCOUNT`) to `CORE_ACCOUNT`.
    function linkExistingElysium() external {
        address elysiumAccount = vm.envAddress("ELYSIUM_ACCOUNT");
        address coreAccount = vm.envAddress("CORE_ACCOUNT");
        uint32 epoch = uint32(vm.envOr("CORE_EPOCH", uint256(0)));

        _mockElysiumRegistryIfStub(elysiumAccount, epoch, coreAccount);
        _startBroadcast();
        CoreLinkedProtocol(payable(elysiumAccount)).linkExistingCoreAccount(epoch, coreAccount);
        vm.stopBroadcast();

        (uint32 linkedEpoch, uint32 highestR, address linkedCore,, address aliasedCore) =
            CoreLinkedProtocol(payable(elysiumAccount)).linkStatus();
        (uint32 regEpoch, uint32 regR, address regCore) = EL1Write.linkOf(elysiumAccount);

        require(linkedCore == coreAccount && regCore == coreAccount, "DeployCoreAccount: link mismatch");
        console2.log("Linked Elysium contract :", elysiumAccount);
        console2.log("Linked CoreAccount      :", linkedCore);
        console2.log("Aliased L1->L2 sender   :", aliasedCore);
        console2.log("0x3335 epoch / highestR :", regEpoch, regR);
        console2.log("Contract epoch / r      :", linkedEpoch, highestR);
    }

    // --------------------------------------------------------- internals

    function _factory() private view returns (address) {
        return vm.envOr("FACTORY", TESTNET_FACTORY);
    }

    function _deployer() private view returns (address) {
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        if (pk != 0) return vm.addr(pk);
        return vm.envOr("DEPLOYER", msg.sender);
    }

    function _startBroadcast() private {
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        if (pk != 0) {
            vm.startBroadcast(pk);
        } else {
            vm.startBroadcast();
        }
    }

    /// @dev Elysium Nitro precompiles (`0x3335`) store `0xfe` sentinel bytecode onchain, so Foundry's local REVM fork
    ///      cannot execute `0x3335.setLink` during script collection. Mocking `0x3335` locally (paired with
    ///      `--skip-simulation` on Elysium broadcasts) lets `forge script` build and broadcast the real transaction,
    ///      which the Elysium sequencer estimates and executes against the native `0x3335` precompile.
    function _mockElysiumRegistryIfStub(address elysiumAccount, uint32 epoch, address coreAccount) private {
        if (EL1Write.REGISTRY_ADDRESS.code.length == 1) {
            uint256 word = EL1Write.encodeLink(epoch, 0, coreAccount);
            vm.mockCall(EL1Write.REGISTRY_ADDRESS, abi.encodeCall(IEL1WriteRegistry.setLink, (word)), "");
            vm.mockCall(
                EL1Write.REGISTRY_ADDRESS, abi.encodeCall(IEL1WriteRegistry.linkOf, (elysiumAccount)), abi.encode(word)
            );
        }
    }

    function _userSalt() private view returns (bytes32) {
        return vm.envOr("USER_SALT", DEFAULT_SALT);
    }

    function _initConfig(
        address deployer
    ) private view returns (ICoreAccount.InitConfig memory) {
        return ICoreAccount.InitConfig({
            owner: vm.envOr("OWNER", deployer),
            epoch: uint32(vm.envOr("CORE_EPOCH", uint256(0))),
            parentX: vm.envBytes32("SHARD_PARENT_X"),
            parentYOdd: vm.envBool("SHARD_PARENT_Y_ODD"),
            model: uint8(vm.envOr("CORE_MODEL", uint256(0))),
            ownerActionsEnabled: vm.envOr("OWNER_ACTIONS_ENABLED", false)
        });
    }

    function _logCoreAccount(address factory, address proxy) private view {
        address impl = ICoreAccountFactory(factory).coreAccountImplementation();
        ICoreAccount acct = ICoreAccount(proxy);
        ICoreAccount.AccountState memory st = acct.accountState();

        console2.log("HyperEVM CoreAccount proxy :", proxy);
        console2.log("Proxy runtime bytes        :", proxy.code.length);
        console2.log("CoreAccount implementation :", impl);
        console2.log("Linked elysiumAccount      :", st.elysiumAccount);
        console2.log("Enclave shard (0..31)      :", st.shard);
        console2.log("Derived agentFor(1)        :", acct.agentFor(1));
    }
}
