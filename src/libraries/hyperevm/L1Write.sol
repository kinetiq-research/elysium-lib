// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ICoreWriter
/// @notice HyperEVM system contract interface at `0x3333333333333333333333333333333333333333`.
interface ICoreWriter {
    function sendRawAction(
        bytes calldata data
    ) external;
}

/**
 * @title L1Write
 * @notice Zero-dependency HyperEVM `CoreWriter` (`0x3333...3333`) library: action IDs, the raw payload encoding
 *         (`encodeAction`), and typed senders for the actions HyperEVM contracts in this repo send themselves
 *         (`sendSpot` 6, `sendAddApiWallet` 9, `sendAsset` 13). Any other action is
 *         `encodeAction(id, abi.encode(...))` passed to `CoreWriter.sendRawAction`.
 *
 * @dev Security note on Action ID 9 (`addApiWallet`): HyperLiquid treats an empty name (`""`) as replacing the
 *      account's main API wallet/agent. `sendAddApiWallet` rejects empty names (`EmptyApiWalletName`) so callers
 *      cannot accidentally hijack the main agent.
 */
library L1Write {
    /// @notice HyperEVM CoreWriter system contract address.
    address internal constant CORE_WRITER = 0x3333333333333333333333333333333333333333;

    /// @notice Encoding version prefix required by CoreWriter (`0x01`).
    uint8 internal constant ENCODING_VERSION = 1;

    /// @notice CoreWriter `sendAsset` DEX sentinels: default perp DEX (`0`) and spot (`type(uint32).max`).
    uint32 internal constant PERP_DEX = 0;
    uint32 internal constant SPOT_DEX = type(uint32).max;

    // --------------------------------------------------------- CoreWriter action IDs

    uint24 internal constant ACTION_LIMIT_ORDER = 1;
    uint24 internal constant ACTION_VAULT_TRANSFER = 2;
    uint24 internal constant ACTION_TOKEN_DELEGATE = 3;
    uint24 internal constant ACTION_STAKING_DEPOSIT = 4;
    uint24 internal constant ACTION_STAKING_WITHDRAW = 5;
    uint24 internal constant ACTION_SPOT_SEND = 6;
    uint24 internal constant ACTION_USD_CLASS_TRANSFER = 7;
    uint24 internal constant ACTION_FINALIZE_EVM_CONTRACT = 8;
    uint24 internal constant ACTION_ADD_API_WALLET = 9;
    uint24 internal constant ACTION_CANCEL_BY_OID = 10;
    uint24 internal constant ACTION_CANCEL_BY_CLOID = 11;
    uint24 internal constant ACTION_APPROVE_BUILDER_FEE = 12;
    uint24 internal constant ACTION_SEND_ASSET = 13;
    uint24 internal constant ACTION_BORROW_LEND = 15;
    uint24 internal constant ACTION_SET_ABSTRACTION = 16;
    uint24 internal constant ACTION_OUTCOME_OPERATION = 17;

    // --------------------------------------------------------- errors

    error EmptyApiWalletName();

    // --------------------------------------------------------- encoding

    /// @notice Encodes `version(1) || actionId(uint24 BE) || data` for `CoreWriter.sendRawAction`.
    /// @dev Use with `CoreAccount.execute(CORE_WRITER, 0, abi.encodeCall(ICoreWriter.sendRawAction, (payload)))`
    ///      for actions that have no typed sender below.
    function encodeAction(uint24 actionId, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodePacked(ENCODING_VERSION, actionId, data);
    }

    function _send(uint24 actionId, bytes memory actionData) private {
        ICoreWriter(CORE_WRITER).sendRawAction(encodeAction(actionId, actionData));
    }

    // --------------------------------------------------------- typed senders

    /// @notice Action ID 6: Spot send `(destination, token, _wei)`.
    /// @dev Also used to bridge spot tokens from HyperCore back to HyperEVM by setting `destination = systemAddress`.
    function sendSpot(address destination, uint64 token, uint64 _wei) internal {
        _send(ACTION_SPOT_SEND, abi.encode(destination, token, _wei));
    }

    /// @notice Action ID 9: Add named API wallet `(wallet, name)`.
    /// @dev Reverts `EmptyApiWalletName` if `name` is empty so callers never replace the main API wallet by mistake.
    function sendAddApiWallet(address wallet, string memory name) internal {
        if (bytes(name).length == 0) revert EmptyApiWalletName();
        _send(ACTION_ADD_API_WALLET, abi.encode(wallet, name));
    }

    /// @notice Action ID 13: Send asset `(destination, subAccount, sourceDex, destinationDex, token, _wei)`.
    /// @dev Pass `subAccount = address(0)` when sending from the master account; use `SPOT_DEX` / `PERP_DEX`.
    function sendAsset(
        address destination,
        address subAccount,
        uint32 sourceDex,
        uint32 destinationDex,
        uint64 token,
        uint64 _wei
    ) internal {
        _send(ACTION_SEND_ASSET, abi.encode(destination, subAccount, sourceDex, destinationDex, token, _wei));
    }
}
