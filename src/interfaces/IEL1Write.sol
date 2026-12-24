// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IEL1Write
 * @notice User-facing interface for Elysium's `EL1Write` precompile lanes at
 *         `0x0000...3333` (canonical lane) and `0x0000...3334` (attested lane).
 * @dev Shared settings (account links, callback cost quotes, pricing parameters) live on
 *      `IEL1WriteRegistry` at `0x0000...3335`. Chain-owner, lease-operator, and collector-only
 *      methods that application contracts do not call are omitted.
 */
interface IEL1Write {
    // --------------------------------------------------------- structs

    /// @notice Per-intent emission options (`emitIntentWithOptions` selector `0x06972d5e`).
    /// @dev `callbackTo` must be `msg.sender` or `address(0)` (`CallbackNotToCaller`).
    ///      `maxVerdictFee` and `maxFillFee` are deducted from `callbackBalanceOf` at emit time and added
    ///      to `callbackRefundableOf` (outstanding unsettled charges held by the collector). After delivery,
    ///      the collector settles by crediting unused HYPE back to `callbackBalanceOf` (withdrawable via
    ///      `withdrawCallbacks`) and reducing `callbackRefundableOf` by `refunded + retired`.
    struct IntentOptions {
        uint8 confirmations;
        address callbackTo;
        uint64 callbackGasLimit;
        uint64 callbackGasPrice;
        uint64 callbackPriorityFee;
        uint256 maxVerdictFee;
        uint256 maxFillFee;
        bool blocking;
        uint8 maxFills;
        uint64 fillGasLimit;
        uint64 minFillNotional;
        uint8 addFills;
    }

    struct OrderElem {
        uint32 asset;
        bool isBuy;
        uint64 limitPx;
        uint64 sz;
        bool reduceOnly;
        uint8 tif;
        uint128 cloid;
    }

    /// @notice 8-word batch modify element (no per-element deadline; use `batchModifyWithDeadline` for batch expiry).
    struct ModifyElem {
        uint128 targetCloid;
        uint32 asset;
        bool isBuy;
        uint64 limitPx;
        uint64 sz;
        bool reduceOnly;
        uint8 tif;
        uint128 cloid;
    }

    // --------------------------------------------------------- events

    event Intent(
        address indexed account,
        bytes32 indexed intentId,
        uint256 link,
        uint256 flags,
        bytes32 submitter,
        bytes32 txHash,
        address origin,
        uint64 nonce,
        bytes payload
    );
    event CallbackRequested(
        bytes32 indexed intentId,
        address to,
        uint64 gas,
        uint128 pricePerGas,
        uint128 priorityFeePerGas,
        uint256 maxVerdictFee,
        uint64 verdictOverheadGas,
        uint64 fillOverheadGas
    );
    event FillsRequested(
        bytes32 indexed intentId, uint8 maxFills, uint64 fillGas, uint64 minFillNotional, uint256 maxFillFee
    );
    event FillsAdded(bytes32 indexed intentId, uint8 addFills, uint8 elements, uint64 fillGas, uint256 maxFillFee);
    event CallbackEscrowFunded(address indexed account, address indexed funder, uint256 amount, uint256 balance);
    event CallbackEscrowReserved(address indexed account, uint256 amount, uint256 balance);
    event CallbackEscrowWithdrawn(address indexed account, address indexed to, uint256 amount, uint256 balance);
    event CallbackEscrowRefunded(
        address indexed account, uint256 refunded, uint256 retired, uint256 balance, uint256 refundable
    );
    event SubmitterDeclared(address indexed account, bytes32 instance, uint64 notBeforeParent);

    // --------------------------------------------------------- errors

    error BatchCount(uint256 count, uint64 max);
    error BatchLengthMismatch(uint256 have, uint256 want);
    error LinkNotSet(address account);
    error ConfirmationsTooDeep(uint8 confirmations, uint8 max);
    error CallbackGasRequired(address to);
    error CallbackDestinationRequired(uint64 gas);
    error CallbackFeeRequired(address to);
    error CallbackFeeNotRequested(uint256 maxVerdictFee);
    error CallbackNotToCaller(address to, address caller);
    error FillsNeedCallback(uint8 maxFills);
    error AddFillsNeedCallback(uint8 addFills);
    error FillGasRequired(uint8 maxFills, uint8 addFills);
    error FillGasNotRequested(uint64 fillGasLimit);
    error FillNotionalNeedsFills(uint64 minFillNotional);
    error FillGasTooLow(uint64 declared, uint64 minimum);
    error FillGasTooHigh(uint64 requested, uint64 max);
    error FillsBelowElements(uint8 maxFills, uint256 count);
    error AddFillsNeedModify(uint24 actionId);
    error AddFillsElements(uint256 count);
    error FillsNeedOrder(uint24 actionId);
    error FillFeeRequired(uint8 maxFills, uint8 addFills);
    error FillFeeNotRequested(uint256 maxFillFee);
    error CallbackGasPriceNotRequested(uint64 callbackGasPrice);
    error CallbackPriorityFeeAboveGasPrice(uint64 priorityFee, uint64 gasPrice);
    error VerdictFeeTooLow(uint256 fee, uint256 minimum);
    error FillFeeTooLow(uint256 fee, uint256 minimum);
    error CallbackGasTooHigh(uint64 requested, uint64 max);
    error CallbackGasTooLow(uint64 declared, uint64 minimum);
    error CallbackGasPriceBelowFloor(uint64 price, uint256 floor);
    error CallbackEscrowInsufficient(uint256 have, uint256 want);
    error CallbackEscrowOverflow(address account, uint256 balance, uint256 refundable);
    error CallbackPriceOverflow(uint256 pricePerGas);
    error CallbackOverheadOverflow(uint256 overheadGas);
    error CallbackCollectorUnset();
    error NotBeforeNotInFuture(uint64 notBeforeParent, uint64 parentBlockNumber);
    error InstanceNotAdmitted(bytes32 instance);
    error MalformedAction(string reason);
    error SubmitterNotSet(address account);
    error EmitInContractTx();
    error RetryableTooOld(bytes32 ticketId, uint64 age, uint64 maxAge);
    error ZeroRecipient();
    error SlotOriginZero(uint64 nonce);

    // --------------------------------------------------------- intent emission

    function emitIntent(
        bytes calldata action
    ) external returns (bytes32 intentId);
    function emitIntentWithConfirmations(
        bytes calldata action,
        uint8 confirmations
    ) external returns (bytes32 intentId);
    function emitIntentWithOptions(
        bytes calldata action,
        IntentOptions calldata options
    ) external payable returns (bytes32 intentId);

    function batchCancelByCloid(
        uint32[] calldata assets,
        uint128[] calldata cloids
    ) external returns (bytes32 intentId);
    function batchCancelByOid(uint32[] calldata assets, uint64[] calldata oids) external returns (bytes32 intentId);
    function batchPlace(
        OrderElem[] calldata orders
    ) external returns (bytes32 intentId);
    function batchModify(
        ModifyElem[] calldata modifies
    ) external returns (bytes32 intentId);
    function batchPlaceWithDeadline(
        uint64 expiresAfter,
        OrderElem[] calldata orders
    ) external returns (bytes32 intentId);
    function batchModifyWithDeadline(
        uint64 expiresAfter,
        ModifyElem[] calldata modifies
    ) external returns (bytes32 intentId);

    // --------------------------------------------------------- encoding & derivation views

    function encodeBatchCancelByCloid(
        uint32[] calldata assets,
        uint128[] calldata cloids
    ) external pure returns (bytes memory payload);
    function encodeBatchCancelByOid(
        uint32[] calldata assets,
        uint64[] calldata oids
    ) external pure returns (bytes memory payload);
    function encodeBatchLimitOrder(
        OrderElem[] calldata orders
    ) external pure returns (bytes memory payload);
    function encodeBatchModify(
        ModifyElem[] calldata modifies
    ) external pure returns (bytes memory payload);
    function encodeBatchLimitOrderDeadline(
        uint64 expiresAfter,
        OrderElem[] calldata orders
    ) external pure returns (bytes memory payload);
    function encodeBatchModifyDeadline(
        uint64 expiresAfter,
        ModifyElem[] calldata modifies
    ) external pure returns (bytes memory payload);

    function withConfirmations(uint256 flags, uint8 confirmations) external pure returns (uint256);
    function withBlocking(uint256 flags, bool blocking) external pure returns (uint256);
    function nextIntentId(address account, bytes calldata action) external view returns (bytes32 intentId);
    function cloidFor(
        bytes32 intentId
    ) external pure returns (uint128 cloid);

    // --------------------------------------------------------- callback escrow

    /// @notice Credits `msg.value` to `account`'s available escrow (`callbackBalanceOf`).
    function fundCallbacks(
        address account
    ) external payable;

    /// @notice Withdraws `amount` HYPE from `msg.sender`'s available escrow (`callbackBalanceOf`).
    /// @dev Only uncharged balance (including refunds already settled by the collector) is withdrawable;
    ///      outstanding charges tracked in `callbackRefundableOf` cannot be withdrawn directly.
    function withdrawCallbacks(
        uint256 amount
    ) external;

    /// @notice Available, uncharged HYPE escrow for `account` on this lane.
    /// @dev Drawn from on emit, credited back when the collector settles unused callback fees, and
    ///      withdrawable via {withdrawCallbacks}.
    function callbackBalanceOf(
        address account
    ) external view returns (uint256 balance);

    /// @notice Outstanding, unsettled callback charges for `account` currently held by the collector.
    /// @dev Increases when fees are reserved at emit and decreases on collector settlement (as unused HYPE
    ///      is refunded back into {callbackBalanceOf} and spent fees are retired). Not directly withdrawable.
    function callbackRefundableOf(
        address account
    ) external view returns (uint256 refundable);

    // --------------------------------------------------------- submitter lease (per lane)

    function declareSubmitter(bytes32 instance, uint64 notBeforeParent) external;
    function FOLLOW_OPERATOR() external pure returns (bytes32);
    function followOperator(
        uint64 notBeforeParent
    ) external;
    function followsOperator(
        address account
    ) external view returns (bool);
    function submitterInForce(
        address account
    ) external view returns (bytes32 instance);
    function submitterOf(
        address account
    ) external view returns (bytes32 inForce, bytes32 pending, uint64 notBeforeParent);
}
