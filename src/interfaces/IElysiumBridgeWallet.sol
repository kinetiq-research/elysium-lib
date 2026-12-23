// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IElysiumBridgeWallet
/// @notice Bridge escrow adapter for a native Elysium ERC-20: the contract registered
///         as the "L2 token" in the Arbitrum gateway router, under the reverse
///         pairing — a dedicated stock `L2CustomGateway` on Elysium,
///         with the parent-chain `L1ReverseCustomGateway` minting/burning the
///         counterpart T'. It is NOT a token: it implements `IArbToken` as an
///         escrow mask — `bridgeMint` RELEASES escrowed native underlying to the
///         deposit recipient (deposits arrive as the native asset, any UI, zero
///         approvals); `bridgeBurn` PULLS native underlying from the withdrawer into
///         escrow (requires the withdrawer's underlying approval to this wallet).
///         Users never hold, see, or wrap anything.
/// @dev    Why this shape: the base L2 gateway's mint/burn path never holds the L2
///         token and reads no balances — it staticcalls `l1Address()`
///         (`_isValidTokenAddress`, both flows) and calls `bridgeMint`/`bridgeBurn`;
///         nothing else. So the adapter needs no ERC-20 state, the stock child-side
///         gateway applies unmodified, and a misconfigured escrow-type child-side
///         gateway registration (e.g. `L2ReverseCustomGateway`) fails closed — it
///         would call ERC-20 transfer functions this contract does not have.
///         Invariant: underlying escrowed here == `totalSupply()` of the parent-chain
///         counterpart T'. Failure semantics: a reverting release leaves the
///         deposit's retryable retryable — delay, not loss.
/// @dev    Supported underlyings are standard ERC-20s: fixed `decimals`, `name` and
///         `symbol` (the mirror is derived from them), non-rebasing, no transfer fee
///         or surcharge, allowance-gated `transferFrom`, no transfer restrictions that
///         could strand the escrow. The wallet does not vet its underlying.
/// @dev    Outbound UX note: generic bridge UIs do not prompt the
///         underlying-approval-to-wallet that `bridgeBurn` needs (burn-model tokens
///         conventionally need no allowance) — first-time withdrawals need an
///         explicit approval step; with a standing approval the vanilla router flow
///         works everywhere.
interface IElysiumBridgeWallet {
    /// @notice The native Elysium ERC-20 this adapter escrows.
    function underlying() external view returns (address);
}
