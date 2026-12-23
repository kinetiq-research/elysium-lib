// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EL1Read} from "../EL1Read.sol";

/**
 * @title L1Read
 * @notice Zero-dependency HyperEVM native precompile reads used by `CoreAccount` and `HyperCoreBridge`: token EVM
 *         link (`0x80C`) and core-user existence (`0x810`). Addresses and structs come from `EL1Read`.
 *
 * @dev Unlike Elysium's `EL1Read` (which queries `0xE15.readCost`), HyperEVM exposes `0x800`–`0x814` directly as
 *      native node precompiles with no `0xE15` metadata contract, so `EL1Read.read` cannot be used there. Every reader
 *      checks both `success` and non-empty `result` so calls fail closed on chains without the precompile.
 */
library L1Read {
    error PrecompileCallFailed(address precompile);

    function _staticcall(address precompile, bytes memory input) private view returns (bytes memory result) {
        bool success;
        (success, result) = precompile.staticcall(input);
        if (!success || result.length == 0) revert PrecompileCallFailed(precompile);
    }

    /// @notice Lightweight reader for `TokenInfo.evmContract` and `TokenInfo.evmExtraWeiDecimals`
    ///         without decoding the dynamic `name` and `spots[]` fields.
    function tokenEvmLink(
        uint32 token
    ) internal view returns (address evmContract, int8 evmExtraWeiDecimals) {
        bytes memory raw = _staticcall(EL1Read.TOKEN_INFO, abi.encode(token));
        if (raw.length < 0x120) revert PrecompileCallFailed(EL1Read.TOKEN_INFO);
        uint256 tupleOffset;
        uint256 evmWord;
        int256 extraWord;
        assembly {
            tupleOffset := mload(add(raw, 0x20))
        }
        if (tupleOffset < 0x20 || tupleOffset > raw.length - 0x100) {
            revert PrecompileCallFailed(EL1Read.TOKEN_INFO);
        }
        assembly {
            let head := add(add(raw, 0x20), tupleOffset)
            evmWord := mload(add(head, 0x80))
            extraWord := mload(add(head, 0xe0))
        }
        if (evmWord >> 160 != 0 || extraWord < type(int8).min || extraWord > type(int8).max) {
            revert PrecompileCallFailed(EL1Read.TOKEN_INFO);
        }
        evmContract = address(uint160(evmWord));
        evmExtraWeiDecimals = int8(extraWord);
    }

    function coreUserExists(
        address user
    ) internal view returns (bool) {
        return abi.decode(_staticcall(EL1Read.CORE_USER_EXISTS, abi.encode(user)), (bool));
    }
}
