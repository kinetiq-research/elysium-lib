// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ICoreTokenRegistry
/// @notice Onchain registry mapping HyperCore `uint32` spot token indices <-> HyperEVM ERC-20 addresses on Elysium.
/// @dev Stores only immutable HyperCore <-> HyperEVM links:
///      - Direct HIP-1 ERC-20s (`tokenInfo(coreToken).evmContract == hyperEvmToken`) are **100% permissionless**
///        to register (HyperCore enforces deployer consent on `evmContract` itself).
///      - `HyperCoreDepositFactory` deposit-wallet entries (`hyperEvmToken != evmContract`) require **both**
///        an onchain CREATE2 factory proof **and** the registry owner's (curator's) authorization, preventing an attacker from using
///        the permissionless deposit factory to wrap someone else's unregistered ERC-20 under a fake Core ticker.
///      HyperEVM <-> Elysium resolution is always performed live via `ElysiumTokenLib`; `coreToElysium` and
///      `elysiumToCore` compose the two. Lookups fail closed: `address(0)`, or `(false, 0)` where an index is returned
///      (explicit `exists` because Circle USDC has index `0`).
interface ICoreTokenRegistry {
    event CoreTokenRegistered(
        uint32 indexed coreToken, address indexed hyperEvmToken, address indexed evmContract, bool isDepositWallet
    );

    error RenounceDisabled();
    error HypeDisallowed(uint32 coreToken);
    error AlreadyRegistered(uint32 coreToken);
    error HyperEvmTokenAlreadyRegistered(address hyperEvmToken);
    error EvmContractAlreadyRegistered(address evmContract);
    error NotLinkedToEvm(uint32 coreToken);
    error NotBridgedDirectToken(uint32 coreToken, address evmContract);
    error InvalidDepositWalletProof(uint32 coreToken, address hyperEvmToken, address evmContract);
    error LengthMismatch(uint256 a, uint256 b);

    function hypeTokenId() external view returns (uint32);
    function depositFactory() external view returns (address);
    function depositBeacon() external view returns (address);

    function coreToHyperEvm(
        uint32 coreToken
    ) external view returns (address);
    function hyperEvmToCore(
        address hyperEvmToken
    ) external view returns (bool exists, uint32 coreToken);
    function evmContractToCore(
        address evmContract
    ) external view returns (bool exists, uint32 coreToken);

    /// @notice The Elysium ERC-20 for a HyperCore token index, or `address(0)` if unregistered or not bridged.
    function coreToElysium(
        uint32 coreToken
    ) external view returns (address);

    /// @notice The HyperCore token index for an Elysium ERC-20, via its HyperEVM token.
    function elysiumToCore(
        address elysiumToken
    ) external view returns (bool exists, uint32 coreToken);

    function predictDepositWallet(
        address underlying,
        uint64 tickerIndex,
        address hyperCoreDeployer
    ) external view returns (address);

    function register(
        uint32 coreToken
    ) external;
    function register(uint32 coreToken, address hyperEvmToken, address finalizer) external;
    function batchRegister(
        uint32[] calldata coreTokens
    ) external;
    function batchRegister(
        uint32[] calldata coreTokens,
        address[] calldata hyperEvmTokens,
        address[] calldata finalizers
    ) external;
}
