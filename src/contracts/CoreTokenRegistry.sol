// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ICoreTokenRegistry} from "../interfaces/ICoreTokenRegistry.sol";
import {EL1Read} from "../libraries/EL1Read.sol";
import {ElysiumTokenLib} from "../libraries/ElysiumTokenLib.sol";

/**
 * @title CoreTokenRegistry
 * @notice Hybrid permissionless + curated write-once onchain registry mapping HyperCore `uint32` token indices <->
 *         HyperEVM ERC-20 addresses on Elysium.
 *
 * @dev Architecture:
 * - Deterministic `CREATE2`: deploys to the exact same address on Elysium mainnet (`99901`) and testnet (`99801`)
 *   when given the same initial `curator_` and salt, automatically configuring Circle USDC (`0`), native HYPE
 *   (`150` / `1105`), and Kinetiq's `HyperCoreDepositFactory` from `block.chainid`.
 * - Stores **only** `HyperCore <-> HyperEVM` (permanent once `finalizeEvmContract` executes on HyperCore).
 *   `HyperEVM <-> Elysium` is always resolved dynamically via `ElysiumTokenLib`.
 * - Two registration paths:
 *   1. Direct HIP-1 tokens (`target == info.evmContract`, **permissionless**): requires
 *      `ElysiumTokenLib.hyperEvmToElysium(target) != 0`, proving on Elysium that `evmContract` is a real
 *      bridged ERC-20 and not a HyperEVM deposit wallet. HyperCore itself enforces deployer consent on `target`.
 *   2. `HyperCoreDepositFactory` wallets (`target != info.evmContract`, **curator-gated (`owner()`) + CREATE2-proven**):
 *      requires `msg.sender == owner()` (the curator) AND cryptographically proves
 *      `CREATE2(depositFactory, salt(target, coreToken, finalizer), BeaconProxy(depositBeacon, initialize(...))) == info.evmContract`.
 *      Gating deposit wallets to the curator prevents an attacker from calling the permissionless deposit factory
 *      to wrap someone else's unregistered ERC-20 under a fake Core ticker and squatting `hyperEvmToCore[target]`.
 * - Every entry is write-once and immutable once proven.
 */
contract CoreTokenRegistry is Ownable2Step, ICoreTokenRegistry {
    struct CoreTokenEntry {
        bool exists;
        uint32 coreToken;
    }

    // Verified Circle USDC + CoreDepositWallet addresses
    address internal constant MAINNET_USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address internal constant MAINNET_CIRCLE_DEPOSIT = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    address internal constant TESTNET_USDC = 0x2B3370eE501B4a559b57D449569354196457D8Ab;
    address internal constant TESTNET_CIRCLE_DEPOSIT = 0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206;

    // Verified HyperCoreDepositFactory + UpgradeableBeacon addresses
    address internal constant MAINNET_DEPOSIT_FACTORY = 0x9aD2639eB48FD7dd0f6F310F04aF5A9f7937cf6c;
    address internal constant MAINNET_DEPOSIT_BEACON = 0x14C57681F6454FB8BfC736D39c649C4d9FefE672;
    address internal constant TESTNET_DEPOSIT_FACTORY = 0x3eE2213b911014BF4A38d469205A1D9ea6B4a0f6;
    address internal constant TESTNET_DEPOSIT_BEACON = 0x50F1d3B48c34ef36430f60dD432c4E2bF31ff0E1;

    // Exact 2,204-byte OZ v5 BeaconProxy creationCode embedded in HyperCoreDepositFactory.
    // Mainnet and testnet bytecode are byte-identical except for the 32-byte IPFS CBOR metadata hash (bytes 2161..2192).
    bytes internal constant BP_CREATION_PREFIX =
        hex"60a060405260405161089c38038061089c83398181016040528101906100259190610639565b610035828261007060201b60201c565b8173ffffffffffffffffffffffffffffffffffffffff1660808173ffffffffffffffffffffffffffffffffffffffff168152505050506106e6565b61007f8261016060201b60201c565b8173ffffffffffffffffffffffffffffffffffffffff167f1cf3b03a6cf19fa2baba4df148e9dcabedea7f8a5c07840e207e5c089be95d3e60405160405180910390a25f8151111561014d576101478273ffffffffffffffffffffffffffffffffffffffff16635c60da1b6040518163ffffffff1660e01b8152600401602060405180830381865afa158015610117573d5f803e3d5ffd5b505050506040513d601f19601f8201168201806040525081019061013b9190610693565b826102fb60201b60201c565b5061015c565b61015b61040a60201b60201c565b5b5050565b5f8173ffffffffffffffffffffffffffffffffffffffff163b036101bb57806040517f64ced0ec0000000000000000000000000000000000000000000000000000000081526004016101b291906106cd565b60405180910390fd5b806101ed7fa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d505f1b61044660201b60201c565b5f015f6101000a81548173ffffffffffffffffffffffffffffffffffffffff021916908373ffffffffffffffffffffffffffffffffffffffff1602179055505f8173ffffffffffffffffffffffffffffffffffffffff16635c60da1b6040518163ffffffff1660e01b8152600401602060405180830381865afa158015610276573d5f803e3d5ffd5b505050506040513d601f19601f8201168201806040525081019061029a9190610693565b90505f8173ffffffffffffffffffffffffffffffffffffffff163b036102f757806040517f4c9c8ce30000000000000000000000000000000000000000000000000000000081526004016102ee91906106cd565b60405180910390fd5b5050565b60605f61030e848461044f60201b60201c565b905080801561034a57505f61032761046360201b60201c565b118061034957505f8473ffffffffffffffffffffffffffffffffffffffff163b115b5b156103655761035d61046a60201b60201c565b915050610404565b80156103a857836040517f9996b31500000000000000000000000000000000000000000000000000000000815260040161039f91906106cd565b60405180910390fd5b5f6103b761046360201b60201c565b11156103d0576103cb61048760201b60201c565b610402565b6040517fd6bda27500000000000000000000000000000000000000000000000000000000815260040160405180910390fd5b505b92915050565b5f341115610444576040517fb398979f00000000000000000000000000000000000000000000000000000000815260040160405180910390fd5b565b5f819050919050565b5f805f835160208501865af4905092915050565b5f3d905090565b606060405190503d81523d5f602083013e3d602001810160405290565b6040513d5f823e3d81fd5b5f604051905090565b5f80fd5b5f80fd5b5f73ffffffffffffffffffffffffffffffffffffffff82169050919050565b5f6104cc826104a3565b9050919050565b6104dc816104c2565b81146104e6575f80fd5b50565b5f815190506104f7816104d3565b92915050565b5f80fd5b5f80fd5b5f601f19601f8301169050919050565b7f4e487b71000000000000000000000000000000000000000000000000000000005f52604160045260245ffd5b61054b82610505565b810181811067ffffffffffffffff8211171561056a57610569610515565b5b80604052505050565b5f61057c610492565b90506105888282610542565b919050565b5f67ffffffffffffffff8211156105a7576105a6610515565b5b6105b082610505565b9050602081019050919050565b8281835e5f83830152505050565b5f6105dd6105d88461058d565b610573565b9050828152602081018484840111156105f9576105f8610501565b5b6106048482856105bd565b509392505050565b5f82601f8301126106205761061f6104fd565b5b81516106308482602086016105cb565b91505092915050565b5f806040838503121561064f5761064e61049b565b5b5f61065c858286016104e9565b925050602083015167ffffffffffffffff81111561067d5761067c61049f565b5b6106898582860161060c565b9150509250929050565b5f602082840312156106a8576106a761049b565b5b5f6106b5848285016104e9565b91505092915050565b6106c7816104c2565b82525050565b5f6020820190506106e05f8301846106be565b92915050565b60805161019f6106fd5f395f60bc015261019f5ff3fe608060405261000c61000e565b005b61001e610019610020565b61009a565b565b5f6100296100b9565b73ffffffffffffffffffffffffffffffffffffffff16635c60da1b6040518163ffffffff1660e01b8152600401602060405180830381865afa158015610071573d5f803e3d5ffd5b505050506040513d601f19601f82011682018060405250810190610095919061013e565b905090565b365f80375f80365f845af43d5f803e805f81146100b5573d5ff35b3d5ffd5b5f7f0000000000000000000000000000000000000000000000000000000000000000905090565b5f80fd5b5f73ffffffffffffffffffffffffffffffffffffffff82169050919050565b5f61010d826100e4565b9050919050565b61011d81610103565b8114610127575f80fd5b50565b5f8151905061013881610114565b92915050565b5f60208284031215610153576101526100e0565b5b5f6101608482850161012a565b9150509291505056fea2646970667358221220";
    bytes32 internal constant MAINNET_BP_METADATA_HASH =
        0x4ab9deb5d222673ccf102ce9b737e02c855fca83fa22f4c85daaf45386d85f88;
    bytes32 internal constant TESTNET_BP_METADATA_HASH =
        0xd3ee5d87eaa060857fed40ae869de1ada4a43f9352e8bb266cedbbc6f45e4929;
    bytes internal constant BP_CREATION_SUFFIX = hex"64736f6c634300081a0033";

    bytes4 internal constant WALLET_INITIALIZE_SELECTOR = bytes4(keccak256("initialize(address,uint64,address)"));

    uint32 public immutable override hypeTokenId;
    address public immutable override depositFactory;
    address public immutable override depositBeacon;
    bytes32 internal immutable _bpMetadataHash;

    mapping(uint32 coreToken => address hyperEvmToken) public override coreToHyperEvm;
    mapping(address hyperEvmToken => CoreTokenEntry entry) internal _hyperEvmToCore;
    mapping(address evmContract => CoreTokenEntry entry) internal _evmContractToCore;

    constructor(
        address curator_
    ) Ownable(curator_) {
        bool isTestnet = block.chainid == 99801;
        hypeTokenId = isTestnet ? ElysiumTokenLib.HYPE_TESTNET : ElysiumTokenLib.HYPE_MAINNET;
        depositFactory = isTestnet ? TESTNET_DEPOSIT_FACTORY : MAINNET_DEPOSIT_FACTORY;
        depositBeacon = isTestnet ? TESTNET_DEPOSIT_BEACON : MAINNET_DEPOSIT_BEACON;
        _bpMetadataHash = isTestnet ? TESTNET_BP_METADATA_HASH : MAINNET_BP_METADATA_HASH;

        // Pre-seed Circle native USDC (index 0)
        address usdc = isTestnet ? TESTNET_USDC : MAINNET_USDC;
        address circleDeposit = isTestnet ? TESTNET_CIRCLE_DEPOSIT : MAINNET_CIRCLE_DEPOSIT;
        _record(0, usdc, circleDeposit);
        emit CoreTokenRegistered(0, usdc, circleDeposit, true);
    }

    // --------------------------------------------------------- curator (= owner, OpenZeppelin `Ownable2Step`)

    /// @notice Disabled: without an owner, deposit-wallet tokens could never be registered again in this
    ///         write-once, fixed-address registry. Transfer to a new curator instead (2-step).
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // --------------------------------------------------------- registration

    /// @inheritdoc ICoreTokenRegistry
    /// @dev Minimal 1-arg registration for direct HIP-1 ERC-20s (e.g., KNTQ, uBTC, uETH, PURR).
    ///      Reverts `NotBridgedDirectToken` on deposit-wallet tokens (e.g., EACCAT, MONTRA, GENNY)
    ///      so callers can never accidentally record a deposit wallet as the HyperEVM ERC-20.
    function register(
        uint32 coreToken
    ) external override {
        _register(coreToken, address(0), address(0));
    }

    /// @inheritdoc ICoreTokenRegistry
    /// @dev Full registration for `HyperCoreDepositFactory` tokens (and direct HIP-1 tokens when
    ///      `hyperEvmToken == address(0)` or `== info.evmContract`). Pass `finalizer == address(0)`
    ///      to default to `tokenInfo(coreToken).deployer`.
    function register(uint32 coreToken, address hyperEvmToken, address finalizer) external override {
        _register(coreToken, hyperEvmToken, finalizer);
    }

    /// @inheritdoc ICoreTokenRegistry
    /// @dev Batch 1-arg registration for direct HIP-1 tokens; skips already-registered `coreToken`s.
    function batchRegister(
        uint32[] calldata coreTokens
    ) external override {
        for (uint256 i = 0; i < coreTokens.length; i++) {
            if (coreToHyperEvm[coreTokens[i]] != address(0)) continue;
            _register(coreTokens[i], address(0), address(0));
        }
    }

    /// @inheritdoc ICoreTokenRegistry
    /// @dev Batch registration for deposit-wallet or mixed tokens; skips already-registered `coreToken`s.
    function batchRegister(
        uint32[] calldata coreTokens,
        address[] calldata hyperEvmTokens,
        address[] calldata finalizers
    ) external override {
        if (coreTokens.length != hyperEvmTokens.length) {
            revert LengthMismatch(coreTokens.length, hyperEvmTokens.length);
        }
        if (coreTokens.length != finalizers.length) {
            revert LengthMismatch(coreTokens.length, finalizers.length);
        }
        for (uint256 i = 0; i < coreTokens.length; i++) {
            if (coreToHyperEvm[coreTokens[i]] != address(0)) continue;
            _register(coreTokens[i], hyperEvmTokens[i], finalizers[i]);
        }
    }

    // --------------------------------------------------------- views

    /// @inheritdoc ICoreTokenRegistry
    function hyperEvmToCore(
        address hyperEvmToken
    ) external view override returns (bool exists, uint32 coreToken) {
        CoreTokenEntry memory e = _hyperEvmToCore[hyperEvmToken];
        return (e.exists, e.coreToken);
    }

    /// @inheritdoc ICoreTokenRegistry
    function evmContractToCore(
        address evmContract
    ) external view override returns (bool exists, uint32 coreToken) {
        CoreTokenEntry memory e = _evmContractToCore[evmContract];
        return (e.exists, e.coreToken);
    }

    /// @inheritdoc ICoreTokenRegistry
    function coreToElysium(
        uint32 coreToken
    ) external view override returns (address) {
        address hyperEvmToken = coreToHyperEvm[coreToken];
        return hyperEvmToken == address(0) ? address(0) : ElysiumTokenLib.hyperEvmToElysium(hyperEvmToken);
    }

    /// @inheritdoc ICoreTokenRegistry
    function elysiumToCore(
        address elysiumToken
    ) external view override returns (bool exists, uint32 coreToken) {
        address hyperEvmToken = ElysiumTokenLib.elysiumToHyperEvm(elysiumToken);
        if (hyperEvmToken == address(0)) return (false, 0);
        CoreTokenEntry memory e = _hyperEvmToCore[hyperEvmToken];
        return (e.exists, e.coreToken);
    }

    /// @inheritdoc ICoreTokenRegistry
    function predictDepositWallet(
        address underlying,
        uint64 tickerIndex,
        address hyperCoreDeployer
    ) public view override returns (address) {
        bytes32 salt = keccak256(abi.encode(underlying, tickerIndex, hyperCoreDeployer));
        bytes memory initData =
            abi.encodeWithSelector(WALLET_INITIALIZE_SELECTOR, underlying, tickerIndex, hyperCoreDeployer);
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                BP_CREATION_PREFIX, _bpMetadataHash, BP_CREATION_SUFFIX, abi.encode(depositBeacon, initData)
            )
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), depositFactory, salt, initCodeHash)))));
    }

    // --------------------------------------------------------- internals

    function _register(uint32 coreToken, address hyperEvmToken, address finalizer) internal {
        if (coreToken == hypeTokenId) revert HypeDisallowed(coreToken);
        if (coreToHyperEvm[coreToken] != address(0)) revert AlreadyRegistered(coreToken);

        EL1Read.TokenInfo memory info = EL1Read.tokenInfo(coreToken);
        if (info.evmContract == address(0)) revert NotLinkedToEvm(coreToken);

        address target = hyperEvmToken == address(0) ? info.evmContract : hyperEvmToken;
        bool isDepositWallet = target != info.evmContract;

        if (!isDepositWallet) {
            if (ElysiumTokenLib.hyperEvmToElysium(target) == address(0)) {
                // `target / info.evmContract` is not a bridged ERC-20 on Elysium, so it could be a deposit wallet.
                // Revert to prevent invalid registration.
                revert NotBridgedDirectToken(coreToken, target);
            }
        } else {
            // For deposit wallets, registration is permissioned as anyone can create a deposit wallet for any ERC-20 on HyperEVM, linked to an attacker-controlled HyperCore token
            _checkOwner();
            address effectiveFinalizer = finalizer == address(0) ? info.deployer : finalizer;
            if (predictDepositWallet(target, uint64(coreToken), effectiveFinalizer) != info.evmContract) {
                revert InvalidDepositWalletProof(coreToken, target, info.evmContract);
            }
        }

        _record(coreToken, target, info.evmContract);
        emit CoreTokenRegistered(coreToken, target, info.evmContract, isDepositWallet);
    }

    function _record(uint32 coreToken, address hyperEvmToken, address evmContract) internal {
        if (_hyperEvmToCore[hyperEvmToken].exists) revert HyperEvmTokenAlreadyRegistered(hyperEvmToken);
        if (_evmContractToCore[evmContract].exists) revert EvmContractAlreadyRegistered(evmContract);

        coreToHyperEvm[coreToken] = hyperEvmToken;
        _hyperEvmToCore[hyperEvmToken] = CoreTokenEntry({exists: true, coreToken: coreToken});
        _evmContractToCore[evmContract] = CoreTokenEntry({exists: true, coreToken: coreToken});
    }
}
