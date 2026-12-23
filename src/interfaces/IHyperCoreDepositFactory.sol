// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IHyperCoreDepositFactory
/// @notice Call surface for the factory that deploys HyperCoreDepositWallet instances
///         as beacon proxies. All wallets share one `UpgradeableBeacon`, so a single
///         admin `upgradeTo` re-points every wallet at a patched implementation — the
///         lever for reacting to a non-backwards-compatible HyperCore L1Read change.
///         Deployment is deterministic (CREATE2): `predictWallet` gives the address up
///         front (for the deploy-first ceremony — predict, `requestEvmContract`, then
///         `createWallet`); `walletFor`/`walletBySalt` report which wallets actually
///         exist and are the only source of truth for which wallets are this factory's.
/// @dev    Supported underlyings are standard ERC-20s: fixed `decimals`, non-rebasing,
///         no transfer fee or surcharge, allowance-gated `transferFrom`, no transfer
///         restrictions. The factory does not vet them; the wallet's exact
///         balance-delta escrow fails closed on a fee, and nothing else is checked.
interface IHyperCoreDepositFactory {
    /// @notice The deployed wallet for `(underlying, tickerIndex, hyperCoreDeployer)`, or `address(0)` if none.
    function walletFor(
        address underlying,
        uint64 tickerIndex,
        address hyperCoreDeployer
    ) external view returns (address);
}
