// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CoreTokenRegistry} from "../src/contracts/CoreTokenRegistry.sol";
import {EL1Read} from "../src/libraries/EL1Read.sol";
import {ElysiumTokenLib} from "../src/libraries/ElysiumTokenLib.sol";
import {ICoreTokenRegistry} from "../src/interfaces/ICoreTokenRegistry.sol";
import {EL1ReadTestBase} from "./helpers/EL1ReadTestBase.sol";
import {ElysiumBridgeMocks, MockArbToken, MockNativeToken} from "./helpers/ElysiumBridgeMocks.sol";

/// @dev Runs as Elysium mainnet (`99901`) with the bridge doubles installed at the real gateway addresses; tests that
///      switch to testnet (`99801`) reinstall them there.
contract CoreTokenRegistryTest is EL1ReadTestBase, ElysiumBridgeMocks {
    // Live verified mainnet vectors
    address internal constant H_USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address internal constant CIRCLE_DEPOSIT = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    address internal constant H_KNTQ = 0x000000000000780555bD0BCA3791f89f9542c2d6;

    // Live deployed mainnet EACCAT (Core 1332) & MONTRA (Core 1334) — Elysium-native graduated mirrors
    // Note: both have linkage finalizer != tokenInfo.deployer!
    uint32 internal constant EACCAT_CORE_ID = 1332;
    address internal constant H_EACCAT = 0x5Ad6fb021897aD25aA755F67D8Cb934a49704Aaf;
    address internal constant EACCAT_WALLET = 0x86f273A9DfB892Cb09d9E54fd2e72F2E41f8141F;
    address internal constant EACCAT_CORE_DEPLOYER = 0xaeC1D98d20c31B121cEF703A22b4AF76d9470E09;
    address internal constant EACCAT_FINALIZER = 0x23817fB5CB329D3F59b80deC6719B1Aac7eFE79F;

    uint32 internal constant MONTRA_CORE_ID = 1334;
    address internal constant H_MONTRA = 0x51CAB3980fd8874f9414d5C88bB35b6a767e1431;
    address internal constant MONTRA_WALLET = 0x9ac909A79C54204fd541E474c35A06728dD6a16c;
    address internal constant MONTRA_CORE_DEPLOYER = 0x42FB8804BE064a69B92c811f6E59d6B1760ec0Df;
    address internal constant MONTRA_FINALIZER = 0xFf748Db2eb913181A27525C0F075BbF1Ccc32AFe;

    // Live verified testnet vectors (USDC + deployed GENNY wallet at Core 3033, where finalizer == deployer)
    address internal constant TESTNET_H_USDC = 0x2B3370eE501B4a559b57D449569354196457D8Ab;
    address internal constant TESTNET_CIRCLE_DEPOSIT = 0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206;
    address internal constant H_GENNY = 0x72A30529b60d58619CA060Eb62b5406a0365d5BC;
    address internal constant GENNY_DEPLOYER = 0x798b026878603494176eDb7aEa2c23935A6b166f;
    address internal constant GENNY_WALLET = 0x3A3136d55C422CD1572711db3498118763E847A3;
    uint32 internal constant GENNY_CORE_ID = 3033;

    CoreTokenRegistry internal registry;
    address internal curator = address(0xC09A);
    address internal stranger = address(0xB001);

    function setUp() public override {
        super.setUp();
        vm.chainId(99901);
        _installBridgeMocks();
        registry = new CoreTokenRegistry(curator);
    }

    // --------------------------------------------------------- helpers

    function _mockTokenInfo(uint32 coreToken, address evmContract, address deployer) internal {
        EL1Read.TokenInfo memory info;
        info.evmContract = evmContract;
        info.deployer = deployer;
        mockTokenInfo(coreToken, info);
    }

    // --------------------------------------------------------- live CREATE2 vectors

    function test_predictDepositWalletMatchesLiveMainnetAndTestnetVectors() public {
        // 1. Live mainnet EACCAT (1332) & MONTRA (1334)
        assertEq(registry.predictDepositWallet(H_EACCAT, EACCAT_CORE_ID, EACCAT_FINALIZER), EACCAT_WALLET);
        assertEq(registry.predictDepositWallet(H_MONTRA, MONTRA_CORE_ID, MONTRA_FINALIZER), MONTRA_WALLET);

        // 2. Live mainnet predictWallet(USDC, 42, 0x1111...1111)
        assertEq(
            registry.predictDepositWallet(H_USDC, 42, address(0x1111111111111111111111111111111111111111)),
            0x7E464ABDB274364E165211b8e7B9B2CC336cd7E2
        );

        // 3. Real deployed testnet GENNY wallet (index 3033) + testnet pre-seeded USDC
        vm.chainId(99801);
        _installBridgeMocks();
        CoreTokenRegistry testnetReg = new CoreTokenRegistry(curator);
        assertEq(testnetReg.predictDepositWallet(H_GENNY, GENNY_CORE_ID, GENNY_DEPLOYER), GENNY_WALLET);
        assertEq(testnetReg.coreToHyperEvm(0), TESTNET_H_USDC);
        (bool okT, uint32 idT) = testnetReg.evmContractToCore(TESTNET_CIRCLE_DEPOSIT);
        assertTrue(okT);
        assertEq(idT, 0);
    }

    // --------------------------------------------------------- USDC (index 0)

    function test_preSeededCircleUsdcZeroIndexAndRoundTrip() public {
        MockArbToken eUsdc = new MockArbToken(H_USDC);
        standardGw.setL2Token(H_USDC, address(eUsdc));

        // Explicit `exists` distinguishes USDC (0) from unregistered (false, 0)
        (bool okUsdc, uint32 idUsdc) = registry.hyperEvmToCore(H_USDC);
        assertTrue(okUsdc);
        assertEq(idUsdc, 0);

        (bool okUnk, uint32 idUnk) = registry.hyperEvmToCore(address(0xDEAD));
        assertFalse(okUnk);
        assertEq(idUnk, 0);

        (bool okWallet, uint32 idWallet) = registry.evmContractToCore(CIRCLE_DEPOSIT);
        assertTrue(okWallet);
        assertEq(idWallet, 0);

        // Full 3-layer round-trip: Core 0 <-> H_USDC <-> E_USDC
        assertEq(registry.coreToHyperEvm(0), H_USDC);
        assertEq(registry.coreToElysium(0), address(eUsdc));
        (bool okE, uint32 idE) = registry.elysiumToCore(address(eUsdc));
        assertTrue(okE);
        assertEq(idE, 0);
    }

    // --------------------------------------------------------- direct HIP-1 token (KNTQ, 1-arg register)

    function test_directHip1MinimalOneArgRegister() public {
        uint32 kntqCoreId = 250;
        _mockTokenInfo(kntqCoreId, H_KNTQ, address(0x1234));

        // Before KNTQ is bridged to Elysium, 1-arg register MUST revert (protects against deposit wallets)
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ICoreTokenRegistry.NotBridgedDirectToken.selector, kntqCoreId, H_KNTQ));
        registry.register(kntqCoreId);

        // Once KNTQ is bridged to Elysium, anyone can register it with 1 arg
        MockArbToken eKntq = new MockArbToken(H_KNTQ);
        standardGw.setL2Token(H_KNTQ, address(eKntq));

        vm.prank(stranger);
        registry.register(kntqCoreId);

        assertEq(registry.coreToHyperEvm(kntqCoreId), H_KNTQ);
        assertEq(registry.coreToElysium(kntqCoreId), address(eKntq));
        (bool ok, uint32 gotId) = registry.elysiumToCore(address(eKntq));
        assertTrue(ok);
        assertEq(gotId, kntqCoreId);
    }

    // --------------------------------------------------------- live mainnet EACCAT & MONTRA (finalizer != deployer)

    function test_liveMainnetEaccatAndMontraRejectOneArgAndRegisterWithFinalizer() public {
        _mockTokenInfo(EACCAT_CORE_ID, EACCAT_WALLET, EACCAT_CORE_DEPLOYER);
        _mockTokenInfo(MONTRA_CORE_ID, MONTRA_WALLET, MONTRA_CORE_DEPLOYER);

        // 1. Minimal 1-arg register MUST revert on deposit wallets (never records wallet as ERC-20)
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(ICoreTokenRegistry.NotBridgedDirectToken.selector, EACCAT_CORE_ID, EACCAT_WALLET)
        );
        registry.register(EACCAT_CORE_ID);

        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(ICoreTokenRegistry.NotBridgedDirectToken.selector, MONTRA_CORE_ID, MONTRA_WALLET)
        );
        registry.register(MONTRA_CORE_ID);

        // 2. Non-curator cannot register a deposit wallet even with a valid CREATE2 proof
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        registry.register(EACCAT_CORE_ID, H_EACCAT, EACCAT_FINALIZER);

        // 3. Passing finalizer == address(0) falls back to tokenInfo.deployer, which does NOT match EACCAT/MONTRA
        vm.prank(curator);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICoreTokenRegistry.InvalidDepositWalletProof.selector, EACCAT_CORE_ID, H_EACCAT, EACCAT_WALLET
            )
        );
        registry.register(EACCAT_CORE_ID, H_EACCAT, address(0));

        // 4. Curator registering with actual linkage finalizer succeeds via CREATE2 proof
        vm.prank(curator);
        registry.register(EACCAT_CORE_ID, H_EACCAT, EACCAT_FINALIZER);

        vm.prank(curator);
        registry.register(MONTRA_CORE_ID, H_MONTRA, MONTRA_FINALIZER);

        // Wire mock Elysium-native mirror for MONTRA and verify full 3-layer round-trip
        MockNativeToken eMontra = new MockNativeToken();
        bridgeFactory.setMirror(address(eMontra), H_MONTRA);
        address bridgeWallet = _deployFactoryWallet(address(eMontra), H_MONTRA);
        router.setGateway(H_MONTRA, address(mirrorGw));
        mirrorGw.setL2Token(H_MONTRA, bridgeWallet);

        assertEq(registry.coreToHyperEvm(EACCAT_CORE_ID), H_EACCAT);
        assertEq(registry.coreToHyperEvm(MONTRA_CORE_ID), H_MONTRA);
        assertEq(registry.coreToElysium(MONTRA_CORE_ID), address(eMontra));
        (bool ok, uint32 gotId) = registry.elysiumToCore(address(eMontra));
        assertTrue(ok);
        assertEq(gotId, MONTRA_CORE_ID);
    }

    // --------------------------------------------------------- live testnet GENNY (finalizer == deployer fallback)

    function test_depositWalletGennyRegistersWithZeroFinalizerFallback() public {
        vm.chainId(99801);
        _installBridgeMocks();
        CoreTokenRegistry testnetReg = new CoreTokenRegistry(curator);

        _mockTokenInfo(GENNY_CORE_ID, GENNY_WALLET, GENNY_DEPLOYER);

        // 1-arg minimal register reverts (cannot front-run deposit wallet as direct token)
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(ICoreTokenRegistry.NotBridgedDirectToken.selector, GENNY_CORE_ID, GENNY_WALLET)
        );
        testnetReg.register(GENNY_CORE_ID);

        // Bogus underlying reverts even for curator
        vm.prank(curator);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICoreTokenRegistry.InvalidDepositWalletProof.selector, GENNY_CORE_ID, address(0xBAD), GENNY_WALLET
            )
        );
        testnetReg.register(GENNY_CORE_ID, address(0xBAD), address(0));

        // When finalizer == info.deployer (GENNY), curator passing finalizer == address(0) succeeds
        vm.prank(curator);
        testnetReg.register(GENNY_CORE_ID, H_GENNY, address(0));

        assertEq(testnetReg.coreToHyperEvm(GENNY_CORE_ID), H_GENNY);
        (bool okW, uint32 idW) = testnetReg.evmContractToCore(GENNY_WALLET);
        assertTrue(okW);
        assertEq(idW, GENNY_CORE_ID);

        MockArbToken eGenny = new MockArbToken(H_GENNY);
        standardGw.setL2Token(H_GENNY, address(eGenny));

        assertEq(testnetReg.coreToElysium(GENNY_CORE_ID), address(eGenny));
        (bool okE, uint32 idE) = testnetReg.elysiumToCore(address(eGenny));
        assertTrue(okE);
        assertEq(idE, GENNY_CORE_ID);
    }

    // --------------------------------------------------------- HYPE, batchRegister, duplicates, CREATE2 parity

    function test_hypeDisallowedAndIsHypeHelpers() public {
        vm.chainId(99901);
        assertTrue(ElysiumTokenLib.isHype(150));
        assertFalse(ElysiumTokenLib.isHype(0));
        vm.chainId(99801);
        assertTrue(ElysiumTokenLib.isHype(1105));
        assertFalse(ElysiumTokenLib.isHype(150));

        assertEq(registry.coreToHyperEvm(150), address(0));

        vm.expectRevert(abi.encodeWithSelector(ICoreTokenRegistry.HypeDisallowed.selector, 150));
        registry.register(150);
    }

    function test_batchRegisterBothOverloadsSkipAlreadyRegistered() public {
        uint32 kntqCoreId = 250;
        MockArbToken eKntq = new MockArbToken(H_KNTQ);
        standardGw.setL2Token(H_KNTQ, address(eKntq));
        _mockTokenInfo(kntqCoreId, H_KNTQ, address(0x1234));
        _mockTokenInfo(MONTRA_CORE_ID, MONTRA_WALLET, MONTRA_CORE_DEPLOYER);

        // 1-array batchRegister for direct HIP-1 tokens (also skips already-registered USDC 0)
        uint32[] memory directIds = new uint32[](2);
        directIds[0] = 0;
        directIds[1] = kntqCoreId;
        vm.prank(stranger);
        registry.batchRegister(directIds);
        assertEq(registry.coreToHyperEvm(kntqCoreId), H_KNTQ);

        // 3-array batchRegister skips kntqCoreId and registers MONTRA (curator-gated for deposit wallet)
        uint32[] memory ids = new uint32[](2);
        address[] memory tokens = new address[](2);
        address[] memory finalizers = new address[](2);
        ids[0] = kntqCoreId;
        ids[1] = MONTRA_CORE_ID;
        tokens[1] = H_MONTRA;
        finalizers[1] = MONTRA_FINALIZER;

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        registry.batchRegister(ids, tokens, finalizers);

        vm.prank(curator);
        registry.batchRegister(ids, tokens, finalizers);
        assertEq(registry.coreToHyperEvm(MONTRA_CORE_ID), H_MONTRA);

        // Single register stays strict and reverts AlreadyRegistered
        vm.expectRevert(abi.encodeWithSelector(ICoreTokenRegistry.AlreadyRegistered.selector, kntqCoreId));
        registry.register(kntqCoreId);
    }

    function test_adversarial_strangerCannotSquatUnregisteredDirectTokenViaDepositWallet() public {
        // Attacker deploys a genuine HyperCoreDepositFactory wallet wrapping unregistered H_KNTQ under fake Core ticker 9999
        uint32 fakeCoreId = 9999;
        uint32 realKntqCoreId = 124;
        address fakeWallet = registry.predictDepositWallet(H_KNTQ, fakeCoreId, stranger);
        _mockTokenInfo(fakeCoreId, fakeWallet, stranger);
        _mockTokenInfo(realKntqCoreId, H_KNTQ, address(0x1234));

        // Attacker cannot front-run CoreTokenRegistry to hijack hyperEvmToCore[H_KNTQ] -> 9999
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        registry.register(fakeCoreId, H_KNTQ, stranger);

        // Real direct HIP-1 KNTQ remains unpoisoned and can be registered permissionlessly by anyone once bridged
        MockArbToken eKntq = new MockArbToken(H_KNTQ);
        standardGw.setL2Token(H_KNTQ, address(eKntq));

        vm.prank(stranger);
        registry.register(realKntqCoreId);

        (bool ok, uint32 gotId) = registry.hyperEvmToCore(H_KNTQ);
        assertTrue(ok);
        assertEq(gotId, realKntqCoreId);
    }

    function test_curatorTwoStepTransfer() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new CoreTokenRegistry(address(0));
        assertEq(registry.owner(), curator);

        address newCurator = address(0xC09B);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        registry.transferOwnership(newCurator);

        vm.prank(curator);
        registry.transferOwnership(newCurator);
        assertEq(registry.pendingOwner(), newCurator);
        assertEq(registry.owner(), curator);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        registry.acceptOwnership();

        vm.prank(newCurator);
        registry.acceptOwnership();
        assertEq(registry.owner(), newCurator);
        assertEq(registry.pendingOwner(), address(0));

        // Renouncing is disabled so deposit-wallet registration can never be locked out
        vm.prank(newCurator);
        vm.expectRevert(ICoreTokenRegistry.RenounceDisabled.selector);
        registry.renounceOwnership();
    }

    function test_sameCreate2AddressAcrossMainnetAndTestnet() public {
        bytes32 salt = keccak256("elysium-core-token-registry-v1");
        uint256 snap = vm.snapshotState();

        vm.chainId(99901);
        CoreTokenRegistry mainnetReg = new CoreTokenRegistry{salt: salt}(curator);
        address mainnetAddr = address(mainnetReg);
        assertEq(mainnetReg.owner(), curator);
        assertEq(mainnetReg.hypeTokenId(), ElysiumTokenLib.HYPE_MAINNET);
        assertEq(mainnetReg.coreToHyperEvm(0), H_USDC);

        vm.revertToState(snap);

        vm.chainId(99801);
        CoreTokenRegistry testnetReg = new CoreTokenRegistry{salt: salt}(curator);
        address testnetAddr = address(testnetReg);
        assertEq(testnetReg.owner(), curator);
        assertEq(testnetReg.hypeTokenId(), ElysiumTokenLib.HYPE_TESTNET);
        assertEq(testnetReg.coreToHyperEvm(0), TESTNET_H_USDC);

        assertEq(mainnetAddr, testnetAddr);
    }
}
