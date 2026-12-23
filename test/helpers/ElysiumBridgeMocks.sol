// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IBeaconProxyFactory, IL2GatewayRouter, ITokenGateway} from "../../src/interfaces/IArbitrumBridge.sol";
import {ElysiumTokenLib} from "../../src/libraries/ElysiumTokenLib.sol";

// --------------------------------------------------------- Elysium bridge test doubles

contract MockRouter is IL2GatewayRouter {
    address public defaultGateway;
    mapping(address => address) public l1TokenToGateway;

    constructor(
        address defaultGateway_
    ) {
        defaultGateway = defaultGateway_;
    }

    function setGateway(address l1Token, address gw) external {
        l1TokenToGateway[l1Token] = gw;
    }

    function getGateway(
        address l1Token
    ) public view override returns (address) {
        address gw = l1TokenToGateway[l1Token];
        if (gw == address(0)) return defaultGateway;
        if (gw == address(1)) return address(0);
        return gw;
    }
}

contract MockGateway is ITokenGateway {
    mapping(address => address) public l2Tokens;

    function setL2Token(address l1Token, address l2Token) external {
        l2Tokens[l1Token] = l2Token;
    }

    function calculateL2TokenAddress(
        address l1Token
    ) external view override returns (address) {
        return l2Tokens[l1Token];
    }
}

contract MockBeaconProxyFactory is IBeaconProxyFactory {
    function calculateExpectedAddress(address user, bytes32 userSalt) public pure override returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked("mock-beacon-proxy", user, userSalt)))));
    }
}

interface IMockERC20Metadata {
    function name() external view returns (string memory);
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
}

contract MockBridgeFactory {
    mapping(address => address) public mirrors;
    mapping(address => bool) public shouldRevert;

    function setMirror(address elysiumToken, address l1Mirror) external {
        mirrors[elysiumToken] = l1Mirror;
        shouldRevert[elysiumToken] = false;
    }

    function setRevert(address elysiumToken, bool rev) external {
        shouldRevert[elysiumToken] = rev;
    }

    function expectedL1Mirror(
        address elysiumToken
    ) external view returns (address) {
        if (shouldRevert[elysiumToken]) revert("no metadata");
        // Matches real ElysiumBridgeFactory: queries ERC-20 metadata (reverts on non-ERC20s like ElysiumBridgeWallet).
        IMockERC20Metadata(elysiumToken).name();
        IMockERC20Metadata(elysiumToken).symbol();
        IMockERC20Metadata(elysiumToken).decimals();
        address m = mirrors[elysiumToken];
        if (m == address(0)) {
            return address(uint160(uint256(keccak256(abi.encodePacked("default-mirror", elysiumToken)))));
        }
        return m;
    }
}

contract MockArbToken {
    address public l1Address;
    string public name = "Bridged";
    string public symbol = "BRD";
    uint8 public decimals = 18;

    constructor(
        address l1_
    ) {
        l1Address = l1_;
    }
}

contract MockNativeToken {
    string public name = "Native";
    string public symbol = "NAT";
    uint8 public decimals = 18;
}

contract MockBridgeWallet {
    address public underlying;
    address public l1Address;

    constructor(address underlying_, address l1Mirror_) {
        underlying = underlying_;
        l1Address = l1Mirror_;
    }
}

/// @dev Installs the bridge doubles at the real Elysium gateway / factory addresses of the current chain id
///      (`ElysiumTokenLib.configForChain()`), so `ElysiumTokenLib` and `CoreTokenRegistry` run unmodified. Call after
///      `vm.chainId(99901)` or `vm.chainId(99801)`.
abstract contract ElysiumBridgeMocks is Test {
    MockGateway internal standardGw;
    MockGateway internal whypeGw;
    MockGateway internal customGw;
    MockGateway internal mirrorGw;
    MockRouter internal router;
    MockBridgeFactory internal bridgeFactory;
    MockBeaconProxyFactory internal proxyFactory;

    function _installBridgeMocks() internal {
        ElysiumTokenLib.BridgeConfig memory c = ElysiumTokenLib.configForChain();
        deployCodeTo("ElysiumBridgeMocks.sol:MockGateway", c.standardGateway);
        deployCodeTo("ElysiumBridgeMocks.sol:MockGateway", c.whypeGateway);
        deployCodeTo("ElysiumBridgeMocks.sol:MockGateway", c.customGateway);
        deployCodeTo("ElysiumBridgeMocks.sol:MockGateway", c.mirrorGateway);
        deployCodeTo("ElysiumBridgeMocks.sol:MockRouter", abi.encode(c.standardGateway), c.router);
        deployCodeTo("ElysiumBridgeMocks.sol:MockBridgeFactory", c.bridgeFactory);
        deployCodeTo("ElysiumBridgeMocks.sol:MockBeaconProxyFactory", c.l2WalletProxyFactory);
        standardGw = MockGateway(c.standardGateway);
        whypeGw = MockGateway(c.whypeGateway);
        customGw = MockGateway(c.customGateway);
        mirrorGw = MockGateway(c.mirrorGateway);
        router = MockRouter(c.router);
        bridgeFactory = MockBridgeFactory(c.bridgeFactory);
        proxyFactory = MockBeaconProxyFactory(c.l2WalletProxyFactory);
    }

    /// @dev An `ElysiumBridgeWallet` double at its factory CREATE2 address for `(underlying, l1Mirror)`.
    function _deployFactoryWallet(address underlying, address l1Mirror) internal returns (address wallet) {
        wallet =
            proxyFactory.calculateExpectedAddress(address(bridgeFactory), keccak256(abi.encode(underlying, l1Mirror)));
        MockBridgeWallet impl = new MockBridgeWallet(underlying, l1Mirror);
        vm.etch(wallet, address(impl).code);
        // Copy storage slots: MockBridgeWallet stores underlying in slot 0, l1Address in slot 1.
        vm.store(wallet, bytes32(uint256(0)), bytes32(uint256(uint160(underlying))));
        vm.store(wallet, bytes32(uint256(1)), bytes32(uint256(uint160(l1Mirror))));
    }
}
