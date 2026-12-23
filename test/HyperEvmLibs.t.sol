// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {EL1Read} from "../src/libraries/EL1Read.sol";
import {AgentDerivation} from "../src/libraries/hyperevm/AgentDerivation.sol";
import {HyperCoreBridge} from "../src/libraries/hyperevm/HyperCoreBridge.sol";
import {L1Read} from "../src/libraries/hyperevm/L1Read.sol";
import {ICoreWriter, L1Write} from "../src/libraries/hyperevm/L1Write.sol";

// --------------------------------------------------------- mocks for Phase 1 tests

contract MockCoreWriterRecorder is ICoreWriter {
    bytes[] public actions;
    address[] public senders;

    function sendRawAction(
        bytes calldata data
    ) external override {
        actions.push(data);
        senders.push(msg.sender);
    }

    function count() external view returns (uint256) {
        return actions.length;
    }

    function lastAction() external view returns (bytes memory) {
        return actions[actions.length - 1];
    }
}

contract MockPrecompile {
    bytes public response;
    bool public shouldRevert;

    function setResponse(
        bytes calldata data
    ) external {
        response = data;
        shouldRevert = false;
    }

    function setRevert(
        bool flag
    ) external {
        shouldRevert = flag;
    }

    fallback() external {
        if (shouldRevert) revert("precompile failed");
        bytes memory r = response;
        assembly {
            return(add(r, 32), mload(r))
        }
    }
}

contract MockErc20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    bool public requireZeroApprove;

    constructor(
        bool requireZeroApprove_
    ) {
        requireZeroApprove = requireZeroApprove_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (requireZeroApprove && amount != 0 && allowance[msg.sender][spender] != 0) {
            return false;
        }
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(allowance[from][msg.sender] >= amount, "allowance");
        require(balanceOf[from] >= amount, "insufficient");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockDepositWallet {
    address public underlying;
    uint64 public tickerIndex;
    address public hyperCoreDeployer;

    address public lastCaller;
    address public lastRecipient;
    uint256 public lastAmount;
    uint32 public lastDex;
    bool public usedDepositFor;

    constructor(address underlying_, uint64 tickerIndex_) {
        underlying = underlying_;
        tickerIndex = tickerIndex_;
        hyperCoreDeployer = address(0xD00D);
    }

    function getHyperCoreDeployer() external view returns (address) {
        return hyperCoreDeployer;
    }

    function deposit(uint256 amount, uint32 destinationDex) external {
        MockErc20(underlying).transferFrom(msg.sender, address(this), amount);
        lastCaller = msg.sender;
        lastRecipient = msg.sender;
        lastAmount = amount;
        lastDex = destinationDex;
        usedDepositFor = false;
    }

    function depositFor(address recipient, uint256 amount, uint32 destinationDex) external {
        MockErc20(underlying).transferFrom(msg.sender, address(this), amount);
        lastCaller = msg.sender;
        lastRecipient = recipient;
        lastAmount = amount;
        lastDex = destinationDex;
        usedDepositFor = true;
    }
}

contract MockDepositFactory {
    mapping(bytes32 => address) internal _wallets;

    function registerWallet(
        address underlying,
        uint64 tickerIndex,
        address hyperCoreDeployer,
        address wallet
    ) external {
        _wallets[keccak256(abi.encode(underlying, tickerIndex, hyperCoreDeployer))] = wallet;
    }

    function walletFor(
        address underlying,
        uint64 tickerIndex,
        address hyperCoreDeployer
    ) external view returns (address) {
        return _wallets[keccak256(abi.encode(underlying, tickerIndex, hyperCoreDeployer))];
    }
}

contract MockInbox {
    uint256 public nextTicketId = 1;
    address public lastTo;
    uint256 public lastL2CallValue;
    uint256 public lastMaxSubmissionCost;
    address public lastExcessFeeRefund;
    address public lastCallValueRefund;
    uint256 public lastGasLimit;
    uint256 public lastMaxFeePerGas;
    bytes public lastData;
    uint256 public lastMsgValue;

    function unsafeCreateRetryableTicket(
        address to,
        uint256 l2CallValue,
        uint256 maxSubmissionCost,
        address excessFeeRefundAddress,
        address callValueRefundAddress,
        uint256 gasLimit,
        uint256 maxFeePerGas,
        bytes calldata data
    ) external payable returns (uint256) {
        lastTo = to;
        lastL2CallValue = l2CallValue;
        lastMaxSubmissionCost = maxSubmissionCost;
        lastExcessFeeRefund = excessFeeRefundAddress;
        lastCallValueRefund = callValueRefundAddress;
        lastGasLimit = gasLimit;
        lastMaxFeePerGas = maxFeePerGas;
        lastData = data;
        lastMsgValue = msg.value;
        return nextTicketId++;
    }
}

contract MockL1GatewayRouter {
    mapping(address => address) public gateways;
    address public lastToken;
    address public lastRefundTo;
    address public lastTo;
    uint256 public lastAmount;
    uint256 public lastMaxGas;
    uint256 public lastGasPriceBid;
    bytes public lastData;
    uint256 public lastMsgValue;

    function setGateway(address token, address gateway) external {
        gateways[token] = gateway;
    }

    function getGateway(
        address l1Token
    ) external view returns (address) {
        return gateways[l1Token];
    }

    function outboundTransferCustomRefund(
        address _token,
        address _refundTo,
        address _to,
        uint256 _amount,
        uint256 _maxGas,
        uint256 _gasPriceBid,
        bytes calldata _data
    ) external payable returns (bytes memory) {
        lastToken = _token;
        lastRefundTo = _refundTo;
        lastTo = _to;
        lastAmount = _amount;
        lastMaxGas = _maxGas;
        lastGasPriceBid = _gasPriceBid;
        lastData = _data;
        lastMsgValue = msg.value;
        return abi.encode(uint256(42));
    }
}

/// @dev Harness exposing internal library calls so we can test revert selectors cleanly.
contract HyperEvmLibsHarness {
    receive() external payable {}

    function callSendAddApiWallet(address wallet, string memory name) external {
        L1Write.sendAddApiWallet(wallet, name);
    }

    function callBridgeTokenToCore(
        address token,
        uint64 coreToken,
        address recipient,
        uint256 evmAmount,
        uint32 destinationDex
    ) external {
        HyperCoreBridge.bridgeTokenToCore(token, coreToken, recipient, evmAmount, destinationDex, false, true);
    }

    function callBridgeFromCore(uint64 coreToken, uint64 coreWei, uint32 sourceDex) external {
        HyperCoreBridge.bridgeFromCore(coreToken, coreWei, sourceDex);
    }

    function callBridgeHypeToElysium(
        address recipient,
        uint256 amount,
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external returns (uint256) {
        return HyperCoreBridge.bridgeHypeToElysium(recipient, amount, maxSubmissionCost, gasLimit, maxFeePerGas);
    }

    function callBridgeErc20ToElysium(
        address token,
        address recipient,
        address refundTo,
        uint256 amount,
        uint256 maxSubmissionCost,
        uint256 gasLimit,
        uint256 maxFeePerGas
    ) external returns (bytes memory) {
        return HyperCoreBridge.bridgeErc20ToElysium(
            token, recipient, refundTo, amount, maxSubmissionCost, gasLimit, maxFeePerGas
        );
    }

    function callBridgeTokenToCoreFloored(
        address token,
        uint64 coreToken,
        address recipient,
        uint256 evmAmount,
        uint32 destinationDex
    ) external returns (uint256) {
        return HyperCoreBridge.bridgeTokenToCore(token, coreToken, recipient, evmAmount, destinationDex, true, true);
    }

    function callConfigForChain() external view returns (HyperCoreBridge.Config memory) {
        return HyperCoreBridge.configForChain();
    }

    function callSystemAddress(uint64 coreToken, uint64 hypeCoreToken) external pure returns (address) {
        return HyperCoreBridge.systemAddress(coreToken, hypeCoreToken);
    }

    function callDeriveAgent(
        bytes32 parentX,
        bool parentYOdd,
        uint256 elysiumChainId,
        uint16 shard,
        address elysiumAccount,
        address coreAccount,
        uint32 r,
        uint8 model
    ) external pure returns (address) {
        return AgentDerivation.deriveAgent(
            parentX, parentYOdd, elysiumChainId, shard, elysiumAccount, coreAccount, r, model
        );
    }
}

// --------------------------------------------------------- tests

contract HyperEvmLibsTest is Test {
    MockCoreWriterRecorder internal coreWriter;
    MockPrecompile internal tokenInfoPrecompile;
    MockPrecompile internal coreUserExistsPrecompile;
    HyperEvmLibsHarness internal harness;

    MockErc20 internal usdc;
    MockDepositWallet internal circleWallet;
    MockDepositFactory internal depositFactory;
    MockInbox internal inbox;
    MockL1GatewayRouter internal router;
    address internal standardGateway = address(0x57A0);
    address internal reverseGateway = address(0x9E7E);

    function setUp() public {
        // Install mock CoreWriter at 0x3333...3333
        MockCoreWriterRecorder recorderImpl = new MockCoreWriterRecorder();
        vm.etch(L1Write.CORE_WRITER, address(recorderImpl).code);
        coreWriter = MockCoreWriterRecorder(L1Write.CORE_WRITER);

        // Install mock L1Read precompiles
        MockPrecompile pImpl = new MockPrecompile();
        vm.etch(EL1Read.TOKEN_INFO, address(pImpl).code);
        vm.etch(EL1Read.CORE_USER_EXISTS, address(pImpl).code);
        tokenInfoPrecompile = MockPrecompile(EL1Read.TOKEN_INFO);
        coreUserExistsPrecompile = MockPrecompile(EL1Read.CORE_USER_EXISTS);

        harness = new HyperEvmLibsHarness();

        // HyperCoreBridge reads its addresses from `configForChain()`: run as HyperEVM mainnet with the mocks
        // deployed at the real addresses.
        vm.chainId(999);
        HyperCoreBridge.Config memory cfg = HyperCoreBridge.configForChain();
        // USDC requires a zero-reset approve (tests forceApprove!)
        deployCodeTo("HyperEvmLibs.t.sol:MockErc20", abi.encode(true), cfg.usdc);
        deployCodeTo("HyperEvmLibs.t.sol:MockDepositWallet", abi.encode(cfg.usdc, uint64(0)), cfg.circleDepositWallet);
        deployCodeTo("HyperEvmLibs.t.sol:MockDepositFactory", cfg.depositFactory);
        deployCodeTo("HyperEvmLibs.t.sol:MockInbox", cfg.inbox);
        deployCodeTo("HyperEvmLibs.t.sol:MockL1GatewayRouter", cfg.l1GatewayRouter);
        usdc = MockErc20(cfg.usdc);
        circleWallet = MockDepositWallet(cfg.circleDepositWallet);
        depositFactory = MockDepositFactory(cfg.depositFactory);
        inbox = MockInbox(payable(cfg.inbox));
        router = MockL1GatewayRouter(cfg.l1GatewayRouter);
        reverseGateway = cfg.l1ReverseGateway;
    }

    // --------------------------------------------------------- 1. AgentDerivation vectors

    function test_agentDerivation_shardAssignmentVectors() public pure {
        assertEq(AgentDerivation.shardFor(0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa), 24);
        assertEq(AgentDerivation.shardFor(0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB), 29);
        assertEq(AgentDerivation.shardFor(address(0)), 9);
        assertEq(AgentDerivation.shardFor(0xFFfFfFffFFfffFFfFFfFFFFFffFFFffffFfFFFfF), 4);
    }

    function test_agentDerivation_derivationVectors() public pure {
        bytes32 p0X = 0x37b0bb7a8288d38ed49a524b5dc98cff3eb5ca824c9f9dc0dfdb3d9cd600f299;
        bool p0Odd = false; // 0x02 prefix
        bytes32 p1X = 0xa70d1ef368ad99e90d509496e9888ee7404e4f4d360376bf521d769cf0c4de46;
        bool p1Odd = true; // 0x03 prefix
        bytes32 p2X = 0x38f04e283c453f6c5c28f5291f12540ae5e27c2fd1a863f2596d8fbd99d24fde;
        bool p2Odd = true; // 0x03 prefix

        address el1 = 0x1111111111111111111111111111111111111111;
        address el2 = 0x2222222222222222222222222222222222222222;
        address coreA = 0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa;
        address coreB = 0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB;

        // model A, r=0
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99901, 0, el1, coreA, 0, 0),
            0xB062A4902de4929519E3Af458bA53F87E9eBc5BE
        );
        // model A, r=1
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99901, 0, el1, coreA, 1, 0),
            0x2e3a9DAd35A8B0a8Dc353A767be37ab765091eB3
        );
        // model A, r=max
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99901, 0, el1, coreA, type(uint32).max, 0),
            0x845F5ea49a9Fd96E01Dd5639a5128d5BF4663ea5
        );
        // different elysium account
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99901, 0, el2, coreA, 0, 0),
            0x431b40E804D0Dc56E9034A40fe679B9925EC9C09
        );
        // different core account
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99901, 0, el1, coreB, 0, 0),
            0xBD879FAf1c02B5d35371EcC04aa4134f69B670CF
        );
        // model B
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99901, 0, el1, coreA, 0, 1),
            0x79C9f4828ea306C0f0F4ddEB210d4A5AbCAC08F1
        );
        // testnet chain id 99801
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99801, 0, el1, coreA, 0, 0),
            0x5eF717188574F41a43F91d1fa3579529402c6868
        );
        // shard 1 parent
        assertEq(
            AgentDerivation.deriveAgent(p1X, p1Odd, 99901, 1, el1, coreA, 0, 0),
            0xF68879801e200Ae42759834885302ff2febC8FBb
        );
        // shard 2 parent
        assertEq(
            AgentDerivation.deriveAgent(p2X, p2Odd, 99901, 2, el1, coreA, 0, 0),
            0xdFb15cb86D58285624DBb498fC2070051D9bB2ed
        );
        // zero addresses
        assertEq(
            AgentDerivation.deriveAgent(p0X, p0Odd, 99901, 0, address(0), address(0), 0, 0),
            0xa2a575e0e22197C00F4B6D65b890119066Aa1CE4
        );
    }

    function test_agentDerivation_revertsOnInvalidParentX() public {
        vm.expectRevert(AgentDerivation.ParentXOutOfRange.selector);
        harness.callDeriveAgent(bytes32(0), false, 99901, 0, address(1), address(2), 0, 0);

        vm.expectRevert(AgentDerivation.ParentXOutOfRange.selector);
        harness.callDeriveAgent(bytes32(AgentDerivation.N), false, 99901, 0, address(1), address(2), 0, 0);
    }

    // --------------------------------------------------------- 2. L1Write encoding parity

    function test_l1Write_typedSendersEncodeSpec() public {
        // Spot send (action 6)
        L1Write.sendSpot(address(0xCAFE), 150, 500e8);
        assertEq(
            coreWriter.lastAction(),
            abi.encodePacked(uint8(1), uint24(6), abi.encode(address(0xCAFE), uint64(150), uint64(500e8)))
        );

        // Add API wallet (action 9)
        L1Write.sendAddApiWallet(address(0xA6E0), "cw-a");
        assertEq(
            coreWriter.lastAction(), abi.encodePacked(uint8(1), uint24(9), abi.encode(address(0xA6E0), string("cw-a")))
        );

        // Send asset (action 13)
        L1Write.sendAsset(address(0xD357), address(0), 0, L1Write.SPOT_DEX, 0, 250e8);
        assertEq(
            coreWriter.lastAction(),
            abi.encodePacked(
                uint8(1),
                uint24(13),
                abi.encode(address(0xD357), address(0), uint32(0), L1Write.SPOT_DEX, uint64(0), uint64(250e8))
            )
        );
    }

    function test_l1Write_rejectsEmptyApiWalletName() public {
        vm.expectRevert(L1Write.EmptyApiWalletName.selector);
        harness.callSendAddApiWallet(address(0x1234), "");
    }

    // --------------------------------------------------------- 3. L1Read precompiles

    function test_l1Read_readsAndFailsClosed() public {
        coreUserExistsPrecompile.setResponse(abi.encode(true));
        assertTrue(L1Read.coreUserExists(address(0x1234)));

        coreUserExistsPrecompile.setRevert(true);
        vm.expectRevert(abi.encodeWithSelector(L1Read.PrecompileCallFailed.selector, EL1Read.CORE_USER_EXISTS));
        this.readCoreUserExists(address(0x1234));
    }

    function readCoreUserExists(
        address u
    ) external view returns (bool) {
        return L1Read.coreUserExists(u);
    }

    function readTokenEvmLink(
        uint32 token
    ) external view returns (address, int8) {
        return L1Read.tokenEvmLink(token);
    }

    function test_l1Read_tokenEvmLink_matchesTokenInfoAndRejectsMalformed() public {
        uint64[] memory spots = new uint64[](2);
        spots[0] = 107;
        spots[1] = 205;

        // Positive extra decimals
        tokenInfoPrecompile.setResponse(
            abi.encode(
                EL1Read.TokenInfo({
                    name: "LONG_TOKEN_NAME",
                    spots: spots,
                    deployerTradingFeeShare: 50,
                    deployer: address(0x1111),
                    evmContract: address(0xCAFE),
                    szDecimals: 2,
                    weiDecimals: 8,
                    evmExtraWeiDecimals: 10
                })
            )
        );
        (address evmC, int8 extra) = L1Read.tokenEvmLink(42);
        assertEq(evmC, address(0xCAFE));
        assertEq(extra, 10);

        // Negative extra decimals (-2, sign-extended in ABI word)
        tokenInfoPrecompile.setResponse(
            abi.encode(
                EL1Read.TokenInfo({
                    name: "NEG",
                    spots: new uint64[](0),
                    deployerTradingFeeShare: 0,
                    deployer: address(0),
                    evmContract: address(0xBEEF),
                    szDecimals: 2,
                    weiDecimals: 8,
                    evmExtraWeiDecimals: -2
                })
            )
        );
        (evmC, extra) = L1Read.tokenEvmLink(43);
        assertEq(evmC, address(0xBEEF));
        assertEq(extra, -2);

        // Truncated returndata reverts
        tokenInfoPrecompile.setResponse(hex"00000020");
        vm.expectRevert(abi.encodeWithSelector(L1Read.PrecompileCallFailed.selector, EL1Read.TOKEN_INFO));
        this.readTokenEvmLink(44);
    }

    // --------------------------------------------------------- 4. HyperCoreBridge (all 4 shapes + reverse + Elysium)

    function test_bridge_nativeHypeToCore() public {
        vm.deal(address(harness), 2 ether);
        uint256 sysBefore = HyperCoreBridge.HYPE_SYSTEM_ADDRESS.balance;

        harness.callBridgeTokenToCore(address(0), 150, address(harness), 1.5 ether, L1Write.SPOT_DEX);
        assertEq(HyperCoreBridge.HYPE_SYSTEM_ADDRESS.balance - sysBefore, 1.5 ether);

        // Unaligned dust reverts
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.AmountNotCoreAligned.selector, 1e10 + 1, 1e10));
        harness.callBridgeTokenToCore(address(0), 150, address(harness), 1e10 + 1, L1Write.SPOT_DEX);

        // Third-party recipient reverts for direct HYPE
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreBridge.DirectBridgeRequiresSelfRecipient.selector, address(0xCAFE))
        );
        harness.callBridgeTokenToCore(address(0), 150, address(0xCAFE), 1e10, L1Write.SPOT_DEX);
    }

    function test_bridge_circleUsdcDepositAndDepositFor_withZeroResetApprove() public {
        usdc.mint(address(harness), 1000e6);

        // Pre-seed non-zero allowance to prove forceApprove resets to 0 first on strict ERC-20s
        vm.prank(address(harness));
        usdc.approve(address(circleWallet), 1);

        // Self deposit -> uses deposit()
        harness.callBridgeTokenToCore(address(usdc), 0, address(harness), 250e6, L1Write.PERP_DEX);
        assertFalse(circleWallet.usedDepositFor());
        assertEq(circleWallet.lastRecipient(), address(harness));
        assertEq(circleWallet.lastAmount(), 250e6);
        assertEq(circleWallet.lastDex(), L1Write.PERP_DEX);

        // Third-party deposit -> uses depositFor()
        harness.callBridgeTokenToCore(address(usdc), 0, address(0xCAFE), 100e6, L1Write.SPOT_DEX);
        assertTrue(circleWallet.usedDepositFor());
        assertEq(circleWallet.lastRecipient(), address(0xCAFE));
        assertEq(circleWallet.lastAmount(), 100e6);
        assertEq(circleWallet.lastDex(), L1Write.SPOT_DEX);
    }

    function test_bridge_kinetiqDepositWalletToken() public {
        MockErc20 underlying = new MockErc20(false);
        MockDepositWallet depWallet = new MockDepositWallet(address(underlying), 777);
        depositFactory.registerWallet(address(underlying), 777, depWallet.getHyperCoreDeployer(), address(depWallet));
        underlying.mint(address(harness), 500e18);

        _mockTokenInfo(address(depWallet), 8, 10);

        harness.callBridgeTokenToCore(address(underlying), 777, address(0xCAFE), 100e18, L1Write.SPOT_DEX);
        assertTrue(depWallet.usedDepositFor());
        assertEq(depWallet.lastRecipient(), address(0xCAFE));
        assertEq(depWallet.lastAmount(), 100e18);
        assertEq(underlying.balanceOf(address(depWallet)), 100e18);

        // Floor dust works on DepositWallet tokens too (M-3)
        uint256 bridged = harness.callBridgeTokenToCoreFloored(
            address(underlying), 777, address(harness), 5e18 + 999, L1Write.SPOT_DEX
        );
        assertEq(bridged, 5e18);
        assertFalse(depWallet.usedDepositFor());
        assertEq(depWallet.lastAmount(), 5e18);

        // Pure dust returns 0 without depositing
        uint256 zeroBridged =
            harness.callBridgeTokenToCoreFloored(address(underlying), 777, address(harness), 999, L1Write.SPOT_DEX);
        assertEq(zeroBridged, 0);
    }

    function test_adversarial_c1_evilDepositWalletCannotStealUsdcOrErc20() public {
        // Case 1: Attacker tries to spoof USDC through a malicious HIP-1 token index 999
        MockDepositWallet evilUsdcWallet = new MockDepositWallet(address(usdc), 999);
        usdc.mint(address(harness), 1_000e6);
        _mockTokenInfo(address(evilUsdcWallet), 8, 0);

        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreBridge.TokenMismatch.selector, 999, address(usdc), address(usdc))
        );
        harness.callBridgeTokenToCore(address(usdc), 999, address(harness), 1_000e6, L1Write.SPOT_DEX);
        assertEq(usdc.allowance(address(harness), address(evilUsdcWallet)), 0);

        // Case 2: Attacker creates an unverified EvilDepositWallet for another ERC-20 and links a HIP-1 token to it
        MockErc20 victimToken = new MockErc20(false);
        MockDepositWallet evilWallet = new MockDepositWallet(address(victimToken), 888);
        victimToken.mint(address(harness), 500e18);
        _mockTokenInfo(address(evilWallet), 8, 10);

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreBridge.DepositWalletMismatch.selector, address(evilWallet), address(victimToken), 888
            )
        );
        harness.callBridgeTokenToCore(address(victimToken), 888, address(harness), 500e18, L1Write.SPOT_DEX);
        assertEq(victimToken.allowance(address(harness), address(evilWallet)), 0);
        assertEq(victimToken.balanceOf(address(harness)), 500e18);
    }

    function test_adversarial_c2_coreTokenUint32OverflowBlocked() public {
        MockErc20 hip1 = new MockErc20(false);
        hip1.mint(address(harness), 100e18);
        _mockTokenInfo(address(hip1), 8, 10);

        uint64 badCoreToken = (uint64(1) << 32) | 42;

        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.TokenNotLinked.selector, badCoreToken));
        harness.callBridgeTokenToCore(address(hip1), badCoreToken, address(harness), 10e18, L1Write.SPOT_DEX);

        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.TokenNotLinked.selector, badCoreToken));
        harness.callSystemAddress(badCoreToken, 150);

        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.TokenNotLinked.selector, badCoreToken));
        harness.callBridgeFromCore(badCoreToken, 10e8, L1Write.SPOT_DEX);
    }

    function test_bridge_directHip1Erc20_alignmentAndSystemAddress() public {
        MockErc20 hip1 = new MockErc20(false);
        hip1.mint(address(harness), 1000e18);
        _mockTokenInfo(address(hip1), 8, 10);

        address expectedSys = HyperCoreBridge.systemAddress(42, 150);
        assertEq(expectedSys, address(0x200000000000000000000000000000000000002a));

        harness.callBridgeTokenToCore(address(hip1), 42, address(harness), 5e18, L1Write.SPOT_DEX);
        assertEq(hip1.balanceOf(expectedSys), 5e18);

        // Dust reverts when floorDust == false
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.AmountNotCoreAligned.selector, 5e18 + 7, 1e10));
        harness.callBridgeTokenToCore(address(hip1), 42, address(harness), 5e18 + 7, L1Write.SPOT_DEX);

        // Negative extraWeiDecimals (-2) scales cleanly up to Core wei
        _mockTokenInfo(address(hip1), 8, -2);
        harness.callBridgeTokenToCore(address(hip1), 42, address(harness), 500, L1Write.SPOT_DEX);

        // Out-of-range extraWeiDecimals (-20, int8.min, +31) revert cleanly without arithmetic panic
        _mockTokenInfo(address(hip1), 8, -20);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.ExtraWeiDecimalsOutOfRange.selector, int8(-20)));
        harness.callBridgeTokenToCore(address(hip1), 42, address(harness), 1, L1Write.SPOT_DEX);

        _mockTokenInfo(address(hip1), 8, type(int8).min);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.ExtraWeiDecimalsOutOfRange.selector, type(int8).min));
        harness.callBridgeTokenToCore(address(hip1), 42, address(harness), 1, L1Write.SPOT_DEX);

        // USDC overflow in revert arg does not panic (L-1)
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.AmountExceedsCoreMax.selector, type(uint256).max));
        harness.callBridgeTokenToCore(address(usdc), 0, address(harness), type(uint256).max, L1Write.SPOT_DEX);
    }

    function test_bridge_fromCore_spotAndPerpDex() public {
        // From spot -> Action 6 (spotSend) to system address
        harness.callBridgeFromCore(150, 2e8, L1Write.SPOT_DEX);
        assertEq(
            coreWriter.lastAction(),
            abi.encodePacked(
                uint8(1), uint24(6), abi.encode(HyperCoreBridge.HYPE_SYSTEM_ADDRESS, uint64(150), uint64(2e8))
            )
        );

        // From perp DEX 0 -> Action 13 (sendAsset) to USDC system address
        harness.callBridgeFromCore(0, 100e8, L1Write.PERP_DEX);
        assertEq(
            coreWriter.lastAction(),
            abi.encodePacked(
                uint8(1),
                uint24(13),
                abi.encode(
                    address(0x2000000000000000000000000000000000000000),
                    address(0),
                    uint32(0),
                    L1Write.SPOT_DEX,
                    uint64(0),
                    uint64(100e8)
                )
            )
        );

        vm.expectRevert(HyperCoreBridge.ZeroAmount.selector);
        harness.callBridgeFromCore(0, 0, L1Write.SPOT_DEX);
    }

    function test_bridge_toElysium_hypeAndErc20CanonicalAndMirror() public {
        vm.deal(address(harness), 10 ether);
        address sameAddr = address(harness);
        address eoaRefund = address(0xE0A1);

        // HYPE uses unsafeCreateRetryableTicket so refundTo is not aliased
        uint256 tid = harness.callBridgeHypeToElysium(sameAddr, 2 ether, 0.01 ether, 100_000, 1 gwei);
        assertEq(tid, 1);
        assertEq(inbox.lastTo(), sameAddr);
        assertEq(inbox.lastL2CallValue(), 2 ether);
        assertEq(inbox.lastExcessFeeRefund(), sameAddr);
        assertEq(inbox.lastCallValueRefund(), sameAddr);
        assertEq(inbox.lastMsgValue(), 2 ether + 0.01 ether + 100_000 * 1 gwei);

        // Canonical ERC-20 rejects contract refundTo on L1 to prevent stranded aliased refunds (H-2)
        router.setGateway(address(usdc), standardGateway);
        usdc.mint(address(harness), 500e6);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.RefundToHasCodeOnL1.selector, sameAddr));
        harness.callBridgeErc20ToElysium(address(usdc), sameAddr, sameAddr, 300e6, 0.01 ether, 200_000, 1 gwei);

        // Canonical ERC-20 with EOA refundTo approves gateway
        harness.callBridgeErc20ToElysium(address(usdc), sameAddr, eoaRefund, 300e6, 0.01 ether, 200_000, 1 gwei);
        assertEq(usdc.allowance(address(harness), standardGateway), 300e6);
        assertEq(router.lastToken(), address(usdc));
        assertEq(router.lastTo(), sameAddr);
        assertEq(router.lastRefundTo(), eoaRefund);
        assertEq(router.lastAmount(), 300e6);

        // Mirror ERC-20 skips approval on reverseGateway
        MockErc20 mirror = new MockErc20(false);
        router.setGateway(address(mirror), reverseGateway);
        harness.callBridgeErc20ToElysium(address(mirror), sameAddr, eoaRefund, 50e18, 0.01 ether, 200_000, 1 gwei);
        assertEq(mirror.allowance(address(harness), reverseGateway), 0);
        assertEq(router.lastToken(), address(mirror));
    }

    function test_configForChain_andRemainingL1WriteHelpers() public {
        vm.chainId(999);
        HyperCoreBridge.Config memory mainCfg = harness.callConfigForChain();
        assertEq(mainCfg.elysiumChainId, 99901);
        assertEq(mainCfg.depositFactory, HyperCoreBridge.MAINNET_DEPOSIT_FACTORY);

        vm.chainId(998);
        HyperCoreBridge.Config memory testCfg = harness.callConfigForChain();
        assertEq(testCfg.elysiumChainId, 99801);
        assertEq(testCfg.depositFactory, HyperCoreBridge.TESTNET_DEPOSIT_FACTORY);

        vm.chainId(31337);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBridge.UnsupportedChain.selector, 31337));
        harness.callConfigForChain();
    }

    function testFuzz_tokenEvmLink_matchesTokenInfo(
        address evmContract,
        int8 extraWeiDecimals,
        string calldata name
    ) public {
        uint64[] memory spots = new uint64[](1);
        spots[0] = 107;
        tokenInfoPrecompile.setResponse(
            abi.encode(
                EL1Read.TokenInfo({
                    name: name,
                    spots: spots,
                    deployerTradingFeeShare: 0,
                    deployer: address(0xD00D),
                    evmContract: evmContract,
                    szDecimals: 2,
                    weiDecimals: 8,
                    evmExtraWeiDecimals: extraWeiDecimals
                })
            )
        );
        (address gotEvm, int8 gotExtra) = L1Read.tokenEvmLink(1);
        assertEq(gotEvm, evmContract);
        assertEq(gotExtra, extraWeiDecimals);
    }

    // --------------------------------------------------------- helper

    function _mockTokenInfo(address evmContract, uint8 weiDecimals, int8 extraWeiDecimals) internal {
        uint64[] memory spots = new uint64[](0);
        EL1Read.TokenInfo memory info = EL1Read.TokenInfo({
            name: "TEST",
            spots: spots,
            deployerTradingFeeShare: 0,
            deployer: address(0xD00D),
            evmContract: evmContract,
            szDecimals: 2,
            weiDecimals: weiDecimals,
            evmExtraWeiDecimals: extraWeiDecimals
        });
        tokenInfoPrecompile.setResponse(abi.encode(info));
    }
}
