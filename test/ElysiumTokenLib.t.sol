// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ElysiumTokenLib} from "../src/libraries/ElysiumTokenLib.sol";
import {
    ElysiumBridgeMocks,
    MockArbToken,
    MockBridgeWallet,
    MockGateway,
    MockNativeToken
} from "./helpers/ElysiumBridgeMocks.sol";

// --------------------------------------------------------- adversarial test doubles

contract MaliciousReturndataBomb {
    fallback() external {
        assembly {
            // Allocate 1 MiB of returndata — caller must cap gas & decoding.
            return(0, 0x100000)
        }
    }
}

contract MaliciousGasBomb {
    fallback() external {
        // Infinite loop — caller must bound gas with UNTRUSTED_CALL_GAS.
        while (true) {}
    }
}

contract MaliciousDirtyUpperBits {
    address public immutable target;

    constructor(
        address target_
    ) {
        target = target_;
    }

    fallback() external {
        uint256 dirty = (uint256(1) << 160) | uint256(uint160(target));
        assembly {
            mstore(0x00, dirty)
            return(0x00, 0x20)
        }
    }
}

contract MaliciousShortReturn {
    fallback() external {
        assembly {
            return(0x00, 0x10)
        }
    }
}

/// @dev External facade for testing reverts and gas bounds on internal library functions.
contract ResolverCaller {
    function configForChain() external view returns (ElysiumTokenLib.BridgeConfig memory) {
        return ElysiumTokenLib.configForChain();
    }

    function hyperEvmToElysium(
        address h
    ) external view returns (address) {
        return ElysiumTokenLib.hyperEvmToElysium(h);
    }

    function elysiumToHyperEvm(
        address e
    ) external view returns (address) {
        return ElysiumTokenLib.elysiumToHyperEvm(e);
    }

    function coreToHyperEvm(
        uint32 coreToken
    ) external view returns (address) {
        return ElysiumTokenLib.coreToHyperEvm(coreToken);
    }

    function coreToElysium(
        uint32 coreToken
    ) external view returns (address) {
        return ElysiumTokenLib.coreToElysium(coreToken);
    }

    function hyperEvmToCore(
        address hyperEvmToken
    ) external view returns (bool, uint32) {
        return ElysiumTokenLib.hyperEvmToCore(hyperEvmToken);
    }

    function elysiumToCore(
        address elysiumToken
    ) external view returns (bool, uint32) {
        return ElysiumTokenLib.elysiumToCore(elysiumToken);
    }

    function evmContractToCore(
        address evmContract
    ) external view returns (bool, uint32) {
        return ElysiumTokenLib.evmContractToCore(evmContract);
    }
}

// --------------------------------------------------------- unit & adversarial test suite

/// @dev Runs as Elysium mainnet (`99901`) with the bridge doubles installed at the real gateway addresses.
contract ElysiumTokenLibTest is ElysiumBridgeMocks {
    MockGateway internal rogueGw;
    ResolverCaller internal caller;

    address internal constant H_USDC = address(0x1001);
    address internal constant H_WHYPE = address(0x1002);
    address internal constant H_CUSTOM = address(0x1003);
    address internal constant H_UNDEPLOYED = address(0x1004);
    address internal constant H_MIRROR = address(0x2001);

    function setUp() public {
        vm.chainId(99901);
        _installBridgeMocks();
        rogueGw = new MockGateway();
        caller = new ResolverCaller();
    }

    // --------------------------------------------------------- helpers

    function _assertBijective(address h, address e) internal view {
        assertEq(ElysiumTokenLib.hyperEvmToElysium(h), e);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(e), h);
    }

    // --------------------------------------------------------- chain config

    function test_configForChainMainnetTestnetAndUnsupported() public {
        vm.chainId(99901);
        ElysiumTokenLib.BridgeConfig memory main = caller.configForChain();
        assertEq(main.router, 0x61EbbC3A29f1970aF2Ce862bA9c5364832E14d17);
        assertEq(main.standardGateway, 0x5DC84e4Cb0F9082246E92a5585C5395592B1aF1f);
        assertEq(main.whypeGateway, 0xb916e67307ad52955d37B6C123CF1A79c10855B6);
        assertEq(main.customGateway, 0x8c0A6E1A8126f880D0DaD46F7b7106Ee48397432);
        assertEq(main.mirrorGateway, 0xeab2615dB8D4b6620Be32aCC51D72bae9b478Cd4);
        assertEq(main.bridgeFactory, 0x209B0476ec33841c661f41C0C260A3b8aF94164A);
        assertEq(main.l2WalletProxyFactory, 0xd8cA9aa1C61edb5c02d75930192D0Be640733A58);

        vm.chainId(99801);
        ElysiumTokenLib.BridgeConfig memory testCfg = caller.configForChain();
        assertEq(testCfg.router, 0x89659883a9d980925733B0A698F117AAb65ac718);
        assertEq(testCfg.mirrorGateway, 0x7255150a0340852Fe4B4B5657C5AcE6c09a4F959);

        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(ElysiumTokenLib.UnsupportedChain.selector, 1));
        caller.configForChain();
    }

    // --------------------------------------------------------- happy paths (all 4 gateways)

    function test_canonicalStandardWhypeAndCustomGatewaysBijective() public {
        // 1. Standard gateway (default route on router)
        MockArbToken eUsdc = new MockArbToken(H_USDC);
        standardGw.setL2Token(H_USDC, address(eUsdc));
        _assertBijective(H_USDC, address(eUsdc));

        // 2. WHYPE gateway
        MockArbToken eWhype = new MockArbToken(H_WHYPE);
        router.setGateway(H_WHYPE, address(whypeGw));
        whypeGw.setL2Token(H_WHYPE, address(eWhype));
        _assertBijective(H_WHYPE, address(eWhype));

        // 3. Canonical custom gateway
        MockArbToken eCustom = new MockArbToken(H_CUSTOM);
        router.setGateway(H_CUSTOM, address(customGw));
        customGw.setL2Token(H_CUSTOM, address(eCustom));
        _assertBijective(H_CUSTOM, address(eCustom));
    }

    function test_mirrorGatewayNativeElysiumTokenBijective() public {
        MockNativeToken nativeToken = new MockNativeToken();
        bridgeFactory.setMirror(address(nativeToken), H_MIRROR);
        address wallet = _deployFactoryWallet(address(nativeToken), H_MIRROR);
        router.setGateway(H_MIRROR, address(mirrorGw));
        mirrorGw.setL2Token(H_MIRROR, wallet);

        _assertBijective(H_MIRROR, address(nativeToken));
    }

    // --------------------------------------------------------- undeployed / unresolved cases

    function test_undeployedCanonicalMirrorAndNonMetadataReturnZero() public {
        // Canonical HyperEVM token with undeployed L2 address -> address(0)
        standardGw.setL2Token(H_UNDEPLOYED, address(0xDEAD1));
        assertEq(ElysiumTokenLib.hyperEvmToElysium(H_UNDEPLOYED), address(0));

        // Native Elysium token not yet mirrored -> address(0)
        MockNativeToken nativeToken = new MockNativeToken();
        bridgeFactory.setMirror(address(nativeToken), H_MIRROR);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(nativeToken)), address(0));

        // Non-IERC20Metadata Elysium contract (expectedL1Mirror reverts) -> address(0)
        bridgeFactory.setRevert(address(nativeToken), true);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(nativeToken)), address(0));
    }

    // --------------------------------------------------------- adversarial cases

    function test_adversarial_lookalikeMirrorOfCanonicalToken_H_E_HPrime() public {
        // Real HyperEVM USDC -> Elysium USDC
        MockArbToken eUsdc = new MockArbToken(H_USDC);
        standardGw.setL2Token(H_USDC, address(eUsdc));

        // Attacker mirrors Elysium USDC back to HyperEVM as H'
        address hPrime = address(0xBAD1);
        bridgeFactory.setMirror(address(eUsdc), hPrime);
        address wallet = _deployFactoryWallet(address(eUsdc), hPrime);
        router.setGateway(hPrime, address(mirrorGw));
        mirrorGw.setL2Token(hPrime, wallet);

        // Many-to-one: H' resolves to its backing Elysium token E_USDC,
        // while real H_USDC <-> E_USDC MUST remain strictly intact and un-hijacked.
        assertEq(ElysiumTokenLib.hyperEvmToElysium(hPrime), address(eUsdc));
        _assertBijective(H_USDC, address(eUsdc));
    }

    function test_adversarial_staleADoublePrimeAndSplitRetryable() public {
        MockNativeToken tokenA = new MockNativeToken();
        address aPrime = address(0x2002);
        bridgeFactory.setMirror(address(tokenA), aPrime);
        address wallet = _deployFactoryWallet(address(tokenA), aPrime);

        // Attacker bridges A' into Elysium via standard gateway before router syncs, deploying stale A''
        MockArbToken aDoublePrime = new MockArbToken(aPrime);
        standardGw.setL2Token(aPrime, address(aDoublePrime));

        // Split-retryable state: mirrorGateway registered wallet for A', router still defaults to standardGateway.
        mirrorGw.setL2Token(aPrime, wallet);

        // A', A'', and A all MUST return address(0) while the router retryable is unsynced.
        assertEq(ElysiumTokenLib.hyperEvmToElysium(aPrime), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(aDoublePrime)), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(tokenA)), address(0));

        // Once router is synced to mirrorGateway: A <-> A' becomes strictly bijective, A'' STAYS rejected!
        router.setGateway(aPrime, address(mirrorGw));
        _assertBijective(aPrime, address(tokenA));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(aDoublePrime)), address(0));
    }

    function test_adversarial_spoofedCustomGatewayAndSpoofedL1Address() public {
        // Permissionless L1CustomGateway registration pointing fake H at a real native Elysium token
        MockNativeToken realNative = new MockNativeToken();
        address fakeH = address(0xFA1E);
        router.setGateway(fakeH, address(customGw));
        customGw.setL2Token(fakeH, address(realNative));

        // Reverse l1Address() check fails -> address(0)
        assertEq(ElysiumTokenLib.hyperEvmToElysium(fakeH), address(0));

        // Fake Elysium token returning another token's L1 address
        MockArbToken fakeL2 = new MockArbToken(H_USDC);
        MockArbToken realL2 = new MockArbToken(H_USDC);
        standardGw.setL2Token(H_USDC, address(realL2));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(fakeL2)), address(0));
    }

    function test_adversarial_nonFactoryMirrorWalletAndRogueGateway() public {
        MockNativeToken tokenA = new MockNativeToken();
        address aPrime = address(0x2004);
        bridgeFactory.setMirror(address(tokenA), aPrime);

        // Attacker deploys their own fake wallet at a non-CREATE2 address and registers it in mirrorGateway
        MockBridgeWallet fakeWallet = new MockBridgeWallet(address(tokenA), aPrime);
        router.setGateway(aPrime, address(mirrorGw));
        mirrorGw.setL2Token(aPrime, address(fakeWallet));

        assertEq(ElysiumTokenLib.hyperEvmToElysium(aPrime), address(0));

        // Rogue 3rd-party gateway registered in router
        address rogueH = address(0x3001);
        MockArbToken rogueL2 = new MockArbToken(rogueH);
        router.setGateway(rogueH, address(rogueGw));
        rogueGw.setL2Token(rogueH, address(rogueL2));

        assertEq(ElysiumTokenLib.hyperEvmToElysium(rogueH), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(rogueL2)), address(0));
    }

    function test_adversarial_bridgeWalletPassedAsElysiumToken() public {
        MockNativeToken tokenA = new MockNativeToken();
        address aPrime = address(0x2005);
        bridgeFactory.setMirror(address(tokenA), aPrime);
        address wallet = _deployFactoryWallet(address(tokenA), aPrime);

        // Pre-registration factory wallet -> address(0)
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(wallet), address(0));

        // Post-registration factory wallet -> address(0)
        router.setGateway(aPrime, address(mirrorGw));
        mirrorGw.setL2Token(aPrime, wallet);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(wallet), address(0));
    }

    function test_adversarial_routerDisabledMirrorAndCanonical() public {
        MockNativeToken tokenA = new MockNativeToken();
        address mirror = address(0x2006);
        bridgeFactory.setMirror(address(tokenA), mirror);
        address wallet = _deployFactoryWallet(address(tokenA), mirror);
        router.setGateway(mirror, address(mirrorGw));
        mirrorGw.setL2Token(mirror, wallet);

        // Valid before disabling
        _assertBijective(mirror, address(tokenA));

        // Disable mirror on router (`address(1)`)
        router.setGateway(mirror, address(1));
        assertEq(ElysiumTokenLib.hyperEvmToElysium(mirror), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(tokenA)), address(0));

        // Router-disabled canonical token
        MockArbToken eUsdc = new MockArbToken(H_USDC);
        standardGw.setL2Token(H_USDC, address(eUsdc));
        router.setGateway(H_USDC, address(1));
        assertEq(ElysiumTokenLib.hyperEvmToElysium(H_USDC), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(eUsdc)), address(0));

        // M-08: Disabled canonical bridged token MUST fail closed even if an attacker deploys a reverse mirror H' for it
        address fakeReverseMirror = address(0x2099);
        bridgeFactory.setMirror(address(eUsdc), fakeReverseMirror);
        address hijackWallet = _deployFactoryWallet(address(eUsdc), fakeReverseMirror);
        router.setGateway(fakeReverseMirror, address(mirrorGw));
        mirrorGw.setL2Token(fakeReverseMirror, hijackWallet);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(eUsdc)), address(0));
    }

    function test_adversarial_gasStarvationRevertsInsteadOfReturningZero() public {
        // M-04: Tuned low gas must revert InsufficientGasForCall instead of coercing valid token to address(0)
        MockArbToken eUsdc = new MockArbToken(H_USDC);
        standardGw.setL2Token(H_USDC, address(eUsdc));
        assertEq(caller.hyperEvmToElysium(H_USDC), address(eUsdc));
        assertEq(caller.elysiumToHyperEvm(address(eUsdc)), H_USDC);

        vm.expectRevert();
        caller.hyperEvmToElysium{gas: 50_000}(H_USDC);

        vm.expectRevert();
        caller.elysiumToHyperEvm{gas: 50_000}(address(eUsdc));
    }

    function test_adversarial_zeroAddressEoaAndZeroGateway() public {
        assertEq(ElysiumTokenLib.hyperEvmToElysium(address(0)), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(0)), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(0xE0A1)), address(0));

        // A router answering address(0) (no gateway) is never treated as an allowlisted gateway
        router.setGateway(H_USDC, address(1)); // getGateway returns address(0)
        assertEq(ElysiumTokenLib.hyperEvmToElysium(H_USDC), address(0));
    }

    function test_adversarial_returndataBombGasBombDirtyBitsAndShortReturn() public {
        // 1. Returndata bomb (1 MiB) — must complete cheaply and return address(0)
        MaliciousReturndataBomb bomb = new MaliciousReturndataBomb();
        address hBomb = address(0x4001);
        standardGw.setL2Token(hBomb, address(bomb));
        uint256 gBefore = gasleft();
        assertEq(caller.hyperEvmToElysium{gas: 500_000}(hBomb), address(0));
        assertLt(gBefore - gasleft(), 150_000);

        // 2. Gas bomb (infinite loop) — bounded in both hyperEvmToElysium (50k) and elysiumToHyperEvm (50k + 150k)
        MaliciousGasBomb gasBomb = new MaliciousGasBomb();
        address hGas = address(0x4002);
        standardGw.setL2Token(hGas, address(gasBomb));
        gBefore = gasleft();
        assertEq(caller.hyperEvmToElysium{gas: 500_000}(hGas), address(0));
        assertLt(gBefore - gasleft(), 150_000);

        gBefore = gasleft();
        assertEq(caller.elysiumToHyperEvm{gas: 1_000_000}(address(gasBomb)), address(0));
        assertLt(gBefore - gasleft(), 300_000);

        // 3. Dirty upper bits — must reject as address(0) even though low 160 bits match hDirty
        address hDirty = address(0x4003);
        MaliciousDirtyUpperBits dirty = new MaliciousDirtyUpperBits(hDirty);
        standardGw.setL2Token(hDirty, address(dirty));
        assertEq(ElysiumTokenLib.hyperEvmToElysium(hDirty), address(0));

        // 4. Short returndata (< 32 bytes) — must reject as address(0)
        address hShort = address(0x4004);
        MaliciousShortReturn shortRet = new MaliciousShortReturn();
        standardGw.setL2Token(hShort, address(shortRet));
        assertEq(ElysiumTokenLib.hyperEvmToElysium(hShort), address(0));
    }

    function test_coreTokenRegistryHelpersResolveViaCanonicalConstant() public {
        assertEq(ElysiumTokenLib.CORE_TOKEN_REGISTRY, 0x1EB4ed82F4997D4f181e9706aeA925AeCbA62B4A);

        deployCodeTo(
            "CoreTokenRegistry.sol:CoreTokenRegistry", abi.encode(address(0xC09A)), ElysiumTokenLib.CORE_TOKEN_REGISTRY
        );

        address mainnetUsdc = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
        address mainnetCircleDeposit = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
        MockArbToken eUsdc = new MockArbToken(mainnetUsdc);
        standardGw.setL2Token(mainnetUsdc, address(eUsdc));

        assertEq(caller.coreToHyperEvm(0), mainnetUsdc);
        assertEq(caller.coreToElysium(0), address(eUsdc));

        (bool okH, uint32 idH) = caller.hyperEvmToCore(mainnetUsdc);
        assertTrue(okH);
        assertEq(idH, 0);

        (bool okE, uint32 idE) = caller.elysiumToCore(address(eUsdc));
        assertTrue(okE);
        assertEq(idE, 0);

        (bool okW, uint32 idW) = caller.evmContractToCore(mainnetCircleDeposit);
        assertTrue(okW);
        assertEq(idW, 0);

        // Native HYPE, unregistered indices, and zero addresses fail closed.
        assertEq(caller.coreToHyperEvm(150), address(0));
        assertEq(caller.coreToElysium(150), address(0));
        assertEq(caller.coreToHyperEvm(999_999), address(0));
        (bool okZeroH, uint32 idZeroH) = caller.hyperEvmToCore(address(0));
        assertFalse(okZeroH);
        assertEq(idZeroH, 0);
        (bool okZeroE, uint32 idZeroE) = caller.elysiumToCore(address(0));
        assertFalse(okZeroE);
        assertEq(idZeroE, 0);
        (bool okZeroW, uint32 idZeroW) = caller.evmContractToCore(address(0));
        assertFalse(okZeroW);
        assertEq(idZeroW, 0);
    }
}
