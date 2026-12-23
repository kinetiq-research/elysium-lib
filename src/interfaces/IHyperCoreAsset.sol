// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IHyperCoreAsset
/// @notice Interface for HyperEVM contracts that support linking a HyperCore spot asset
///         to a HyperEVM contract via `finalizeEvmContract` (the contract deployment
///         path, "Path 2"): the linkage finalizer address is stored at the named slot
///         `keccak256("HyperCore deployer")`, which HyperCore reads to authorize the
///         finalizer.
/// @dev    Linking reference: Hyperliquid docs, "HyperCore <> HyperEVM transfers —
///         linking Core and EVM spot assets".
interface IHyperCoreAsset {
    /// @notice The address authorized to finalize the HyperCore <> HyperEVM link
    ///         (stored at `keccak256("HyperCore deployer")`).
    function getHyperCoreDeployer() external view returns (address);
}
