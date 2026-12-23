// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IEL1Read
 * @notice User-facing interface for Elysium's `EL1Read` oracle metadata precompile at `0xE15`.
 */
interface IEL1Read {
    error NotPinned();
    error NotAvailable(uint64 at);
    error EL1ReadUnavailable(uint8 reason);
    error EL1ReadNoValue();
    error NotLive(uint8 status, uint64 coreAgeMs);

    function readCost(
        address read,
        uint64 inputLen,
        uint64 outputLen
    ) external view returns (uint64 gas, uint64 calldataGas);

    function coreBlock(
        uint64 pinsAgo
    ) external view returns (uint64 height, uint64 timestampMs, uint64 pinnedAt, uint64 pinnedBlock, uint64 epoch);

    function coreBlockAt(
        uint64 at
    ) external view returns (uint64 height, uint64 timestampMs, uint64 pinnedAt, uint64 pinnedBlock, uint64 epoch);

    function status()
        external
        view
        returns (
            uint8 status,
            uint8 reason,
            uint64 since,
            uint64 coreHeight,
            uint64 coreTimeMs,
            uint64 blocksSincePin,
            uint64 coreAgeMs,
            uint64 epoch
        );

    function requireLive(
        uint64 maxCoreAgeMs
    ) external view returns (uint64 coreHeight, uint64 coreTimeMs);

    function blockTimeMs() external view returns (uint64 timeMs);
}
