// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {CREATE3} from "solady/utils/CREATE3.sol";
import {Test} from "forge-std/Test.sol";
import {EL1Read} from "../src/libraries/EL1Read.sol";
import {EL1Write} from "../src/libraries/el1write/EL1Write.sol";
import {ElysiumCoreLinked} from "../src/contracts/ElysiumCoreLinked.sol";
import {VerdictLib} from "../src/libraries/el1write/VerdictLib.sol";
import {AgentDerivation} from "../src/libraries/hyperevm/AgentDerivation.sol";
import {ElysiumAccountFactory} from "../src/contracts/ElysiumAccountFactory.sol";
import {CoreAccountFactory} from "../src/contracts/hyperevm/CoreAccountFactory.sol";
import {CoreAccount} from "../src/contracts/hyperevm/CoreAccount.sol";
import {HyperCoreBridge} from "../src/libraries/hyperevm/HyperCoreBridge.sol";
import {L1Read} from "../src/libraries/hyperevm/L1Read.sol";
import {ICoreWriter, L1Write} from "../src/libraries/hyperevm/L1Write.sol";
import {IArbSys, IBridge, IOutbox} from "../src/interfaces/IArbitrumBridge.sol";
import {ICoreAccountFactory} from "../src/interfaces/ICoreAccountFactory.sol";
import {IElysiumAccountFactory} from "../src/interfaces/IElysiumAccountFactory.sol";
import {ICoreAccount} from "../src/interfaces/ICoreAccount.sol";
import {
    MockCoreWriterRecorder,
    MockDepositFactory,
    MockDepositWallet,
    MockErc20,
    MockInbox,
    MockL1GatewayRouter,
    MockPrecompile
} from "./HyperEvmLibs.t.sol";

/// @dev Target data for `CoreAccount.execute(CORE_WRITER, 0, ...)`: one raw CoreWriter action.
function coreWriterCall(uint24 actionId, bytes memory data) pure returns (bytes memory) {
    return abi.encodeCall(ICoreWriter.sendRawAction, (L1Write.encodeAction(actionId, data)));
}

/// @dev Full `execute` calldata for one CoreWriter action (what an Elysium contract dispatches via the Outbox).
function executeCoreAction(uint24 actionId, bytes memory data) pure returns (bytes memory) {
    return abi.encodeCall(ICoreAccount.execute, (L1Write.CORE_WRITER, 0, coreWriterCall(actionId, data)));
}

// --------------------------------------------------------- mocks for Phase 2

contract MockOutbox is IOutbox {
    address public l2ToL1Sender;

    function setL2Sender(
        address sender
    ) external {
        l2ToL1Sender = sender;
    }
}

contract MockBridge is IBridge {
    address public activeOutbox;
    mapping(address => bool) public allowedOutboxes;

    function setActiveOutbox(
        address outbox
    ) external {
        activeOutbox = outbox;
        allowedOutboxes[outbox] = true;
    }

    function executeAsOutbox(
        address l2Sender,
        address target,
        bytes calldata data
    ) external payable returns (bytes memory) {
        MockOutbox(activeOutbox).setL2Sender(l2Sender);
        (bool ok, bytes memory ret) = target.call{value: msg.value}(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }
}

contract MockCoreUserExistsPrecompile {
    mapping(address => bool) public exists;

    function setExists(address user, bool val) external {
        exists[user] = val;
    }

    fallback() external {
        address user = abi.decode(msg.data, (address));
        bytes memory res = abi.encode(exists[user]);
        assembly {
            return(add(res, 32), mload(res))
        }
    }
}

contract MockArbSys is IArbSys {
    uint256 public nextId = 1;
    address public lastSender;
    address public lastDestination;
    uint256 public lastValue;
    bytes public lastData;

    function sendTxToL1(address destination, bytes calldata data) external payable override returns (uint256) {
        lastSender = msg.sender;
        lastDestination = destination;
        lastValue = msg.value;
        lastData = data;
        return nextId++;
    }
}

contract MockEL1WriteRegistry {
    mapping(address => uint256) public linkOf;

    function setLink(
        uint256 link
    ) external {
        linkOf[msg.sender] = link;
    }

    function advanceHighestR(
        uint32 highestR
    ) external {
        uint256 prev = linkOf[msg.sender];
        require(prev != 0, "LinkNotSet");
        uint32 cur = uint32(prev >> 160);
        require(highestR > cur, "IndexNotMonotonic");
        uint32 ep = uint32(prev >> 192);
        address core = address(uint160(prev));
        linkOf[msg.sender] = (uint256(ep) << 192) | (uint256(highestR) << 160) | uint256(uint160(core));
    }
}

/// @dev Caller-bound `CREATE3` deployer (the role CreateX's permissioned salts play in production): the address
///      depends on `(this, msg.sender, salt)` only, so the same sender + salt gives the same address for different
///      bytecode, and nobody else can occupy it.
contract PermissionedCreate3Deployer {
    function deploy(bytes32 salt, bytes calldata initCode) external returns (address) {
        return CREATE3.deployDeterministic(initCode, keccak256(abi.encode(msg.sender, salt)));
    }

    function predict(address sender, bytes32 salt) external view returns (address) {
        return CREATE3.predictDeterministicAddress(keccak256(abi.encode(sender, salt)));
    }
}

/// @dev Plain, non-proxy Elysium protocol with a normal `constructor` and `immutable` fields (no proxy required!).
contract SamplePlainProtocol is ElysiumCoreLinked {
    address public immutable ADMIN;
    uint256 public immutable FEE_BPS;

    constructor(address admin_, uint256 feeBps_, address factory_, ICoreAccount.InitConfig memory coreCfg_) payable {
        ADMIN = admin_;
        FEE_BPS = feeBps_;
        _deployCoreAccountAtSameAddress(factory_, coreCfg_, msg.value);
    }

    function requestSpotSend(address to, uint64 token, uint64 weiAmount) external returns (uint256) {
        return _sendToCoreAccount(executeCoreAction(L1Write.ACTION_SPOT_SEND, abi.encode(to, token, weiAmount)), 0);
    }
}

/// @dev Example complex UUPS-upgradeable Elysium protocol using `ElysiumCoreLinked`.
contract SampleUupsProtocolV1 is ElysiumCoreLinked {
    bytes32 private constant EIP1967_IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address public admin;
    uint256 public someState;
    uint32 public lastSyncedEpoch;
    uint32 public lastSyncedR;
    address public lastSyncedAgent;

    function initialize(address admin_, address factory_, ICoreAccount.InitConfig calldata coreCfg_) external payable {
        require(admin == address(0), "init");
        admin = admin_;
        someState = 100;
        _deployCoreAccountAtSameAddress(factory_, coreCfg_, msg.value);
    }

    function initializeInstant(address admin_, address factory_, uint32 epoch_) external {
        require(admin == address(0), "init");
        admin = admin_;
        _initCoreLink(epoch_, address(this), factory_);
    }

    function initializeSeparate(address admin_, uint32 epoch_, address coreAccount_) external {
        require(admin == address(0), "init");
        admin = admin_;
        _initCoreLink(epoch_, coreAccount_, address(0));
    }

    function revokeAgent(
        address agent
    ) external {
        require(msg.sender == admin, "only admin");
        _revokeAgent(agent);
    }

    function addKnownAgent(
        address agent
    ) external {
        require(msg.sender == admin, "only admin");
        _addKnownAgent(agent);
    }

    function recordIntent(
        bytes32 intentId
    ) external returns (address) {
        return _recordIntentAgent(intentId);
    }

    function verifyScalarVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata sig
    ) external view returns (address signer) {
        signer = VerdictLib.recover(intentId, status, coreHeight, filledSz, sig);
        _requireKnownAgent(signer);
    }

    function verifyIntentVerdict(
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz,
        bytes calldata sig
    ) external view returns (address signer) {
        signer = VerdictLib.recover(intentId, status, coreHeight, filledSz, sig);
        _requireIntentAgent(intentId, signer);
    }

    function verifyFillByPlacedBy(
        bytes32 intentId,
        bytes calldata fill,
        bytes calldata sig
    ) external view returns (address signer, bytes32 placedBy) {
        VerdictLib.Fill memory f = VerdictLib.decodeFill(fill);
        VerdictLib.requireFillSignedBy(_activeIntentAgent(f.placedBy), intentId, fill, sig);
        return (_activeIntentAgent(f.placedBy), f.placedBy);
    }

    function version() external pure virtual returns (uint256) {
        return 1;
    }

    function upgradeTo(
        address newImpl
    ) external {
        require(msg.sender == admin, "only admin");
        assembly {
            sstore(EIP1967_IMPL_SLOT, newImpl)
        }
    }

    function requestSpotSend(address dest, uint64 token, uint64 coreWei) external returns (uint256) {
        return _sendToCoreAccount(executeCoreAction(L1Write.ACTION_SPOT_SEND, abi.encode(dest, token, coreWei)), 0);
    }

    function _afterAgentRotated(uint32 newEpoch, uint32 newHighestR, address agent) internal override {
        lastSyncedEpoch = newEpoch;
        lastSyncedR = newHighestR;
        lastSyncedAgent = agent;
    }
}

contract SampleUupsProtocolV2 is SampleUupsProtocolV1 {
    function version() external pure override returns (uint256) {
        return 2;
    }

    function bumpState() external {
        someState += 1;
    }
}

contract ArbitraryTarget {
    uint256 public counter;
    uint256 public receivedEth;

    function ping(
        uint256 x
    ) external payable returns (uint256) {
        counter += x;
        receivedEth += msg.value;
        return counter;
    }

    function failAlways() external pure {
        revert("boom");
    }

    function reenterRotate(
        address acct
    ) external {
        ICoreAccount(acct).rotateAndSync(0.01 ether, 100_000, 1 gwei);
    }
}

// --------------------------------------------------------- tests

contract CoreAccountTest is Test {
    bytes32 internal constant PARENT_X = 0x37b0bb7a8288d38ed49a524b5dc98cff3eb5ca824c9f9dc0dfdb3d9cd600f299;
    bool internal constant PARENT_Y_ODD = false;
    bytes32 internal constant PARENT_X_2 = 0xa70d1ef368ad99e90d509496e9888ee7404e4f4d360376bf521d769cf0c4de46;
    bool internal constant PARENT_Y_ODD_2 = true;

    MockCoreWriterRecorder internal coreWriter;
    MockCoreUserExistsPrecompile internal userExists;
    MockPrecompile internal tokenInfoPrecompile;
    MockArbSys internal arbSys;
    MockEL1WriteRegistry internal el1Registry;

    MockBridge internal bridge;
    MockOutbox internal outbox;
    MockInbox internal inbox;
    MockL1GatewayRouter internal router;
    MockErc20 internal usdc;
    MockDepositWallet internal circleWallet;
    MockDepositFactory internal depositFactory;

    address internal standardGateway = address(0x57A0);
    address internal reverseGateway = address(0x9E7E);

    CoreAccount internal coreImpl;
    ElysiumAccountFactory internal elysiumFactory;
    CoreAccountFactory internal coreFactory;
    PermissionedCreate3Deployer internal create3Deployer;

    address internal owner = address(0x0A01);
    address internal deployer = address(0xD391);
    address internal stranger = address(0xBAD1);
    address internal eoaRefund = address(0xE0A1);
    address internal factoryDeployer = address(0xFAC7);
    bytes32 internal constant FACTORY_SALT = keccak256("elysium-account-factory/v1");

    function setUp() public {
        // Install HyperEVM mocks
        MockCoreWriterRecorder cwImpl = new MockCoreWriterRecorder();
        vm.etch(L1Write.CORE_WRITER, address(cwImpl).code);
        coreWriter = MockCoreWriterRecorder(L1Write.CORE_WRITER);

        MockCoreUserExistsPrecompile ueImpl = new MockCoreUserExistsPrecompile();
        vm.etch(EL1Read.CORE_USER_EXISTS, address(ueImpl).code);
        userExists = MockCoreUserExistsPrecompile(EL1Read.CORE_USER_EXISTS);

        MockPrecompile pImpl = new MockPrecompile();
        vm.etch(EL1Read.TOKEN_INFO, address(pImpl).code);
        tokenInfoPrecompile = MockPrecompile(EL1Read.TOKEN_INFO);

        // Install Elysium mocks (ArbSys 0x64 + EL1WriteRegistry 0x3335)
        MockArbSys arbImpl = new MockArbSys();
        vm.etch(address(0x64), address(arbImpl).code);
        arbSys = MockArbSys(address(0x64));

        MockEL1WriteRegistry regImpl = new MockEL1WriteRegistry();
        vm.etch(EL1Write.REGISTRY_ADDRESS, address(regImpl).code);
        el1Registry = MockEL1WriteRegistry(EL1Write.REGISTRY_ADDRESS);

        // Bridge mocks. Account, library and factory read their addresses from `HyperCoreBridge.configForChain()`,
        // so run as HyperEVM mainnet with the mocks deployed at the real addresses.
        vm.chainId(999);
        HyperCoreBridge.Config memory cfg = HyperCoreBridge.configForChain();
        deployCodeTo("CoreAccount.t.sol:MockBridge", cfg.bridge);
        deployCodeTo("HyperEvmLibs.t.sol:MockInbox", cfg.inbox);
        deployCodeTo("HyperEvmLibs.t.sol:MockL1GatewayRouter", cfg.l1GatewayRouter);
        deployCodeTo("HyperEvmLibs.t.sol:MockErc20", abi.encode(false), cfg.usdc);
        deployCodeTo("HyperEvmLibs.t.sol:MockDepositWallet", abi.encode(cfg.usdc, uint64(0)), cfg.circleDepositWallet);
        deployCodeTo("HyperEvmLibs.t.sol:MockDepositFactory", cfg.depositFactory);
        bridge = MockBridge(cfg.bridge);
        inbox = MockInbox(payable(cfg.inbox));
        router = MockL1GatewayRouter(cfg.l1GatewayRouter);
        usdc = MockErc20(cfg.usdc);
        circleWallet = MockDepositWallet(cfg.circleDepositWallet);
        depositFactory = MockDepositFactory(cfg.depositFactory);
        reverseGateway = cfg.l1ReverseGateway;
        outbox = new MockOutbox();
        bridge.setActiveOutbox(address(outbox));
        router.setGateway(address(usdc), standardGateway);

        coreImpl = new CoreAccount();
        // Single-chain tests use each factory at its own address; the cross-chain tests below deploy both at
        // the canonical address `F` through `create3Deployer` (one per simulated chain, via state snapshots).
        elysiumFactory = new ElysiumAccountFactory();
        coreFactory = new CoreAccountFactory(address(coreImpl));
        create3Deployer = new PermissionedCreate3Deployer();
    }

    function _defaultConfig() internal view returns (ICoreAccount.InitConfig memory) {
        return ICoreAccount.InitConfig({
            owner: owner,
            epoch: 1,
            parentX: PARENT_X,
            parentYOdd: PARENT_Y_ODD,
            model: 0,
            ownerActionsEnabled: true
        });
    }

    function _deployDirectAccount(
        bytes32 salt,
        ICoreAccount.InitConfig memory cfg
    ) internal returns (CoreAccount acct) {
        vm.prank(deployer);
        address proxy = coreFactory.deployCoreAccount(salt, cfg);
        acct = CoreAccount(payable(proxy));
    }

    // --------------------------------------------------------- 1. Same-address cross-chain deploy + UUPS upgrade + rotation sync

    // --------------------------------------------------------- canonical factory pair (same address, different code)

    /// @dev "Elysium" side of a simulated chain pair: the Elysium factory at the canonical address `F`.
    function _deployCanonicalElysiumFactory() internal returns (ElysiumAccountFactory) {
        vm.prank(factoryDeployer);
        return ElysiumAccountFactory(create3Deployer.deploy(FACTORY_SALT, type(ElysiumAccountFactory).creationCode));
    }

    /// @dev "HyperEVM" side of a simulated chain pair: the Core factory at the same canonical address `F`.
    function _deployCanonicalCoreFactory() internal returns (CoreAccountFactory) {
        bytes memory initCode = abi.encodePacked(type(CoreAccountFactory).creationCode, abi.encode(address(coreImpl)));
        vm.prank(factoryDeployer);
        return CoreAccountFactory(create3Deployer.deploy(FACTORY_SALT, initCode));
    }

    function test_canonicalFactories_sameAddressDifferentCode() public {
        address canonical = create3Deployer.predict(factoryDeployer, FACTORY_SALT);
        uint256 snap = vm.snapshotState();

        ElysiumAccountFactory elF = _deployCanonicalElysiumFactory();
        bytes32 elCodeHash = address(elF).codehash;
        // The Elysium factory has no HyperEVM entrypoints at all
        (bool ok,) =
            address(elF).call(abi.encodeCall(ICoreAccountFactory.deployCoreAccount, (bytes32(0), _defaultConfig())));
        assertFalse(ok);

        vm.revertToState(snap);
        CoreAccountFactory coreF = _deployCanonicalCoreFactory();
        // The HyperEVM factory cannot deploy arbitrary bytecode
        (ok,) = address(coreF).call(abi.encodeCall(IElysiumAccountFactory.deployElysium, (bytes32(0), hex"00")));
        assertFalse(ok);

        assertEq(address(elF), canonical);
        assertEq(address(coreF), canonical);
        assertTrue(address(coreF).codehash != elCodeHash);

        // A different caller using the same salt cannot occupy `F`
        vm.prank(stranger);
        address squatter = create3Deployer.deploy(FACTORY_SALT, type(ElysiumAccountFactory).creationCode);
        assertTrue(squatter != canonical);
    }

    function testFuzz_canonicalFactories_agreeOnEveryAddress(address deployer_, bytes32 userSalt) public {
        uint256 snap = vm.snapshotState();
        ElysiumAccountFactory elF = _deployCanonicalElysiumFactory();
        address onElysium = elF.computeAddress(deployer_, userSalt);

        vm.revertToState(snap);
        CoreAccountFactory coreF = _deployCanonicalCoreFactory();
        assertEq(coreF.computeAddress(deployer_, userSalt), onElysium);
    }

    function test_sameAddress_elysiumUupsAndHyperEvmCoreAccount_endToEnd() public {
        bytes32 userSalt = keccak256("prop-amm-v1");
        uint256 snapBeforeDeploy = vm.snapshotState();

        // --- CHAIN A: ELYSIUM (Elysium factory at canonical F) ---
        ElysiumAccountFactory elF = _deployCanonicalElysiumFactory();
        address predicted = elF.computeAddress(deployer, userSalt);
        bytes memory withdrawalCalldata = _runElysiumSideDeployAndUpgrade(elF, userSalt, predicted);

        // --- CHAIN B: HYPEREVM (different factory code at the same F, clean state) ---
        vm.revertToState(snapBeforeDeploy);
        CoreAccountFactory coreF = _deployCanonicalCoreFactory();
        assertEq(address(coreF), address(elF));
        _runHyperEvmSideWithdrawalDeploy(coreF, predicted, withdrawalCalldata);
    }

    function _runElysiumSideDeployAndUpgrade(
        ElysiumAccountFactory elF,
        bytes32 userSalt,
        address predicted
    ) internal returns (bytes memory withdrawalCalldata) {
        SampleUupsProtocolV1 v1Impl = new SampleUupsProtocolV1();
        ICoreAccount.InitConfig memory coreCfg = _defaultConfig();

        bytes memory elysiumInit = abi.encodeCall(SampleUupsProtocolV1.initialize, (owner, address(elF), coreCfg));
        bytes memory proxyCreation =
            abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(v1Impl), elysiumInit));
        vm.deal(deployer, 2 ether);
        vm.prank(deployer);
        address elysiumProxy = elF.deployElysium{value: 1 ether}(userSalt, proxyCreation);

        // 1. Lands at exact predicted address A
        assertEq(elysiumProxy, predicted);
        SampleUupsProtocolV1 protocol = SampleUupsProtocolV1(payable(elysiumProxy));
        assertEq(protocol.version(), 1);
        assertEq(protocol.coreAccount(), predicted);

        // 2. EL1Write link was self-declared pointing to `predicted` (address(this))
        (uint32 ep, uint32 hr, address linkedCore) = EL1Write.linkOf(elysiumProxy);
        assertEq(ep, 1);
        assertEq(hr, 0);
        assertEq(linkedCore, predicted);

        // 3. ArbSys.sendTxToL1 queued `deployFromElysium` targeting the same factory address `F`
        assertEq(arbSys.lastSender(), predicted);
        assertEq(arbSys.lastDestination(), address(elF));
        assertEq(arbSys.lastValue(), 1 ether);
        withdrawalCalldata = arbSys.lastData();

        // 4. UUPS upgrade on Elysium keeps address A and state intact + can receive native HYPE (M-2)
        SampleUupsProtocolV2 v2Impl = new SampleUupsProtocolV2();
        vm.prank(owner);
        protocol.upgradeTo(address(v2Impl));
        assertEq(SampleUupsProtocolV2(payable(elysiumProxy)).version(), 2);
        SampleUupsProtocolV2(payable(elysiumProxy)).bumpState();
        assertEq(protocol.someState(), 101);
        (bool sentHype,) = payable(elysiumProxy).call{value: 0.5 ether}("");
        assertTrue(sentHype);

        // 5. Receiving `onAgentRotated(epoch, r, agent)` from aliased `predicted`
        _assertRotationReceiver(protocol);
    }

    function _assertRotationReceiver(
        SampleUupsProtocolV1 protocol
    ) internal {
        uint32 ep;
        uint32 hr;
        // Receiving `onAgentRotated(epoch, r, agent)` from aliased `predicted` is authenticated, idempotent,
        // epoch-aware, and records `agent` in `knownAgents`
        address aliased = protocol.aliasedCoreAccount();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ElysiumCoreLinked.OnlyAliasedCoreAccount.selector, stranger, aliased));
        protocol.onAgentRotated(1, 55, address(0xA655));

        vm.prank(aliased);
        protocol.onAgentRotated(1, 55, address(0xA655));
        (ep, hr,) = EL1Write.linkOf(address(protocol));
        assertEq(ep, 1);
        assertEq(hr, 55);
        assertEq(protocol.lastSyncedEpoch(), 1);
        assertEq(protocol.lastSyncedR(), 55);
        assertEq(protocol.lastSyncedAgent(), address(0xA655));
        assertTrue(protocol.isKnownAgent(address(0xA655)));

        // Duplicate / out-of-order stale retryables never revert, never move the link back, and never add skipped agents
        vm.prank(aliased);
        protocol.onAgentRotated(1, 55, address(0xA655));
        vm.prank(aliased);
        protocol.onAgentRotated(1, 10, address(0xA610));
        vm.prank(aliased);
        protocol.onAgentRotated(0, 999, address(0xA099));
        assertFalse(protocol.isKnownAgent(address(0xA610)));
        assertFalse(protocol.isKnownAgent(address(0xA099)));
        (ep, hr,) = EL1Write.linkOf(address(protocol));
        assertEq(ep, 1);
        assertEq(hr, 55);

        // A newer epoch at an index not above the current one is NOT linked: (2, 55) was never approved
        vm.prank(aliased);
        protocol.onAgentRotated(2, 50, address(0xA250));
        assertFalse(protocol.isKnownAgent(address(0xA250)));
        (ep, hr,) = EL1Write.linkOf(address(protocol));
        assertEq(ep, 1);
        assertEq(hr, 55);

        // Newer epoch with a higher index atomically updates both epoch and highestR
        vm.prank(aliased);
        protocol.onAgentRotated(2, 70, address(0xA270));
        (ep, hr,) = EL1Write.linkOf(address(protocol));
        assertEq(ep, 2);
        assertEq(hr, 70);
        assertEq(protocol.lastSyncedEpoch(), 2);
        assertEq(protocol.lastSyncedR(), 70);
        assertTrue(protocol.isKnownAgent(address(0xA270)));
    }

    function _runHyperEvmSideWithdrawalDeploy(
        CoreAccountFactory coreF,
        address predicted,
        bytes memory withdrawalCalldata
    ) internal {
        // Front-runner with wrong L2 sender is rejected
        vm.deal(address(bridge), 2 ether);
        vm.expectRevert(ICoreAccountFactory.Unauthorized.selector);
        bridge.executeAsOutbox{value: 1 ether}(stranger, address(coreF), withdrawalCalldata);

        // Real withdrawal from Elysium `predicted` succeeds and lands at the EXACT SAME ADDRESS `predicted`!
        uint256 hypeSysBefore = HyperCoreBridge.HYPE_SYSTEM_ADDRESS.balance;
        bytes memory ret = bridge.executeAsOutbox{value: 1 ether}(predicted, address(coreF), withdrawalCalldata);
        address hyperEvmProxy = abi.decode(ret, (address));
        assertEq(hyperEvmProxy, predicted);
        assertEq(hyperEvmProxy.code.length, 45);
        assertEq(
            hyperEvmProxy.code,
            abi.encodePacked(
                hex"363d3d373d3d3d363d73", coreF.coreAccountImplementation(), hex"5af43d82803e903d91602b57fd5bf3"
            )
        );

        CoreAccount coreAcct = CoreAccount(payable(hyperEvmProxy));
        assertEq(coreAcct.elysiumAccount(), predicted);
        assertEq(coreAcct.owner(), owner);
        ICoreAccount.AccountState memory st = coreAcct.accountState();
        assertEq(st.epoch, 1);
        assertEq(st.shard, AgentDerivation.shardFor(predicted));

        // The withdrawal's HYPE stays on the account's HyperEVM balance; HyperCore activation is the team's step
        assertEq(HyperCoreBridge.HYPE_SYSTEM_ADDRESS.balance, hypeSysBefore);
        assertEq(address(coreAcct).balance, 1 ether);
    }

    function test_existingElysiumDeploy_directAndFrontRunProtected() public {
        address existingElysium = address(0xE115);
        bytes32 salt = keccak256("legacy");
        ICoreAccount.InitConfig memory cfg = _defaultConfig();

        // The salt binds msg.sender: a stranger using the same inputs lands elsewhere
        address expectedDirect = coreFactory.computeDirectExistingAccountAddress(deployer, existingElysium, salt);
        assertTrue(coreFactory.computeDirectExistingAccountAddress(stranger, existingElysium, salt) != expectedDirect);
        vm.prank(deployer);
        address deployedDirect = coreFactory.deployDirectForExistingElysium(existingElysium, salt, cfg);
        assertEq(deployedDirect, expectedDirect);
        assertEq(CoreAccount(payable(deployedDirect)).elysiumAccount(), existingElysium);

        vm.expectRevert(ICoreAccountFactory.ZeroAddress.selector);
        coreFactory.deployDirectForExistingElysium(address(0), salt, cfg);
    }

    function test_implementationCannotBeInitialized() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        coreImpl.initialize(address(0x1234), _defaultConfig());

        CoreAccount prodImpl = new CoreAccount();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        prodImpl.initialize(address(0x1234), _defaultConfig());
    }

    // --------------------------------------------------------- 2. Ownership & 3-tier authorization

    function test_ownership2StepAndOwnerlessElysiumOnlyMode() public {
        CoreAccount acct = _deployDirectAccount(keccak256("own"), _defaultConfig());

        address newOwner = address(0x0A02);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        acct.transferOwnership(newOwner);

        vm.prank(owner);
        acct.transferOwnership(newOwner);
        assertEq(acct.pendingOwner(), newOwner);
        assertEq(acct.owner(), owner);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        acct.acceptOwnership();

        // Ownerless at init (`owner == address(0)`) also succeeds cleanly and forces ownerActionsEnabled == false
        ICoreAccount.InitConfig memory ownerlessCfg = _defaultConfig();
        ownerlessCfg.owner = address(0);
        ownerlessCfg.ownerActionsEnabled = true;
        CoreAccount ownerless = _deployDirectAccount(keccak256("ownerless"), ownerlessCfg);
        assertEq(ownerless.owner(), address(0));
        bool ownerlessEnabled = ownerless.accountState().ownerActionsEnabled;
        assertFalse(ownerlessEnabled);

        // Owner cancelling a pending transfer with transferOwnership(address(0)) keeps ownership & policy intact
        vm.prank(owner);
        acct.transferOwnership(address(0));
        assertEq(acct.pendingOwner(), address(0));
        assertEq(acct.owner(), owner);
        bool stillEnabled = acct.accountState().ownerActionsEnabled;
        assertTrue(stillEnabled);

        vm.prank(owner);
        acct.transferOwnership(newOwner);
        vm.prank(newOwner);
        acct.acceptOwnership();
        assertEq(acct.owner(), newOwner);
        assertEq(acct.pendingOwner(), address(0));

        // Renounce ownership -> ownerless Elysium-only mode AND disables ownerActionsEnabled
        vm.prank(newOwner);
        acct.renounceOwnership();
        assertEq(acct.owner(), address(0));
        bool enabledAfterRenounce = acct.accountState().ownerActionsEnabled;
        assertFalse(enabledAfterRenounce);

        // Old owner can no longer send CoreWriter actions
        bytes memory spot =
            coreWriterCall(L1Write.ACTION_SPOT_SEND, abi.encode(address(0xCAFE), uint64(0), uint64(100)));
        vm.prank(newOwner);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.execute(L1Write.CORE_WRITER, 0, spot);

        // Linked Elysium contract via Bridge/Outbox STILL CAN!
        bridge.executeAsOutbox(
            acct.elysiumAccount(), address(acct), abi.encodeCall(ICoreAccount.execute, (L1Write.CORE_WRITER, 0, spot))
        );
        assertEq(coreWriter.count(), 1);
    }

    function test_sovereignElysiumOwnershipControl_revokesAndReplacesOwner() public {
        ICoreAccount.InitConfig memory cfg = _defaultConfig();
        cfg.ownerActionsEnabled = false;
        CoreAccount acct = _deployDirectAccount(keccak256("sov-own"), cfg);
        address elAcct = acct.elysiumAccount();
        userExists.setExists(address(acct), true);
        vm.roll(100);

        // Rogue owner stages a pendingOwner and rotates while ownerActionsEnabled == false
        address accomplice = address(0xBAD2);
        vm.deal(owner, 1 ether);
        vm.startPrank(owner);
        acct.transferOwnership(accomplice);
        acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        vm.stopPrank();
        assertEq(acct.pendingOwner(), accomplice);
        assertEq(acct.accountState().rotationCount, 1);

        // 1. Sovereign linkedElysium calls renounceOwnership() -> immediately evicts owner & clears pendingOwner
        bridge.executeAsOutbox(elAcct, address(acct), abi.encodeCall(CoreAccount.renounceOwnership, ()));
        assertEq(acct.owner(), address(0));
        assertEq(acct.pendingOwner(), address(0));

        // Evicted owner can no longer rotate, sync, or transferOwnership; staged accomplice cannot acceptOwnership
        vm.startPrank(owner);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.syncRotationToElysium(0.01 ether, 100_000, 1 gwei);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, owner));
        acct.transferOwnership(accomplice);
        vm.stopPrank();

        vm.prank(accomplice);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, accomplice));
        acct.acceptOwnership();

        // While owner == address(0), setOwnerActionsEnabled(true) normalizes ownerActionsEnabled to false
        bridge.executeAsOutbox(elAcct, address(acct), abi.encodeCall(CoreAccount.setOwnerActionsEnabled, (true)));
        assertFalse(acct.accountState().ownerActionsEnabled);

        // 2. Sovereign linkedElysium appoints a new ops owner in 1 step -> starts non-custodial (ownerActionsEnabled == false)
        address opsSafe = address(0x0951);
        bridge.executeAsOutbox(elAcct, address(acct), abi.encodeCall(CoreAccount.transferOwnership, (opsSafe)));
        assertEq(acct.owner(), opsSafe);
        assertEq(acct.pendingOwner(), address(0));
        bool enabledAfterAppoint = acct.accountState().ownerActionsEnabled;
        assertFalse(enabledAfterAppoint);

        // opsSafe can rotate, cannot send CoreWriter actions
        vm.deal(opsSafe, 1 ether);
        vm.startPrank(opsSafe);
        acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.execute(
            L1Write.CORE_WRITER, 0, coreWriterCall(L1Write.ACTION_SPOT_SEND, abi.encode(stranger, uint64(0), uint64(1)))
        );
        // opsSafe stages a pending transfer before being replaced
        acct.transferOwnership(accomplice);
        vm.stopPrank();
        assertEq(acct.pendingOwner(), accomplice);

        // 3. Sovereign linkedElysium enables ownerActions, then atomically replaces opsSafe -> clears accomplice pendingOwner
        bridge.executeAsOutbox(elAcct, address(acct), abi.encodeCall(CoreAccount.setOwnerActionsEnabled, (true)));
        address opsSafeV2 = address(0x0952);
        bridge.executeAsOutbox(elAcct, address(acct), abi.encodeCall(CoreAccount.transferOwnership, (opsSafeV2)));
        assertEq(acct.owner(), opsSafeV2);
        assertEq(acct.pendingOwner(), address(0));

        // 4. Sovereign linkedElysium calling transferOwnership(address(0)) revokes owner & disables ownerActionsEnabled
        bridge.executeAsOutbox(elAcct, address(acct), abi.encodeCall(CoreAccount.transferOwnership, (address(0))));
        assertEq(acct.owner(), address(0));
        bool enabledAfterZeroTransfer = acct.accountState().ownerActionsEnabled;
        assertFalse(enabledAfterZeroTransfer);

        // Stranger still cannot call renounceOwnership
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        acct.renounceOwnership();
    }

    // --------------------------------------------------------- 3. Master CoreWriter actions + vault lock + arbitrary calls

    function test_masterActions_ownerAndOutboxAndVaultLock() public {
        CoreAccount acct = _deployDirectAccount(keccak256("actions"), _defaultConfig());

        // Owner sends master-only CoreWriter actions through `execute`
        // (approveBuilderFee 12, sendAsset 13, finalizeEvmContract 8, spotSend 6)
        vm.startPrank(owner);
        acct.execute(
            L1Write.CORE_WRITER,
            0,
            coreWriterCall(L1Write.ACTION_APPROVE_BUILDER_FEE, abi.encode(uint64(50), address(0xB01D)))
        );
        acct.execute(
            L1Write.CORE_WRITER,
            0,
            coreWriterCall(
                L1Write.ACTION_SEND_ASSET,
                abi.encode(address(0xCAFE), address(0), uint32(0), L1Write.SPOT_DEX, uint64(0), uint64(100e8))
            )
        );
        acct.execute(
            L1Write.CORE_WRITER,
            0,
            coreWriterCall(L1Write.ACTION_FINALIZE_EVM_CONTRACT, abi.encode(uint64(7), uint8(1), uint64(2)))
        );
        acct.execute(
            L1Write.CORE_WRITER,
            0,
            coreWriterCall(L1Write.ACTION_SPOT_SEND, abi.encode(address(0xCAFE), uint64(0), uint64(50e8)))
        );
        vm.stopPrank();
        assertEq(coreWriter.count(), 4);
        assertEq(
            coreWriter.lastAction(),
            L1Write.encodeAction(L1Write.ACTION_SPOT_SEND, abi.encode(address(0xCAFE), uint64(0), uint64(50e8)))
        );

        // Vault transfers are a plain CoreWriter action too (HyperCore enforces the vault lock)
        vm.prank(owner);
        acct.execute(
            L1Write.CORE_WRITER,
            0,
            coreWriterCall(L1Write.ACTION_VAULT_TRANSFER, abi.encode(address(0x7A01), false, uint64(500)))
        );
        assertEq(coreWriter.count(), 5);
    }

    function test_arbitraryCalls_andAction9Guard() public {
        CoreAccount acct = _deployDirectAccount(keccak256("exec"), _defaultConfig());
        ArbitraryTarget target = new ArbitraryTarget();
        vm.deal(address(acct), 1 ether);

        // Linked Elysium can ALWAYS call execute (even when ownerActionsEnabled == false)
        address elAcct = acct.elysiumAccount();
        bytes memory pingCall =
            abi.encodeCall(ICoreAccount.execute, (address(target), 0, abi.encodeCall(ArbitraryTarget.ping, (5))));
        bytes memory outboxRes = bridge.executeAsOutbox(elAcct, address(acct), pingCall);
        assertEq(abi.decode(abi.decode(outboxRes, (bytes)), (uint256)), 5);

        // Owner can also call execute & executeBatch when ownerActionsEnabled == true
        vm.prank(owner);
        bytes memory res = acct.execute(address(target), 0.2 ether, abi.encodeCall(ArbitraryTarget.ping, (5)));
        assertEq(abi.decode(res, (uint256)), 10);
        assertEq(target.receivedEth(), 0.2 ether);

        ICoreAccount.Call[] memory calls = new ICoreAccount.Call[](2);
        calls[0] = ICoreAccount.Call(address(target), 0, abi.encodeCall(ArbitraryTarget.ping, (3)));
        calls[1] = ICoreAccount.Call(
            L1Write.CORE_WRITER,
            0,
            abi.encodeCall(
                ICoreWriter.sendRawAction,
                (L1Write.encodeAction(L1Write.ACTION_USD_CLASS_TRANSFER, abi.encode(uint64(1), true)))
            )
        );
        vm.prank(owner);
        acct.executeBatch(calls);
        assertEq(target.counter(), 13);
        assertEq(coreWriter.count(), 1);

        // A manual API-wallet approval (Action 9) is just another CoreWriter action through `execute`
        bytes memory addWallet =
            L1Write.encodeAction(L1Write.ACTION_ADD_API_WALLET, abi.encode(address(0x1234), string("manual-1")));
        vm.prank(owner);
        acct.execute(L1Write.CORE_WRITER, 0, abi.encodeCall(ICoreWriter.sendRawAction, (addWallet)));
        assertEq(coreWriter.count(), 2);
        assertEq(coreWriter.lastAction(), addWallet);
    }

    function test_trustlessMode_ownerCannotMoveFundsOrRug_elysiumAlwaysCan() public {
        ICoreAccount.InitConfig memory cfg = _defaultConfig();
        cfg.ownerActionsEnabled = false;
        CoreAccount acct = _deployDirectAccount(keccak256("trustless"), cfg);
        ArbitraryTarget target = new ArbitraryTarget();
        userExists.setExists(address(acct), true);
        usdc.mint(address(acct), 500e6);
        vm.deal(address(acct), 2 ether);
        vm.deal(owner, 1 ether);
        vm.roll(100);

        // Set up a Kinetiq deposit-wallet token (blocked for non-custodial owner to prevent fake-ticker robbery)
        MockErc20 depToken = new MockErc20(false);
        MockDepositWallet depWallet = new MockDepositWallet(address(depToken), 1332);
        depositFactory.registerWallet(address(depToken), 1332, depWallet.getHyperCoreDeployer(), address(depWallet));
        tokenInfoPrecompile.setResponse(
            abi.encode(
                EL1Read.TokenInfo({
                    name: "EACCAT",
                    spots: new uint64[](0),
                    deployerTradingFeeShare: 0,
                    deployer: depWallet.getHyperCoreDeployer(),
                    evmContract: address(depWallet),
                    szDecimals: 2,
                    weiDecimals: 8,
                    evmExtraWeiDecimals: 10
                })
            )
        );
        depToken.mint(address(acct), 100e18);

        // Owner CANNOT invoke any custodial/fund-stealing, CoreWriter, arbitrary call, or config action
        vm.startPrank(owner);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.execute(
            L1Write.CORE_WRITER,
            0,
            coreWriterCall(L1Write.ACTION_SPOT_SEND, abi.encode(stranger, uint64(0), uint64(100)))
        );
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.execute(address(target), 0, abi.encodeCall(ArbitraryTarget.ping, (1)));
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.updateShardParent(2, PARENT_X_2, PARENT_Y_ODD_2);
        // Owner also CANNOT re-enable ownerActionsEnabled on itself!
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.setOwnerActionsEnabled(true);

        // Non-custodial owner CANNOT bridge Kinetiq deposit-wallet tokens (prevents fake-ticker robbery)
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreBridge.DepositWalletNotAllowed.selector, address(depWallet), address(depToken), uint64(1332)
            )
        );
        acct.bridgeToCore(address(depToken), 1332, 100e18, L1Write.SPOT_DEX);

        // Non-custodial owner CANNOT drain contract HYPE via refundTo (must pay retryable fee via msg.value)
        vm.expectRevert(
            abi.encodeWithSelector(ICoreAccount.InsufficientHypeBalance.selector, 0.01 ether + 100_000 gwei, 0)
        );
        acct.bridgeToElysium(address(usdc), eoaRefund, 100e6, 0.01 ether, 100_000, 1 gwei);
        vm.expectRevert(
            abi.encodeWithSelector(ICoreAccount.InsufficientHypeBalance.selector, 0.01 ether + 100_000 gwei, 0)
        );
        acct.bridgeToElysium(address(0), address(0), 0.5 ether, 0.01 ether, 100_000, 1 gwei);

        {
            // Non-custodial owner CAN perform fast non-ruggable ops:
            // 1. Agent rotation & sync (paying retryable fee from msg.value)
            uint256 acctBalBefore = address(acct).balance;
            (address a1, uint32 r1, uint256 tid) = acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
            assertGt(r1, 0);
            assertEq(a1, acct.agentFor(r1));
            assertEq(tid, 1);
            assertEq(address(acct).balance, acctBalBefore, "rotation must not spend contract HYPE");

            // 2. Self-directed USDC bridgeToCore (exact & sweep-all)
            uint256 bridgedUsdc = acct.bridgeToCore(address(usdc), 0, 200e6, L1Write.PERP_DEX);
            assertEq(bridgedUsdc, 200e6);
            assertEq(circleWallet.lastRecipient(), address(acct));
            assertEq(circleWallet.lastDex(), L1Write.PERP_DEX);

            // 3. Self-directed bridgeFromCore
            acct.bridgeFromCore(0, 100e8, L1Write.SPOT_DEX);

            // 4. HyperEVM -> linkedElysium ERC-20 & HYPE bridges (paying the fee from msg.value; funds only reach linkedElysium)
            uint256 fee = 0.01 ether + (100_000 * 1 gwei);
            uint256 bridgedErc20 =
                acct.bridgeToElysium{value: fee}(address(usdc), eoaRefund, 100e6, 0.01 ether, 100_000, 1 gwei);
            assertEq(bridgedErc20, 100e6);
            assertEq(router.lastTo(), acct.elysiumAccount());
            assertEq(router.lastAmount(), 100e6);
            assertEq(address(acct).balance, acctBalBefore, "erc20 bridge must not spend contract HYPE");

            uint256 bridgedHype =
                acct.bridgeToElysium{value: fee}(address(0), address(0), type(uint256).max, 0.01 ether, 100_000, 1 gwei);
            assertEq(bridgedHype, 2 ether);
            assertEq(inbox.lastL2CallValue(), 2 ether);
            assertEq(address(acct).balance, 0, "sweep sends everything; the owner's msg.value paid the fee");
        }
        vm.stopPrank();

        // Meanwhile, linked Elysium ALWAYS has full access (CoreWriter, execute, deposit-wallet bridge, config, Outbox-funded rotateAndSync)
        address elAcct = acct.elysiumAccount();
        bridge.executeAsOutbox(
            elAcct,
            address(acct),
            executeCoreAction(L1Write.ACTION_SPOT_SEND, abi.encode(address(0xCAFE), uint64(0), uint64(1)))
        );
        bridge.executeAsOutbox(
            elAcct,
            address(acct),
            abi.encodeCall(ICoreAccount.execute, (address(target), 0, abi.encodeCall(ArbitraryTarget.ping, (7))))
        );
        assertEq(target.counter(), 7);
        // Linked Elysium CAN bridge Kinetiq deposit-wallet tokens (with type(uint256).max sweep-all!)
        bridge.executeAsOutbox(
            elAcct,
            address(acct),
            abi.encodeCall(ICoreAccount.bridgeToCore, (address(depToken), 1332, type(uint256).max, L1Write.SPOT_DEX))
        );
        assertEq(depWallet.lastAmount(), 100e18);
        assertEq(depWallet.lastRecipient(), address(acct));
        // The account's HYPE was swept, so linked Elysium supplies the retryable fee with its Outbox call (payable)
        bridge.executeAsOutbox{value: 0.02 ether}(
            elAcct, address(acct), abi.encodeCall(ICoreAccount.rotateAndSync, (0.01 ether, 100_000, 1 gwei))
        );
        assertEq(acct.accountState().rotationCount, 2);
        bridge.executeAsOutbox(
            elAcct,
            address(acct),
            executeCoreAction(L1Write.ACTION_ADD_API_WALLET, abi.encode(address(0x1234), string("el-key")))
        );
    }

    // --------------------------------------------------------- 4. Rotation: auth, activation, dust revert, strict round-robin, sync, & epoch migration

    function test_rotation_activationRoundRobinDustRevertAndSync() public {
        CoreAccount acct = _deployDirectAccount(keccak256("rot"), _defaultConfig());
        vm.roll(100);

        // 0. Stranger is blocked from rotating (fixes C-3 uint32 exhaustion DoS)
        vm.prank(stranger);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.rotateAndSync(0.01 ether, 100_000, 1 gwei);

        // 1. Fails fast if Core account is not activated yet
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        vm.expectRevert(ICoreAccount.CoreAccountNotActivated.selector);
        acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);

        // syncRotationToElysium fails before first approval
        vm.prank(owner);
        vm.expectRevert(ICoreAccount.NoAgentApproved.selector);
        acct.syncRotationToElysium{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);

        // Activate Core account
        userExists.setExists(address(acct), true);

        // 2. First rotation by owner -> r >= 1 (fixes H-3), slot 0 ("cw-a"), synced as ticket 1
        vm.prank(owner);
        (address a1, uint32 r1, uint256 tid1) = acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        assertEq(tid1, 1);
        assertGt(r1, 0);
        assertEq(a1, acct.agentFor(r1));
        assertEq(acct.accountState().highestR, r1);
        assertEq(acct.accountState().rotationCount, 1);
        assertEq(coreWriter.lastAction(), abi.encodePacked(uint8(1), uint24(9), abi.encode(a1, string("cw-a"))));

        // syncRotationToElysium re-sends the same approval (e.g. a failed retryable) and validates retryable params
        vm.prank(owner);
        vm.expectRevert(ICoreAccount.InvalidRetryableParams.selector);
        acct.syncRotationToElysium{value: 0.02 ether}(0.01 ether, 0, 1 gwei);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(ICoreAccount.InsufficientHypeBalance.selector, 0.01 ether + 100_000 * 1 gwei, 0)
        );
        acct.syncRotationToElysium(0.01 ether, 100_000, 1 gwei);

        vm.prank(owner);
        uint256 syncTid = acct.syncRotationToElysium{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        assertEq(syncTid, 2);
        assertEq(inbox.lastData(), abi.encodeWithSignature("onAgentRotated(uint32,uint32,address)", uint32(1), r1, a1));

        // 3. Second rotation by owner immediately -> slot 1 ("cw-b"), ticket 3
        vm.prank(owner);
        (address a2, uint32 r2,) = acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        assertGt(r2, r1);
        assertEq(acct.accountState().rotationCount, 2);
        assertEq(coreWriter.lastAction(), abi.encodePacked(uint8(1), uint24(9), abi.encode(a2, string("cw-b"))));

        // 4. Pre-dust this block's candidate for rotation 3 -> reverts CandidateDusted, retry next block
        vm.roll(block.number + 1);
        address dustedAgent;
        {
            bytes32 pHash = blockhash(block.number - 1);
            uint256 ent0 = uint256(keccak256(abi.encodePacked(pHash, address(acct), r2)));
            uint32 dustedR = r2 + uint32(ent0 % acct.JUMP_RANGE()) + 1;
            dustedAgent = acct.agentFor(dustedR);
        }
        userExists.setExists(dustedAgent, true);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ICoreAccount.CandidateDusted.selector, dustedAgent));
        acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        vm.roll(block.number + 1);

        // Rotation 3 via rotateAndSync -> fresh candidate, uses slot 2 ("cw-c"), sends onAgentRotated(epoch, r3)!
        vm.prank(owner);
        (address a3, uint32 r3, uint256 tid) = acct.rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        assertTrue(a3 != dustedAgent);
        assertGt(r3, r2);
        assertEq(acct.accountState().rotationCount, 3);
        assertEq(tid, 4);
        assertEq(coreWriter.lastAction(), abi.encodePacked(uint8(1), uint24(9), abi.encode(a3, string("cw-c"))));
        assertEq(inbox.lastTo(), acct.elysiumAccount());
        assertEq(inbox.lastExcessFeeRefund(), acct.elysiumAccount());
        assertEq(inbox.lastData(), abi.encodeWithSignature("onAgentRotated(uint32,uint32,address)", uint32(1), r3, a3));

        // 5. Epoch migration + rotation via linked Elysium Outbox works even in ownerless mode (H-4)!
        _assertEpochMigrationInOwnerlessMode(acct);
    }

    function _assertEpochMigrationInOwnerlessMode(
        CoreAccount acct
    ) internal {
        vm.prank(owner);
        acct.renounceOwnership();
        assertEq(acct.owner(), address(0));

        // Non-monotonic epoch rejected
        address elAcct = acct.elysiumAccount();
        vm.expectRevert(abi.encodeWithSelector(ICoreAccount.EpochNotMonotonic.selector, 1, 1));
        bridge.executeAsOutbox(
            elAcct, address(acct), abi.encodeCall(ICoreAccount.updateShardParent, (1, PARENT_X_2, PARENT_Y_ODD_2))
        );

        // Valid epoch 2 migration + rotateAndSync via Outbox in ownerless mode!
        bridge.executeAsOutbox(
            elAcct, address(acct), abi.encodeCall(ICoreAccount.updateShardParent, (2, PARENT_X_2, PARENT_Y_ODD_2))
        );

        bytes memory ret = bridge.executeAsOutbox{value: 0.02 ether}(
            elAcct, address(acct), abi.encodeCall(ICoreAccount.rotateAndSync, (0.01 ether, 100_000, 1 gwei))
        );
        (address a4, uint32 r4,) = abi.decode(ret, (address, uint32, uint256));
        assertEq(acct.accountState().rotationCount, 4);
        assertEq(coreWriter.lastAction(), abi.encodePacked(uint8(1), uint24(9), abi.encode(a4, string("cw-a"))));
        assertEq(inbox.lastData(), abi.encodeWithSignature("onAgentRotated(uint32,uint32,address)", uint32(2), r4, a4));
        assertEq(acct.accountState().lastAgent, a4);
    }

    function test_shardParentMigration_nonCustodialMode_viaICoreAccountOutbox() public {
        ICoreAccount.InitConfig memory cfg = _defaultConfig();
        cfg.ownerActionsEnabled = false;
        CoreAccount acct = _deployDirectAccount(keccak256("non-custodial-migrate"), cfg);
        address elAcct = acct.elysiumAccount();
        userExists.setExists(address(acct), true);

        // Non-custodial owner cannot call updateShardParent directly
        vm.prank(owner);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        ICoreAccount(address(acct)).updateShardParent(2, PARENT_X_2, PARENT_Y_ODD_2);

        // Linked Elysium authorizes migration via Outbox using ICoreAccount.updateShardParent
        bridge.executeAsOutbox(
            elAcct, address(acct), abi.encodeCall(ICoreAccount.updateShardParent, (2, PARENT_X_2, PARENT_Y_ODD_2))
        );
        assertEq(acct.accountState().epoch, 2);
        assertEq(acct.accountState().parentX, PARENT_X_2);
        assertEq(acct.accountState().parentYOdd, PARENT_Y_ODD_2);

        // Non-custodial owner can immediately rotate & sync under the migrated epoch (paying fee via msg.value)
        vm.deal(owner, 0.05 ether);
        vm.prank(owner);
        (address newAgent, uint32 newR,) =
            ICoreAccount(address(acct)).rotateAndSync{value: 0.02 ether}(0.01 ether, 100_000, 1 gwei);
        assertEq(acct.accountState().lastAgent, newAgent);
        assertEq(acct.accountState().lastAgentEpoch, 2);
        assertEq(
            inbox.lastData(),
            abi.encodeWithSignature("onAgentRotated(uint32,uint32,address)", uint32(2), newR, newAgent)
        );
    }

    // --------------------------------------------------------- 5. Max-amount sweeps via bridge*, & accountState()

    function test_sweeps_andAccountState() public {
        CoreAccount acct = _deployDirectAccount(keccak256("sweep"), _defaultConfig());

        // Max-amount bridging is gated to owner or linked Elysium (stranger blocked)
        usdc.mint(address(acct), 400e6);
        vm.deal(address(acct), 0.35 ether + 7);

        vm.startPrank(stranger);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.bridgeToCore(address(usdc), 0, type(uint256).max, L1Write.PERP_DEX);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.bridgeToCore(address(0), 150, type(uint256).max, L1Write.SPOT_DEX);
        vm.stopPrank();

        // Owner bridges entire USDC balance with type(uint256).max -> routes to chosen destinationDex (PERP_DEX)
        vm.prank(owner);
        uint256 sweptUsdc = acct.bridgeToCore(address(usdc), 0, type(uint256).max, L1Write.PERP_DEX);
        assertEq(sweptUsdc, 400e6);
        assertEq(circleWallet.lastRecipient(), address(acct));
        assertEq(circleWallet.lastDex(), L1Write.PERP_DEX);

        // Wrong coreToken for native HYPE reverts TokenMismatch
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.TokenMismatch.selector, 0, address(0), address(0)));
        acct.bridgeToCore(address(0), 0, type(uint256).max, L1Write.SPOT_DEX);

        // Linked Elysium (via Outbox) sweeps all native HYPE, floored to 1e10 alignment
        uint256 sysBefore = HyperCoreBridge.HYPE_SYSTEM_ADDRESS.balance;
        bytes memory ret = bridge.executeAsOutbox(
            acct.elysiumAccount(),
            address(acct),
            abi.encodeCall(ICoreAccount.bridgeToCore, (address(0), 150, type(uint256).max, L1Write.SPOT_DEX))
        );
        uint256 sweptHype = abi.decode(ret, (uint256));
        assertEq(sweptHype, 0.35 ether);
        assertEq(HyperCoreBridge.HYPE_SYSTEM_ADDRESS.balance - sysBefore, 0.35 ether);
        assertEq(address(acct).balance, 7);

        // Sub-alignment remainder (7 wei) floors to 0 and reverts ZeroAmount
        vm.prank(owner);
        vm.expectRevert(HyperCoreBridge.ZeroAmount.selector);
        acct.bridgeToCore(address(0), 150, type(uint256).max, L1Write.SPOT_DEX);

        // bridgeToElysium with type(uint256).max rejects stranger & contract refundTo (for ERC-20)
        usdc.mint(address(acct), 200e6);
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.bridgeToElysium{value: 0.02 ether}(
            address(usdc), eoaRefund, type(uint256).max, 0.01 ether, 100_000, 1 gwei
        );

        // The HYPE sweep above emptied the account, so the caller supplies the retryable fee (payable)
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.RefundToHasCodeOnL1.selector, address(acct)));
        acct.bridgeToElysium{value: 0.01 ether + 100_000 gwei}(
            address(usdc), address(acct), type(uint256).max, 0.01 ether, 100_000, 1 gwei
        );

        vm.prank(owner);
        uint256 sweptUsdcToEl = acct.bridgeToElysium{value: 0.01 ether + 100_000 gwei}(
            address(usdc), eoaRefund, type(uint256).max, 0.01 ether, 100_000, 1 gwei
        );
        assertEq(sweptUsdcToEl, 200e6);
        assertEq(router.lastTo(), acct.elysiumAccount());
        assertEq(router.lastRefundTo(), eoaRefund);
        assertEq(router.lastAmount(), 200e6);

        // accountState
        ICoreAccount.AccountState memory st = acct.accountState();
        assertEq(st.elysiumAccount, acct.elysiumAccount());
        assertEq(st.epoch, 1);
        assertEq(st.shard, AgentDerivation.shardFor(address(acct)));
        assertEq(st.parentX, PARENT_X);
        assertEq(st.lastAgent, address(0));
    }

    // --------------------------------------------------------- 6. Deep coverage: bridging, edge cases, adversarial & fuzz

    function test_bridgingEntrypoints_onAccount() public {
        CoreAccount acct = _deployDirectAccount(keccak256("bridge-all"), _defaultConfig());
        vm.deal(address(acct), 5 ether);
        usdc.mint(address(acct), 1_000e6);

        // Unauthorized blocked on all bridging entrypoints
        vm.startPrank(stranger);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.bridgeToCore(address(usdc), 0, 100e6, L1Write.SPOT_DEX);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.bridgeFromCore(0, 100e8, L1Write.SPOT_DEX);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.bridgeToElysium(address(0), address(0), 1 ether, 0.01 ether, 100_000, 1 gwei);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.bridgeToElysium(address(usdc), eoaRefund, 100e6, 0.01 ether, 100_000, 1 gwei);
        vm.stopPrank();

        // Authorized owner calls all bridging paths
        vm.startPrank(owner);
        uint256 bridged = acct.bridgeToCore(address(usdc), 0, 250e6, L1Write.SPOT_DEX);
        assertEq(bridged, 250e6);
        assertEq(circleWallet.lastAmount(), 250e6);
        assertEq(circleWallet.lastRecipient(), address(acct));

        acct.bridgeFromCore(0, 100e8, L1Write.SPOT_DEX);
        assertEq(coreWriter.count(), 1);

        // H-4: Unlinked coreToken reverts TokenNotLinked in bridgeFromCore
        tokenInfoPrecompile.setResponse(
            abi.encode(
                EL1Read.TokenInfo({
                    name: "UNLINKED",
                    spots: new uint64[](0),
                    deployerTradingFeeShare: 0,
                    deployer: address(0),
                    evmContract: address(0),
                    szDecimals: 2,
                    weiDecimals: 8,
                    evmExtraWeiDecimals: 0
                })
            )
        );
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.TokenNotLinked.selector, uint64(9999)));
        acct.bridgeFromCore(9999, 100e8, L1Write.SPOT_DEX);

        // M-4: gasLimit == 0 or maxFeePerGas == 0 reverts InvalidRetryableParams
        vm.expectRevert(HyperCoreBridge.InvalidRetryableParams.selector);
        acct.bridgeToElysium(address(0), address(0), 1 ether, 0.01 ether, 0, 1 gwei);
        vm.expectRevert(HyperCoreBridge.InvalidRetryableParams.selector);
        acct.bridgeToElysium(address(usdc), eoaRefund, 100e6, 0.01 ether, 100_000, 0);

        uint256 bridgedHype = acct.bridgeToElysium(address(0), address(0), 1 ether, 0.01 ether, 100_000, 1 gwei);
        assertEq(bridgedHype, 1 ether);
        assertEq(inbox.lastL2CallValue(), 1 ether);

        uint256 bridgedUsdcToEl = acct.bridgeToElysium(address(usdc), eoaRefund, 300e6, 0.01 ether, 100_000, 1 gwei);
        assertEq(bridgedUsdcToEl, 300e6);
        assertEq(router.lastAmount(), 300e6);
        assertEq(router.lastRefundTo(), eoaRefund);

        // Insufficient HYPE balance reverts cleanly
        vm.expectRevert();
        acct.bridgeToElysium(address(0), address(0), 100 ether, 0.01 ether, 100_000, 1 gwei);
        vm.stopPrank();
    }

    function test_securityGuards_selfCallReentrancyBlockZeroAndBadPrecompile() public {
        CoreAccount acct = _deployDirectAccount(keccak256("guards"), _defaultConfig());

        // A self-call runs with `msg.sender == address(acct)`, which is never authorized
        vm.startPrank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICoreAccount.CallFailed.selector, 0, abi.encodeWithSelector(ICoreAccount.Unauthorized.selector)
            )
        );
        acct.execute(address(acct), 0, abi.encodeCall(CoreAccount.setOwnerActionsEnabled, (true)));

        // Owner can one-way disable ownerActionsEnabled, locking itself out permanently
        acct.setOwnerActionsEnabled(false);
        assertFalse(acct.accountState().ownerActionsEnabled);
        vm.expectRevert(ICoreAccount.Unauthorized.selector);
        acct.setOwnerActionsEnabled(true);
        vm.stopPrank();

        // Linked Elysium can re-enable it if governance decides to
        bridge.executeAsOutbox(
            acct.elysiumAccount(), address(acct), abi.encodeCall(CoreAccount.setOwnerActionsEnabled, (true))
        );
        assertTrue(acct.accountState().ownerActionsEnabled);

        // Reentrancy blocked in execute -> authorized owner target re-entering rotateAndSync() hits OZ ReentrancyGuardTransient!
        ArbitraryTarget target = new ArbitraryTarget();
        ICoreAccount.InitConfig memory reenterCfg = _defaultConfig();
        reenterCfg.owner = address(target);
        CoreAccount reenterAcct = _deployDirectAccount(keccak256("reenter"), reenterCfg);
        vm.prank(address(target));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICoreAccount.CallFailed.selector,
                0,
                abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)
            )
        );
        reenterAcct.execute(address(target), 0, abi.encodeCall(ArbitraryTarget.reenterRotate, (address(reenterAcct))));

        vm.startPrank(owner);
        // Failed batch element reports exact index
        ICoreAccount.Call[] memory calls = new ICoreAccount.Call[](2);
        calls[0] = ICoreAccount.Call(address(target), 0, abi.encodeCall(ArbitraryTarget.ping, (1)));
        calls[1] = ICoreAccount.Call(address(target), 0, abi.encodeCall(ArbitraryTarget.failAlways, ()));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICoreAccount.CallFailed.selector, 1, abi.encodeWithSignature("Error(string)", "boom")
            )
        );
        acct.executeBatch(calls);
        vm.stopPrank();

        // Rotation reads via L1Read, so malformed (non-0/1 bool) precompile returndata reverts
        MockPrecompile badPrecompile = new MockPrecompile();
        vm.etch(EL1Read.CORE_USER_EXISTS, address(badPrecompile).code);
        MockPrecompile(EL1Read.CORE_USER_EXISTS).setResponse(abi.encode(uint256(2)));
        vm.prank(owner);
        vm.expectRevert();
        acct.rotateAndSync(0.01 ether, 100_000, 1 gwei);
    }

    function test_sameAddress_plainNonProxyContractAndHyperEvmCoreAccount_endToEnd() public {
        bytes32 userSalt = keccak256("plain-vault-v1");
        uint256 snapBeforeDeploy = vm.snapshotState();

        // Elysium side: deploy a PLAIN, non-proxy contract with normal constructor + immutable fields via CREATE3
        ElysiumAccountFactory elF = _deployCanonicalElysiumFactory();
        address predicted = elF.computeAddress(deployer, userSalt);
        ICoreAccount.InitConfig memory coreCfg = _defaultConfig();
        bytes memory creationCode = abi.encodePacked(
            type(SamplePlainProtocol).creationCode, abi.encode(owner, uint256(25), address(elF), coreCfg)
        );
        vm.deal(deployer, 2 ether);
        vm.prank(deployer);
        address plainContract = elF.deployElysium{value: 1 ether}(userSalt, creationCode);

        assertEq(plainContract, predicted);
        assertTrue(_isElysiumDeployment(elF, plainContract));
        SamplePlainProtocol proto = SamplePlainProtocol(payable(plainContract));
        assertEq(proto.ADMIN(), owner);
        assertEq(proto.FEE_BPS(), 25);
        assertEq(proto.coreAccount(), predicted);
        (uint32 ep, uint32 hr, address linkedCore) = EL1Write.linkOf(plainContract);
        assertEq(ep, 1);
        assertEq(hr, 0);
        assertEq(linkedCore, predicted);
        assertEq(arbSys.lastDestination(), address(elF));
        bytes memory withdrawalCalldata = arbSys.lastData();

        // HyperEVM side: Outbox deploys CoreAccount proxy at the EXACT SAME ADDRESS `predicted`!
        vm.revertToState(snapBeforeDeploy);
        CoreAccountFactory coreF = _deployCanonicalCoreFactory();
        _runHyperEvmSideWithdrawalDeploy(coreF, predicted, withdrawalCalldata);
    }

    function test_elysiumCoreLinked_instantLaunchExistingAndValidation() public {
        SampleUupsProtocolV1 v1Impl = new SampleUupsProtocolV1();
        bytes32 salt = keccak256("instant-v1");

        // Instant-launch path (_initCoreLink): no Arbitrum withdrawal wait
        bytes memory initInstant =
            abi.encodeCall(SampleUupsProtocolV1.initializeInstant, (owner, address(elysiumFactory), 1));
        bytes memory creationInstant =
            abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(v1Impl), initInstant));
        vm.prank(deployer);
        address proxy = elysiumFactory.deployElysium(salt, creationInstant);
        assertTrue(_isElysiumDeployment(elysiumFactory, proxy));
        {
            (address recordedDeployer, bytes32 recordedSalt) = elysiumFactory.elysiumDeployment(proxy);
            assertEq(recordedDeployer, deployer);
            assertEq(recordedSalt, salt);
        }
        SampleUupsProtocolV1 proto = SampleUupsProtocolV1(payable(proxy));
        assertEq(proto.coreAccount(), proxy);
        (uint32 ep, uint32 hr, address linked) = EL1Write.linkOf(proxy);
        assertEq(ep, 1);
        assertEq(hr, 0);
        assertEq(linked, proxy);

        // _sendToCoreAccount dispatches via ArbSys
        uint256 wid = proto.requestSpotSend(address(0xCAFE), 0, 123);
        assertEq(wid, 0);
        assertEq(arbSys.lastDestination(), proxy);
        assertEq(
            arbSys.lastData(),
            executeCoreAction(L1Write.ACTION_SPOT_SEND, abi.encode(address(0xCAFE), uint64(0), uint64(123)))
        );

        // _deployCoreAccountAtSameAddress fails fast on invalid InitConfig (zero parentX) and rolls back the factory record
        ICoreAccount.InitConfig memory badCfg = _defaultConfig();
        badCfg.parentX = bytes32(0);
        bytes memory badInit = abi.encodeCall(SampleUupsProtocolV1.initialize, (owner, address(elysiumFactory), badCfg));
        bytes memory badCreation =
            abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(v1Impl), badInit));
        address actualPredicted = elysiumFactory.computeAddress(deployer, keccak256("bad-cfg"));
        vm.prank(deployer);
        vm.expectRevert(CREATE3.DeploymentFailed.selector);
        elysiumFactory.deployElysium(keccak256("bad-cfg"), badCreation);
        assertFalse(_isElysiumDeployment(elysiumFactory, actualPredicted));

        // _initCoreLink works for separate-address core accounts and rejects address(this) without a factory
        SampleUupsProtocolV1 separate = new SampleUupsProtocolV1();
        vm.expectRevert(ElysiumCoreLinked.CoreLinkZeroAddress.selector);
        separate.initializeSeparate(owner, 1, address(separate));
        separate.initializeSeparate(owner, 1, address(0xC0DE));
        assertEq(separate.coreAccount(), address(0xC0DE));
    }

    function test_elysiumCoreLinked_rejectsNonFactoryDeploymentAndAutoDeploys() public {
        SampleUupsProtocolV1 v1Impl = new SampleUupsProtocolV1();
        ICoreAccount.InitConfig memory cfg = _defaultConfig();
        bytes32 autoSalt = keccak256("auto-same-addr");

        // _deployCoreAccountAtSameAddress reads (deployer, userSalt) straight from the factory
        bytes memory initAuto = abi.encodeCall(SampleUupsProtocolV1.initialize, (owner, address(elysiumFactory), cfg));
        bytes memory autoCreation =
            abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(v1Impl), initAuto));
        vm.prank(deployer);
        address autoProxy = elysiumFactory.deployElysium(autoSalt, autoCreation);
        assertEq(SampleUupsProtocolV1(payable(autoProxy)).coreAccount(), autoProxy);
        assertEq(arbSys.lastDestination(), address(elysiumFactory));
        assertEq(arbSys.lastData(), abi.encodeCall(ICoreAccountFactory.deployFromElysium, (deployer, autoSalt, cfg)));

        // Direct contract NOT deployed via factory cannot call same-address helpers
        SampleUupsProtocolV1 directContract = new SampleUupsProtocolV1();
        vm.expectRevert(
            abi.encodeWithSelector(
                ElysiumCoreLinked.NotFactoryDeployment.selector, address(directContract), address(elysiumFactory)
            )
        );
        directContract.initializeInstant(owner, address(elysiumFactory), 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                ElysiumCoreLinked.NotFactoryDeployment.selector, address(directContract), address(elysiumFactory)
            )
        );
        directContract.initialize(owner, address(elysiumFactory), cfg);

        // Even a genuine OZ ERC1967Proxy is rejected if not created by ElysiumAccountFactory
        ERC1967Proxy foreignProxy = new ERC1967Proxy(address(v1Impl), abi.encodeCall(SampleUupsProtocolV1.version, ()));
        assertFalse(_isElysiumDeployment(elysiumFactory, address(foreignProxy)));
        vm.expectRevert(
            abi.encodeWithSelector(
                ElysiumCoreLinked.NotFactoryDeployment.selector, address(foreignProxy), address(elysiumFactory)
            )
        );
        SampleUupsProtocolV1(payable(address(foreignProxy))).initializeInstant(owner, address(elysiumFactory), 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ElysiumCoreLinked.NotFactoryDeployment.selector, address(foreignProxy), address(elysiumFactory)
            )
        );
        SampleUupsProtocolV1(payable(address(foreignProxy))).initialize(owner, address(elysiumFactory), cfg);
    }

    function test_knownAgentVerification_andRevocation() public {
        SampleUupsProtocolV1 proto = _deployInstantProtocol(keccak256("revoke-test"));
        uint256 pk1 = 0xA11CE;
        uint256 pk2 = 0xB0B;
        address agent1 = vm.addr(pk1);
        address agent2 = vm.addr(pk2);

        // Rotate twice: both agent1 and agent2 become known agents
        vm.startPrank(proto.aliasedCoreAccount());
        proto.onAgentRotated(1, 10, agent1);
        proto.onAgentRotated(1, 20, agent2);
        vm.stopPrank();
        assertTrue(proto.isKnownAgent(agent1));
        assertTrue(proto.isKnownAgent(agent2));

        // Signed verdict from older agent1 verifies cleanly against knownAgents
        bytes32 intentId = keccak256("order-1");
        bytes32 d = VerdictLib.digest(block.chainid, address(proto), intentId, VerdictLib.STATUS_ACCEPTED, 100, 0);
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(pk1, d);
        bytes memory sig1 = abi.encodePacked(r1, s1, v1);
        assertEq(proto.verifyScalarVerdict(intentId, VerdictLib.STATUS_ACCEPTED, 100, 0, sig1), agent1);

        // Revoking agent1 removes it from knownAgents and rejects its signatures
        vm.prank(owner);
        proto.revokeAgent(agent1);
        assertFalse(proto.isKnownAgent(agent1));
        assertTrue(proto.isKnownAgent(agent2));
        assertEq(proto.currentAgent(), agent2);

        vm.expectRevert(abi.encodeWithSelector(ElysiumCoreLinked.UnknownAgent.selector, agent1));
        proto.verifyScalarVerdict(intentId, VerdictLib.STATUS_ACCEPTED, 100, 0, sig1);

        // A delayed/stale retryable for r=10 cannot resurrect revoked agent1
        vm.prank(proto.aliasedCoreAccount());
        proto.onAgentRotated(1, 10, agent1);
        assertFalse(proto.isKnownAgent(agent1));

        // agent2's signatures still verify
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(pk2, d);
        bytes memory sig2 = abi.encodePacked(r2, s2, v2);
        assertEq(proto.verifyScalarVerdict(intentId, VerdictLib.STATUS_ACCEPTED, 100, 0, sig2), agent2);

        // Manual _addKnownAgent works and rejects address(0)
        vm.startPrank(owner);
        vm.expectRevert(ElysiumCoreLinked.CoreLinkZeroAddress.selector);
        proto.addKnownAgent(address(0));
        proto.addKnownAgent(address(0xCAFE));
        assertTrue(proto.isKnownAgent(address(0xCAFE)));
        vm.stopPrank();
    }

    function _sampleFill(uint16 seq, bytes32 placedBy) private pure returns (bytes memory) {
        bytes memory head = abi.encodePacked(uint8(0), seq, uint8(0), uint32(seq), uint64(10), uint64(20), uint64(30));
        bytes memory tail = abi.encodePacked(
            uint64(40), uint64(40), uint64(40), uint128(1200), uint64(1_700_000_000), uint64(101), placedBy
        );
        return abi.encodePacked(head, tail);
    }

    function _signDigest(uint256 pk, bytes32 d) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        return abi.encodePacked(r, s, v);
    }

    function test_emitTimeIntentAgent_andPlacedByFillAcrossRotation() public {
        SampleUupsProtocolV1 proto = _deployInstantProtocol(keccak256("emit-agent-test"));
        uint256 pk1 = 0xA11CE;
        uint256 pk2 = 0xB0B;
        address agent1 = vm.addr(pk1);
        address agent2 = vm.addr(pk2);

        // Recording before any agent is synced reverts CurrentAgentNotSet
        bytes32 placeId = keccak256("place-1");
        vm.expectRevert(ElysiumCoreLinked.CurrentAgentNotSet.selector);
        proto.recordIntent(placeId);

        // Sync agent1 and record placeId at emit
        vm.prank(proto.aliasedCoreAccount());
        proto.onAgentRotated(1, 10, agent1);
        assertEq(proto.currentAgent(), agent1);
        assertEq(proto.recordIntent(placeId), agent1);
        assertEq(proto.intentAgent(placeId), agent1);

        // Rotate to agent2 and record modifyId at emit
        vm.prank(proto.aliasedCoreAccount());
        proto.onAgentRotated(1, 20, agent2);
        assertEq(proto.currentAgent(), agent2);
        bytes32 modifyId = keccak256("modify-1");
        assertEq(proto.recordIntent(modifyId), agent2);
        assertEq(proto.intentAgent(modifyId), agent2);

        // Place verdict binds strictly to agent1 (agent2 is rejected even though known)
        {
            bytes32 dPlace =
                VerdictLib.digest(block.chainid, address(proto), placeId, VerdictLib.STATUS_ACCEPTED, 100, 0);
            assertEq(
                proto.verifyIntentVerdict(placeId, VerdictLib.STATUS_ACCEPTED, 100, 0, _signDigest(pk1, dPlace)), agent1
            );
            vm.expectRevert(
                abi.encodeWithSelector(ElysiumCoreLinked.WrongIntentAgent.selector, placeId, agent2, agent1)
            );
            proto.verifyIntentVerdict(placeId, VerdictLib.STATUS_ACCEPTED, 100, 0, _signDigest(pk2, dPlace));
        }

        // Unrecorded intent is rejected
        {
            bytes32 unknownId = keccak256("never-emitted");
            bytes32 dUnk =
                VerdictLib.digest(block.chainid, address(proto), unknownId, VerdictLib.STATUS_ACCEPTED, 100, 0);
            vm.expectRevert(abi.encodeWithSelector(ElysiumCoreLinked.UnknownAgent.selector, agent2));
            proto.verifyIntentVerdict(unknownId, VerdictLib.STATUS_ACCEPTED, 100, 0, _signDigest(pk2, dUnk));
        }

        // Fill with placedBy == placeId verifies under agent1; fill with placedBy == modifyId verifies under agent2
        {
            bytes memory fillByPlace = _sampleFill(1, placeId);
            bytes32 dFp = VerdictLib.fillDigest(block.chainid, address(proto), placeId, fillByPlace);
            (address signerP, bytes32 pbP) = proto.verifyFillByPlacedBy(placeId, fillByPlace, _signDigest(pk1, dFp));
            assertEq(signerP, agent1);
            assertEq(pbP, placeId);

            vm.expectRevert(abi.encodeWithSelector(VerdictLib.WrongSigner.selector, agent2));
            proto.verifyFillByPlacedBy(placeId, fillByPlace, _signDigest(pk2, dFp));

            // Revoking agent1 blocks even placeId's old fills
            vm.prank(owner);
            proto.revokeAgent(agent1);
            vm.expectRevert(VerdictLib.AgentNotSet.selector);
            proto.verifyFillByPlacedBy(placeId, fillByPlace, _signDigest(pk1, dFp));
        }

        {
            bytes memory fillByMod = _sampleFill(2, modifyId);
            bytes32 dFm = VerdictLib.fillDigest(block.chainid, address(proto), placeId, fillByMod);
            (address signerM, bytes32 pbM) = proto.verifyFillByPlacedBy(placeId, fillByMod, _signDigest(pk2, dFm));
            assertEq(signerM, agent2);
            assertEq(pbM, modifyId);

            vm.expectRevert(abi.encodeWithSelector(VerdictLib.WrongSigner.selector, agent1));
            proto.verifyFillByPlacedBy(placeId, fillByMod, _signDigest(pk1, dFm));
        }

        // Revoking currentAgent clears currentAgent
        vm.prank(owner);
        proto.revokeAgent(agent2);
        assertEq(proto.currentAgent(), address(0));
    }

    function test_factoryEdgeCases_andRevertPaths() public {
        vm.expectRevert(abi.encodeWithSelector(ICoreAccountFactory.InvalidImplementation.selector, address(0)));
        new CoreAccountFactory(address(0));

        // Empty creationCode leaves no runtime code: CREATE3.DeploymentFailed
        vm.prank(deployer);
        vm.expectRevert(CREATE3.DeploymentFailed.selector);
        elysiumFactory.deployElysium(keccak256("empty"), "");

        // Creation code that returns empty runtime bytecode (STOP) reverts CREATE3.DeploymentFailed
        vm.prank(deployer);
        vm.expectRevert(CREATE3.DeploymentFailed.selector);
        elysiumFactory.deployElysium(keccak256("empty-runtime"), hex"00");

        // Reusing a salt reverts CREATE3.DeploymentFailed on both factories (and keeps the original record)
        bytes32 dupSalt = keccak256("dup");
        vm.prank(deployer);
        address firstEl = elysiumFactory.deployElysium(dupSalt, type(SampleUupsProtocolV1).creationCode);
        vm.prank(deployer);
        vm.expectRevert(CREATE3.DeploymentFailed.selector);
        elysiumFactory.deployElysium(dupSalt, type(SampleUupsProtocolV1).creationCode);
        (address recorded,) = elysiumFactory.elysiumDeployment(firstEl);
        assertEq(recorded, deployer);

        address firstCore = address(_deployDirectAccount(dupSalt, _defaultConfig()));
        assertEq(firstCore, coreFactory.computeAddress(deployer, dupSalt));
        vm.prank(deployer);
        vm.expectRevert(CREATE3.DeploymentFailed.selector);
        coreFactory.deployCoreAccount(dupSalt, _defaultConfig());

        // Outbox-only entrypoint: a caller other than the chain's canonical Bridge -> Unauthorized,
        // and off HyperEVM -> HyperCoreBridge.UnsupportedChain
        ICoreAccount.InitConfig memory cfg = _defaultConfig();
        vm.prank(stranger);
        vm.expectRevert(ICoreAccountFactory.Unauthorized.selector);
        coreFactory.deployFromElysium(deployer, keccak256("x"), cfg);
        vm.chainId(998);
        vm.prank(stranger);
        vm.expectRevert(ICoreAccountFactory.Unauthorized.selector);
        coreFactory.deployFromElysium(deployer, keccak256("x"), cfg);
        vm.chainId(31337);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.UnsupportedChain.selector, 31337));
        coreFactory.deployFromElysium(deployer, keccak256("x"), cfg);
    }

    function _isElysiumDeployment(ElysiumAccountFactory f, address account) internal view returns (bool) {
        (address d,) = f.elysiumDeployment(account);
        return d != address(0);
    }

    function _deployInstantProtocol(
        bytes32 salt
    ) internal returns (SampleUupsProtocolV1) {
        SampleUupsProtocolV1 v1Impl = new SampleUupsProtocolV1();
        bytes memory initInstant =
            abi.encodeCall(SampleUupsProtocolV1.initializeInstant, (owner, address(elysiumFactory), 1));
        bytes memory creationCode =
            abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(address(v1Impl), initInstant));
        vm.prank(deployer);
        return SampleUupsProtocolV1(payable(elysiumFactory.deployElysium(salt, creationCode)));
    }

    function testFuzz_applyL1ToL2Alias_andRotationIdempotency(uint32 ep1, uint32 r1, uint32 ep2, uint32 r2) public {
        SampleUupsProtocolV1 proto = _deployInstantProtocol(keccak256("fuzz-rot"));
        {
            uint160 expectedAlias;
            unchecked {
                expectedAlias = uint160(address(proto)) + uint160(0x1111000000000000000000000000000000001111);
            }
            assertEq(proto.aliasedCoreAccount(), address(expectedAlias));
        }

        // Bound epochs/r to non-zero realistic values and verify onAgentRotated never reverts on any ordering
        ep1 = uint32(bound(ep1, 1, 100));
        ep2 = uint32(bound(ep2, 1, 100));
        r1 = uint32(bound(r1, 1, type(uint32).max - 1));
        r2 = uint32(bound(r2, 1, type(uint32).max - 1));

        vm.startPrank(proto.aliasedCoreAccount());
        proto.onAgentRotated(ep1, r1, address(0xA1));
        proto.onAgentRotated(ep2, r2, address(0xA2));
        vm.stopPrank();

        _assertRotationOutcome(proto, ep1, r1, ep2, r2);
    }

    function _assertRotationOutcome(
        SampleUupsProtocolV1 proto,
        uint32 ep1,
        uint32 r1,
        uint32 ep2,
        uint32 r2
    ) internal view {
        address core = proto.coreAccount();
        // The first ticket always lands on the deployment link (1, 0). The second lands only if it is not an older
        // epoch AND its index is strictly higher: anything else would link a pair the core account never approved.
        bool second = ep2 >= ep1 && r2 > r1;
        (uint32 finalEp, uint32 finalR, address finalCore) = EL1Write.linkOf(address(proto));
        assertEq(finalEp, second ? ep2 : ep1);
        assertEq(finalR, second ? r2 : r1);
        assertEq(finalCore, core);

        assertTrue(proto.isKnownAgent(address(0xA1)));
        assertEq(proto.isKnownAgent(address(0xA2)), second);
    }

    // --------------------------------------------------------- 7. Rotation sync carries the approved agent (#2, #5)

    /// After `updateShardParent` with no new rotation, a sync ships the epoch the agent was approved under and that
    /// agent, never `(newEpoch, oldR)`, whose agent (derived from the new parent key) nobody approved.
    function test_syncAfterEpochBump_shipsTheApprovedTriple() public {
        CoreAccount acct = _deployDirectAccount(keccak256("sync-epoch"), _defaultConfig());
        userExists.setExists(address(acct), true);
        vm.roll(100);
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        (address approved, uint32 r,) = acct.rotateAndSync{value: 0.01 ether}(0.001 ether, 100_000, 1 gwei);

        vm.prank(owner);
        acct.updateShardParent(2, PARENT_X_2, PARENT_Y_ODD_2);
        assertTrue(acct.agentFor(r) != approved, "the new parent key derives another, unapproved agent at r");
        assertEq(acct.accountState().lastAgent, approved);
        assertEq(acct.accountState().epoch, 2);

        vm.deal(owner, 1 ether);
        vm.prank(owner);
        acct.syncRotationToElysium{value: 0.01 ether}(0.001 ether, 100_000, 1 gwei);
        assertEq(
            inbox.lastData(), abi.encodeWithSignature("onAgentRotated(uint32,uint32,address)", uint32(1), r, approved)
        );

        // The first rotation under the new epoch ships the new epoch with its own agent.
        vm.roll(block.number + 1);
        vm.prank(owner);
        (address a2, uint32 r2,) = acct.rotateAndSync{value: 0.01 ether}(0.001 ether, 100_000, 1 gwei);
        assertEq(a2, acct.agentFor(r2));
        assertEq(inbox.lastData(), abi.encodeWithSignature("onAgentRotated(uint32,uint32,address)", uint32(2), r2, a2));
    }

    /// The HyperEVM ticket and the Elysium receiver agree on the ABI: the ticket's exact calldata, delivered from the
    /// core account's alias, moves the link and names the approved agent as that link's signer.
    function test_rotationTicketCalldata_landsOnElysiumReceiver() public {
        CoreAccount acct = _deployDirectAccount(keccak256("ticket-abi"), _defaultConfig());
        userExists.setExists(address(acct), true);
        vm.roll(100);
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        (address a1, uint32 r1,) = acct.rotateAndSync{value: 0.01 ether}(0.001 ether, 100_000, 1 gwei);
        bytes memory ticket = inbox.lastData();

        SampleUupsProtocolV1 proto = _deployInstantProtocol(keccak256("ticket-proto"));
        vm.prank(proto.aliasedCoreAccount());
        (bool ok,) = address(proto).call(ticket);
        assertTrue(ok, "ticket calldata must match ElysiumCoreLinked.onAgentRotated");

        (uint32 ep, uint32 hr, address linkedCore) = EL1Write.linkOf(address(proto));
        assertEq(ep, 1);
        assertEq(hr, r1);
        assertEq(linkedCore, address(proto));
        assertTrue(proto.isKnownAgent(a1));
        assertEq(proto.lastSyncedAgent(), a1);
    }

    /// A link moved to another core by hand is moved back to the core account that approved the agent (a change of
    /// core at a strictly higher index), instead of advancing `highestR` on a core that never approved it.
    function test_onAgentRotated_relinksToTheApprovingCore() public {
        SampleUupsProtocolV1 proto = _deployInstantProtocol(keccak256("relink-proto"));
        address core = proto.coreAccount();

        vm.prank(address(proto));
        EL1Write.setLink(1, 100, address(0xD00D)); // manual relink elsewhere

        vm.startPrank(proto.aliasedCoreAccount());
        proto.onAgentRotated(1, 120, address(0xA120)); // 120 > 100: re-link to the approving `core` at 120
        (uint32 ep, uint32 hr, address linkedCore) = EL1Write.linkOf(address(proto));
        assertEq(ep, 1);
        assertEq(hr, 120);
        assertEq(linkedCore, core);

        proto.onAgentRotated(1, 110, address(0xA110)); // stale: below the current index
        (, hr,) = EL1Write.linkOf(address(proto));
        assertEq(hr, 120);
        vm.stopPrank();
    }
}
