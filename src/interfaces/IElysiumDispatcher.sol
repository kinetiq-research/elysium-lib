// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EL1Read} from "../libraries/EL1Read.sol";

/**
 * @title IElysiumDispatcher
 * @notice Selector-dispatched HyperCore reads on Elysium at `0x8EF`.
 */
interface IElysiumDispatcher {
    function at(address read, uint64 height, bytes calldata input) external view returns (bytes memory answer);

    function fundingRate(
        uint32 perp
    ) external view returns (EL1Read.Funding memory latest);

    function fundingInfo(
        uint32 perp
    ) external view returns (bytes32 coin, uint64 first, uint64 next, uint64 height);

    function fundingHistory(uint32 perp, uint64 page) external view returns (EL1Read.Funding[] memory);

    function fundingAnchor() external view returns (EL1Read.Anchor memory);
}
