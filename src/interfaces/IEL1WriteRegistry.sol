// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IEL1WriteRegistry
 * @notice User-facing interface for Elysium's `EL1WriteRegistry` precompile at `0x0000...3335`.
 * @dev Holds everything shared across every `EL1Write` lane (`0x3333` canonical, `0x3334` attested):
 *      - HyperCore account links (`setLink`, `advanceHighestR`, `linkOf`, `encodeLink`)
 *      - Callback cost quoting & pricing parameters (`callbackCost`, `callbackCostOf`, `fillCallbackCost`, ...)
 *      - Lane discovery (`lanes`, `isLane`) and chain-wide hand-off records (`handOffOf`)
 *      Chain-owner admin setters are omitted.
 */
interface IEL1WriteRegistry {
    // --------------------------------------------------------- events

    event LinkSet(address indexed account, uint256 previous, uint256 link);
    event HighestRAdvanced(address indexed account, uint32 previous, uint32 highestR);

    // --------------------------------------------------------- errors

    error IndexNotMonotonic(uint32 proposed, uint32 current);
    error LinkNotSet(address account);
    error LinkCoreAccountZero(uint256 link);
    error LinkEpochOutOfRange(uint256 link);

    // --------------------------------------------------------- account link (shared across lanes)

    function linkOf(
        address account
    ) external view returns (uint256 link);
    function setLink(
        uint256 link
    ) external;
    function advanceHighestR(
        uint32 highestR
    ) external;
    function encodeLink(uint32 epoch, uint32 highestR, address core) external pure returns (uint256 link);

    // --------------------------------------------------------- callback pricing & quotes

    /// @notice Cost in wei of one **scalar** verdict copy declaring `gasLimit` at `gasPrice` right now.
    function callbackCost(uint64 gasLimit, uint64 gasPrice) external view returns (uint256 cost);

    /// @notice Cost in wei of one verdict copy for `action` (scalar or batch) declaring `gasLimit` at `gasPrice`.
    function callbackCostOf(
        bytes calldata action,
        uint64 gasLimit,
        uint64 gasPrice
    ) external view returns (uint256 cost);

    /// @notice Cost in wei of one **fill** verdict copy declaring `fillGasLimit` at `gasPrice` right now.
    function fillCallbackCost(uint64 fillGasLimit, uint64 gasPrice) external view returns (uint256 cost);

    function maxCallbackGas() external view returns (uint64 max);
    function minCallbackGas() external view returns (uint64 min);
    function callbackBaseGas() external view returns (uint64 baseGas);
    function callbackGasPerByte() external view returns (uint64 gasPerByte);
    function callbackDispatcherReserve() external view returns (uint64 reserve);
    function minCallbackGasPrice() external view returns (uint256 price);
    function callbackCollector() external view returns (address collector);

    // --------------------------------------------------------- lanes & hand-off views

    function leaseOperator() external view returns (address);
    function lanes() external view returns (address[] memory);
    function isLane(
        address emitter
    ) external view returns (bool);
    function handOffOf(
        bytes32 predecessor
    ) external view returns (bytes32 successor, bytes32 finalRecordHash);
}
