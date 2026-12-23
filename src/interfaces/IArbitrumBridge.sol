// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal Arbitrum Nitro token-bridge interfaces used by Elysium contracts and `ElysiumTokenLib`.
/// @dev Inlined with zero external dependencies so consumers never hit OpenZeppelin v4/v5 conflicts.

interface IL2GatewayRouter {
    function getGateway(
        address l1Token
    ) external view returns (address);
}

interface ITokenGateway {
    function calculateL2TokenAddress(
        address l1Token
    ) external view returns (address);
}

interface IArbToken {
    function l1Address() external view returns (address);
}

interface IBeaconProxyFactory {
    function calculateExpectedAddress(address user, bytes32 userSalt) external view returns (address);
}

/// @notice Minimal Arbitrum Nitro parent-chain `Bridge` interface for Outbox caller authentication.
interface IBridge {
    function activeOutbox() external view returns (address);
}

/// @notice Minimal Arbitrum Nitro parent-chain `Outbox` interface for L2 sender authentication.
interface IOutbox {
    function l2ToL1Sender() external view returns (address);
}

/// @notice Minimal Arbitrum Nitro parent-chain `Inbox` interface for L1 -> L2 retryables.
/// @dev `unsafeCreateRetryableTicket` avoids aliasing refund addresses when the same address has code on both chains.
interface IInbox {
    function unsafeCreateRetryableTicket(
        address to,
        uint256 l2CallValue,
        uint256 maxSubmissionCost,
        address excessFeeRefundAddress,
        address callValueRefundAddress,
        uint256 gasLimit,
        uint256 maxFeePerGas,
        bytes calldata data
    ) external payable returns (uint256);
}

/// @notice Minimal Arbitrum Nitro parent-chain `L1GatewayRouter` interface for L1 -> L2 ERC-20 deposits.
interface IL1GatewayRouter {
    function getGateway(
        address l1Token
    ) external view returns (address);

    function outboundTransferCustomRefund(
        address _token,
        address _refundTo,
        address _to,
        uint256 _amount,
        uint256 _maxGas,
        uint256 _gasPriceBid,
        bytes calldata _data
    ) external payable returns (bytes memory);
}

/// @notice Minimal Arbitrum Nitro child-chain `ArbSys` precompile (`0x64`) interface for L2 -> L1 messages.
interface IArbSys {
    function sendTxToL1(address destination, bytes calldata data) external payable returns (uint256);
}
