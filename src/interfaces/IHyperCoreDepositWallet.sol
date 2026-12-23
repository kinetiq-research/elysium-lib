// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IHyperCoreDepositWallet
/// @notice HyperCore <> HyperEVM linkage surface: a deposit wallet in the Circle/USDC
///         pattern. The wallet — not the asset — is the HyperCore-linked EVM contract. It is NOT
///         an ERC-20: it escrows the real underlying and wears only the minimal ERC-20
///         mask HyperCore parses — deposits emit `Transfer(recipient, systemAddress,
///         amount)` (Core credits the recipient from its log parsing; no token is
///         minted), and Core->EVM withdrawals arrive as the token's system address
///         calling `transfer(recipient, amount)` on this wallet, which pays out the
///         escrowed underlying. Invariant: wallet escrow == Core circulating (scaled).
/// @dev    Supported underlyings are standard ERC-20s: fixed `decimals` (equal to Core
///         `weiDecimals + evmExtraWeiDecimals`), non-rebasing, no transfer fee or
///         surcharge (the deposit's exact balance-delta check fails closed otherwise),
///         allowance-gated `transferFrom`, no transfer restrictions that could strand
///         the escrow. The wallet does not vet its underlying beyond those checks.
/// @dev    Production precedent: Circle's CoreDepositWallet for USDC on HyperEVM.
///         Core-side supply: HIP-1 genesis parks max supply at the Core-side system
///         address (the deployer's responsibility, not this contract's). Max-supply
///         dev note: any Core spot asset's supply is bounded by HIP-1's u64
///         representation — 2^64 − 1 core wei, ≈184.47B whole tokens at the typical
///         weiDecimals = 8; this wallet's per-deposit bound is the same constraint
///         applied to amounts.
interface IHyperCoreDepositWallet {
    /// @notice Deposit `amount` of the underlying to credit the caller on HyperCore.
    /// @param destinationDex Destination dex on HyperCore (`type(uint32).max` = Core spot).
    function deposit(uint256 amount, uint32 destinationDex) external;

    /// @notice Deposit `amount` of the underlying to credit `recipient` on HyperCore.
    function depositFor(address recipient, uint256 amount, uint32 destinationDex) external;

    /// @notice The escrowed HyperEVM ERC-20 this wallet wraps for Core linkage.
    function underlying() external view returns (address);

    /// @notice The HyperCore token index this wallet is linked to.
    function tickerIndex() external view returns (uint64);
}
