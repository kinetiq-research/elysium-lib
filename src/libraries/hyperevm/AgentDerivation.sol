// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title AgentDerivation
 * @notice Zero-dependency library for deriving Elysium enclave (`elysium-agent/v1`) agent addresses
 *         and shard assignments from public inputs only, in a single `ecrecover` (~3.8k gas).
 *
 * @dev Internal library so HyperEVM contracts (`CoreAccount`) and Elysium contracts (`ElysiumCoreLinked`)
 *      can inline it with zero external calls.
 *
 *      Derivation specification (`elysium-agent/v1`):
 *        - `shard = uint16_be(keccak256(SHARD_TAG || coreAccount)[0:2]) % 32`
 *        - `t = uint256_be(keccak256(preimage)) % N`
 *        - `P_child = P_parent + t * G` via `ecrecover(bytes32(N - mulmod(t, parentX, N)), v, parentX, parentX)`
 */
library AgentDerivation {
    /// @notice secp256k1 group order `n`.
    uint256 internal constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    /// @notice `keccak256("elysium-agent/v1")`.
    bytes32 internal constant DOMAIN_TAG = 0xa837727393fa5aa4d22d0be696a7d8c2f59884dd317faa26063ed29aefdab5db;

    /// @notice `keccak256("elysium-shard/v1")`.
    bytes32 internal constant SHARD_TAG = 0x8541d65595c186c932c5dd78ae360395aacd53742a68cb17f8b6832af0c70ad0;

    /// @notice Total number of enclave seed shards.
    uint16 internal constant NUM_SHARDS = 32;

    /// @notice Exact byte length of the packed `elysium-agent/v1` preimage.
    uint256 internal constant PREIMAGE_LEN = 144;

    error ParentXOutOfRange();
    error ZeroTweak();
    error RecoveryFailed();

    /// @notice Deterministic shard index `[0, 31]` assigned to `coreAccount`.
    function shardFor(
        address coreAccount
    ) internal pure returns (uint16) {
        bytes32 h = keccak256(abi.encodePacked(SHARD_TAG, coreAccount));
        return uint16(uint256(h) >> 240) % NUM_SHARDS;
    }

    /// @notice Constructs the normative 144-byte `elysium-agent/v1` derivation preimage.
    function preimage(
        bytes32 parentX,
        bool parentYOdd,
        uint256 elysiumChainId,
        uint16 shard,
        address elysiumAccount,
        address coreAccount,
        uint32 r,
        uint8 model
    ) internal pure returns (bytes memory out) {
        out = abi.encodePacked(
            DOMAIN_TAG, // 32
            parentYOdd ? bytes1(0x03) : bytes1(0x02), // 1
            parentX, // 32
            elysiumChainId, // 32
            shard, // 2
            elysiumAccount, // 20
            coreAccount, // 20
            r, // 4
            model // 1
        );
        assert(out.length == PREIMAGE_LEN);
    }

    /// @notice Computes `t = keccak256(preimage) mod n`.
    function tweak(
        bytes32 parentX,
        bool parentYOdd,
        uint256 elysiumChainId,
        uint16 shard,
        address elysiumAccount,
        address coreAccount,
        uint32 r,
        uint8 model
    ) internal pure returns (uint256) {
        return uint256(
            keccak256(preimage(parentX, parentYOdd, elysiumChainId, shard, elysiumAccount, coreAccount, r, model))
        ) % N;
    }

    /// @notice Derives the enclave agent address `address(P_parent + t * G)` via `ecrecover`.
    function deriveAgent(
        bytes32 parentX,
        bool parentYOdd,
        uint256 elysiumChainId,
        uint16 shard,
        address elysiumAccount,
        address coreAccount,
        uint32 r,
        uint8 model
    ) internal pure returns (address agent) {
        if (parentX == bytes32(0) || uint256(parentX) >= N) revert ParentXOutOfRange();

        uint256 t = tweak(parentX, parentYOdd, elysiumChainId, shard, elysiumAccount, coreAccount, r, model);
        if (t == 0) revert ZeroTweak();

        uint256 h = N - mulmod(t, uint256(parentX), N);
        agent = ecrecover(bytes32(h), parentYOdd ? 28 : 27, parentX, parentX);
        if (agent == address(0)) revert RecoveryFailed();
    }
}
