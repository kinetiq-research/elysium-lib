// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IElysiumBridgeFactory
/// @notice Permissionless deployment and discovery of ElysiumBridgeWallet instances
///         on Elysium. Each wallet binds a native token to the HyperEVM mirror
///         derived from that token's current name, symbol, and decimals.
/// @dev Supported native tokens are standard ERC-20s with fixed `decimals`, `name` and
///      `symbol`, non-rebasing, no transfer fee, allowance-gated `transferFrom` and no
///      transfer restrictions; the factory does not vet them, and a token whose
///      metadata changes derives a different mirror. The registry views
///      (`l2WalletFor`, `expectedL1Mirror`) are the only source of truth for which
///      wallets are this factory's.
/// @dev Wallets deploy as clonable beacon proxies through the local beacon-proxy
///      factory; the pair salt is `keccak256(abi.encode(elysiumToken, l1Mirror))`,
///      independent of the caller, and addresses commit to the constant clone
///      creation code — never to a wallet implementation build. Deployment does
///      not authenticate the mirror on HyperEVM or register the pair with the
///      bridge; those are separate steps.
interface IElysiumBridgeFactory {
    /// @notice Predicted HyperEVM mirror for `elysiumToken`'s current name, symbol, and decimals.
    /// @dev No parent-chain deployment or registration check is performed.
    function expectedL1Mirror(
        address elysiumToken
    ) external view returns (address);
}
