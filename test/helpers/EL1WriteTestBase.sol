// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {EL1Actions} from "../../src/libraries/el1write/EL1Actions.sol";
import {EL1Write} from "../../src/libraries/el1write/EL1Write.sol";
import {VerdictLib} from "../../src/libraries/el1write/VerdictLib.sol";
import {IEL1Write} from "../../src/interfaces/IEL1Write.sol";
import {IEL1WriteRegistry} from "../../src/interfaces/IEL1WriteRegistry.sol";
import {
    IEL1WriteVerdictReceiver,
    IEL1WriteBatchVerdictReceiver,
    IEL1WriteFillReceiver
} from "../../src/interfaces/IEL1WriteCallback.sol";

/**
 * @title MockEL1WriteRegistry
 * @notice Faithful Foundry stand-in for Elysium's `EL1WriteRegistry` precompile at `0x3335`.
 */
/// @dev `Intent` log `flags` word layout: confirmation depth in bits 0-6, blocking barrier in bit 7.
uint256 constant FLAGS_DEPTH_MASK = 0x7f;
uint256 constant FLAGS_BLOCKING = 0x80;

/// @dev The precompile's `intentId`. Needs `txHash`, which contracts cannot read, so it lives in the mock.
function deriveIntentId(
    uint256 chainId,
    address emitter,
    address account,
    bytes32 txHash,
    bytes32 payloadDigest,
    uint32 occurrence
) pure returns (bytes32) {
    return keccak256(
        abi.encodePacked(
            keccak256("elysium-intent-id/v1"), chainId, emitter, account, txHash, payloadDigest, occurrence
        )
    );
}

contract MockEL1WriteRegistry is IEL1WriteRegistry {
    uint64 public constant DEFAULT_MIN_CALLBACK_GAS = 25_000;
    uint64 public constant DEFAULT_MAX_CALLBACK_GAS = 1_000_000;
    uint64 public constant DEFAULT_CALLBACK_BASE_GAS = 38_000;
    uint64 public constant DEFAULT_CALLBACK_GAS_PER_BYTE = 17;
    uint64 public constant DEFAULT_DISPATCHER_RESERVE = 100_000;
    uint256 public constant DEFAULT_MIN_CALLBACK_GAS_PRICE = 1 gwei;
    address public constant DEFAULT_CALLBACK_COLLECTOR = address(0xC011EC7);

    uint256 internal constant SCALAR_CALLDATA_BYTES = 324;
    uint256 internal constant FILL_CALLDATA_BYTES = 388;

    uint64 private _minCallbackGas;
    uint64 private _maxCallbackGas;
    uint64 private _callbackBaseGas;
    uint64 private _callbackGasPerByte;
    uint64 private _dispatcherReserve;
    uint256 private _minCallbackGasPrice;
    address private _callbackCollector;
    bool private _collectorExplicitlyCleared;
    address private _leaseOperator;

    mapping(address => uint256) private _links;
    mapping(bytes32 => bytes32) private _handOffSuccessor;
    mapping(bytes32 => bytes32) private _handOffHash;

    // --------------------------------------------------------- test setters

    function setCallbackPricing(
        uint64 minGas_,
        uint64 maxGas_,
        uint64 baseGas_,
        uint64 gasPerByte_,
        uint256 minGasPrice_
    ) external {
        _minCallbackGas = minGas_;
        _maxCallbackGas = maxGas_;
        _callbackBaseGas = baseGas_;
        _callbackGasPerByte = gasPerByte_;
        _minCallbackGasPrice = minGasPrice_;
    }

    function setCallbackCollector(
        address collector_
    ) external {
        _callbackCollector = collector_;
        _collectorExplicitlyCleared = collector_ == address(0);
    }

    // --------------------------------------------------------- account links

    function linkOf(
        address account
    ) external view override returns (uint256) {
        return _links[account];
    }

    function setLink(
        uint256 link
    ) external override {
        if ((link >> 224) != 0) revert LinkEpochOutOfRange(link);
        address nextCore = address(uint160(link));
        if (nextCore == address(0)) revert LinkCoreAccountZero(link);

        uint256 prev = _links[msg.sender];
        (, uint32 prevR, address prevCore) = EL1Write.decodeLink(prev);
        uint32 nextR = uint32(link >> 160);

        if (prev != 0) {
            if (nextR < prevR) revert IndexNotMonotonic(nextR, prevR);
            if (prevCore != address(0) && nextCore != prevCore && nextR == prevR) {
                revert IndexNotMonotonic(nextR, prevR);
            }
        }
        _links[msg.sender] = link;
        emit LinkSet(msg.sender, prev, link);
    }

    function advanceHighestR(
        uint32 highestR
    ) external override {
        uint256 prev = _links[msg.sender];
        if (prev == 0 || address(uint160(prev)) == address(0)) revert LinkNotSet(msg.sender);
        (uint32 epoch, uint32 prevR, address core) = EL1Write.decodeLink(prev);
        if (highestR <= prevR) revert IndexNotMonotonic(highestR, prevR);
        _links[msg.sender] = EL1Write.encodeLink(epoch, highestR, core);
        emit HighestRAdvanced(msg.sender, prevR, highestR);
    }

    function encodeLink(uint32 epoch, uint32 highestR, address core) external pure override returns (uint256) {
        return EL1Write.encodeLink(epoch, highestR, core);
    }

    // --------------------------------------------------------- callback pricing & quotes

    function callbackCost(uint64 gasLimit, uint64 gasPrice) public view override returns (uint256) {
        return _copyCost(gasLimit, gasPrice, SCALAR_CALLDATA_BYTES);
    }

    function callbackCostOf(
        bytes calldata action,
        uint64 gasLimit,
        uint64 gasPrice
    ) public view override returns (uint256) {
        return _copyCost(gasLimit, gasPrice, _verdictCalldataBytes(action));
    }

    function fillCallbackCost(uint64 fillGasLimit, uint64 gasPrice) public view override returns (uint256) {
        return _copyCost(fillGasLimit, gasPrice, FILL_CALLDATA_BYTES);
    }

    function maxCallbackGas() public view override returns (uint64) {
        return _maxCallbackGas == 0 ? DEFAULT_MAX_CALLBACK_GAS : _maxCallbackGas;
    }

    function minCallbackGas() public view override returns (uint64) {
        return _minCallbackGas == 0 ? DEFAULT_MIN_CALLBACK_GAS : _minCallbackGas;
    }

    function callbackBaseGas() public view override returns (uint64) {
        return _callbackBaseGas == 0 ? DEFAULT_CALLBACK_BASE_GAS : _callbackBaseGas;
    }

    function callbackGasPerByte() public view override returns (uint64) {
        return _callbackGasPerByte == 0 ? DEFAULT_CALLBACK_GAS_PER_BYTE : _callbackGasPerByte;
    }

    function callbackDispatcherReserve() external view override returns (uint64) {
        return _dispatcherReserve == 0 ? DEFAULT_DISPATCHER_RESERVE : _dispatcherReserve;
    }

    function minCallbackGasPrice() public view override returns (uint256) {
        return _minCallbackGasPrice == 0 ? DEFAULT_MIN_CALLBACK_GAS_PRICE : _minCallbackGasPrice;
    }

    function callbackCollector() public view override returns (address) {
        if (_collectorExplicitlyCleared) return address(0);
        return _callbackCollector == address(0) ? DEFAULT_CALLBACK_COLLECTOR : _callbackCollector;
    }

    // --------------------------------------------------------- lanes & hand-off views

    function leaseOperator() external view override returns (address) {
        return _leaseOperator;
    }

    function lanes() external pure override returns (address[] memory out) {
        out = new address[](2);
        out[0] = EL1Write.CANONICAL_ADDRESS;
        out[1] = EL1Write.ATTESTED_ADDRESS;
    }

    function isLane(
        address emitter
    ) external pure override returns (bool) {
        return emitter == EL1Write.CANONICAL_ADDRESS || emitter == EL1Write.ATTESTED_ADDRESS;
    }

    function handOffOf(
        bytes32 predecessor
    ) external view override returns (bytes32 successor, bytes32 finalRecordHash) {
        return (_handOffSuccessor[predecessor], _handOffHash[predecessor]);
    }

    // --------------------------------------------------------- internals

    function _copyCost(uint64 gasLimit, uint64 gasPrice, uint256 calldataBytes) private view returns (uint256) {
        uint256 linear = uint256(callbackBaseGas()) + uint256(callbackGasPerByte()) * calldataBytes;
        uint256 floorOverhead = 25_000 + 32 * calldataBytes;
        uint256 overhead = linear > floorOverhead ? linear : floorOverhead;
        return (uint256(gasLimit) + overhead) * uint256(gasPrice);
    }

    function _verdictCalldataBytes(
        bytes calldata action
    ) private pure returns (uint256) {
        if (action.length < 4) return SCALAR_CALLDATA_BYTES;
        uint24 id = (uint24(uint8(action[1])) << 16) | (uint24(uint8(action[2])) << 8) | uint24(uint8(action[3]));
        bool isBatch = id >= EL1Actions.BATCH_CANCEL_BY_CLOID && id <= EL1Actions.BATCH_MODIFY_DEADLINE;
        if (!isBatch) return SCALAR_CALLDATA_BYTES;
        uint256 count = EL1Actions.MAX_BATCH_ELEMENTS;
        if (action.length >= 36) {
            uint256 raw = uint256(bytes32(action[4:36]));
            if (raw >= 1 && raw <= EL1Actions.MAX_BATCH_ELEMENTS) count = raw;
        }
        return 548 + 128 * count;
    }
}

/**
 * @title MockEL1Write
 * @notice Faithful Foundry stand-in for Elysium's `EL1Write` precompile lanes (`0x3333` & `0x3334`).
 */
contract MockEL1Write is IEL1Write {
    bytes32 public constant FOLLOW_OPERATOR_SENTINEL = bytes32(type(uint256).max);

    struct SubmitterSlot {
        bytes32 inForce;
        bytes32 pending;
        uint64 notBeforeParent;
        bool initialized;
    }

    bytes32 private _mockTxHash;
    bytes32 private _operatorSubmitter;

    mapping(address => SubmitterSlot) private _submitters;
    mapping(address => uint256) private _callbackBalances;
    mapping(address => uint256) private _callbackRefundable;
    mapping(bytes32 => uint32) private _occurrences;

    // --------------------------------------------------------- test setters

    function setMockTxHash(
        bytes32 txHash_
    ) external {
        _mockTxHash = txHash_;
    }

    function setOperatorSubmitter(
        bytes32 instance_
    ) external {
        _operatorSubmitter = instance_;
    }

    // --------------------------------------------------------- intent emission

    function emitIntent(
        bytes calldata action
    ) external override returns (bytes32 intentId) {
        (intentId,) = _emitOneMemory(msg.sender, action, 0);
    }

    function emitIntentWithConfirmations(
        bytes calldata action,
        uint8 confirmations
    ) external override returns (bytes32 intentId) {
        uint256 flags = withConfirmations(0, confirmations);
        (intentId,) = _emitOneMemory(msg.sender, action, flags);
    }

    function emitIntentWithOptions(
        bytes calldata action,
        IntentOptions calldata options
    ) external payable override returns (bytes32 intentId) {
        if (msg.value > 0) {
            uint256 funded = _callbackBalances[msg.sender] + msg.value;
            _callbackBalances[msg.sender] = funded;
            emit CallbackEscrowFunded(msg.sender, msg.sender, msg.value, funded);
        }

        if (options.confirmations > EL1Write.MAX_CONFIRMATIONS) {
            revert ConfirmationsTooDeep(options.confirmations, EL1Write.MAX_CONFIRMATIONS);
        }

        (uint24 actionId, uint256 batchCount) = _validateAction(action);
        (uint256 reserveAmount, uint8 modElements) = _validateAndPriceOptions(action, options, actionId, batchCount);

        // Enforce link and submitter in force before charging callback escrow (matches Nitro precompile).
        _signer(msg.sender);

        if (reserveAmount > 0) {
            uint256 have = _callbackBalances[msg.sender];
            if (have < reserveAmount) revert CallbackEscrowInsufficient(have, reserveAmount);
            uint256 bal = have - reserveAmount;
            _callbackBalances[msg.sender] = bal;
            _callbackRefundable[msg.sender] += reserveAmount;
            (bool ok,) = EL1Write.REGISTRY.callbackCollector().call{value: reserveAmount}("");
            require(ok, "collector transfer failed");
            emit CallbackEscrowReserved(msg.sender, reserveAmount, bal);
        }

        uint256 flags = withBlocking(withConfirmations(0, options.confirmations), options.blocking);
        (intentId,) = _emitOneMemory(msg.sender, action, flags);

        if (options.callbackTo != address(0)) {
            emit CallbackRequested(
                intentId,
                options.callbackTo,
                options.callbackGasLimit,
                uint128(options.callbackGasPrice),
                uint128(options.callbackPriorityFee),
                options.maxVerdictFee,
                0,
                0
            );
            if (options.maxFills > 0) {
                emit FillsRequested(
                    intentId, options.maxFills, options.fillGasLimit, options.minFillNotional, options.maxFillFee
                );
            } else if (options.addFills > 0) {
                emit FillsAdded(intentId, options.addFills, modElements, options.fillGasLimit, options.maxFillFee);
            }
        }
    }

    function batchCancelByCloid(
        uint32[] calldata assets,
        uint128[] calldata cloids
    ) external override returns (bytes32 intentId) {
        (intentId,) = _emitOneMemory(msg.sender, encodeBatchCancelByCloid(assets, cloids), 0);
    }

    function batchCancelByOid(
        uint32[] calldata assets,
        uint64[] calldata oids
    ) external override returns (bytes32 intentId) {
        (intentId,) = _emitOneMemory(msg.sender, encodeBatchCancelByOid(assets, oids), 0);
    }

    function batchPlace(
        OrderElem[] calldata orders
    ) external override returns (bytes32 intentId) {
        (intentId,) = _emitOneMemory(msg.sender, encodeBatchLimitOrder(orders), 0);
    }

    function batchModify(
        ModifyElem[] calldata modifies
    ) external override returns (bytes32 intentId) {
        (intentId,) = _emitOneMemory(msg.sender, encodeBatchModify(modifies), 0);
    }

    function batchPlaceWithDeadline(
        uint64 expiresAfter,
        OrderElem[] calldata orders
    ) external override returns (bytes32 intentId) {
        (intentId,) = _emitOneMemory(msg.sender, encodeBatchLimitOrderDeadline(expiresAfter, orders), 0);
    }

    function batchModifyWithDeadline(
        uint64 expiresAfter,
        ModifyElem[] calldata modifies
    ) external override returns (bytes32 intentId) {
        (intentId,) = _emitOneMemory(msg.sender, encodeBatchModifyDeadline(expiresAfter, modifies), 0);
    }

    // --------------------------------------------------------- encoding & derivation views

    function encodeBatchCancelByCloid(
        uint32[] calldata assets,
        uint128[] calldata cloids
    ) public pure override returns (bytes memory) {
        if (assets.length != cloids.length) revert BatchLengthMismatch(assets.length, cloids.length);
        if (assets.length == 0 || assets.length > EL1Actions.MAX_BATCH_ELEMENTS) {
            revert BatchCount(assets.length, uint64(EL1Actions.MAX_BATCH_ELEMENTS));
        }
        return EL1Actions.batchCancelByCloid(assets, cloids);
    }

    function encodeBatchCancelByOid(
        uint32[] calldata assets,
        uint64[] calldata oids
    ) public pure override returns (bytes memory) {
        if (assets.length != oids.length) revert BatchLengthMismatch(assets.length, oids.length);
        if (assets.length == 0 || assets.length > EL1Actions.MAX_BATCH_ELEMENTS) {
            revert BatchCount(assets.length, uint64(EL1Actions.MAX_BATCH_ELEMENTS));
        }
        return EL1Actions.batchCancelByOid(assets, oids);
    }

    function encodeBatchLimitOrder(
        OrderElem[] calldata orders
    ) public pure override returns (bytes memory) {
        if (orders.length == 0 || orders.length > EL1Actions.MAX_BATCH_ELEMENTS) {
            revert BatchCount(orders.length, uint64(EL1Actions.MAX_BATCH_ELEMENTS));
        }
        return EL1Actions.batchLimitOrder(orders);
    }

    function encodeBatchModify(
        ModifyElem[] calldata modifies
    ) public pure override returns (bytes memory) {
        if (modifies.length == 0 || modifies.length > EL1Actions.MAX_BATCH_ELEMENTS) {
            revert BatchCount(modifies.length, uint64(EL1Actions.MAX_BATCH_ELEMENTS));
        }
        return EL1Actions.batchModify(modifies);
    }

    function encodeBatchLimitOrderDeadline(
        uint64 expiresAfter,
        OrderElem[] calldata orders
    ) public pure override returns (bytes memory) {
        if (orders.length == 0 || orders.length > EL1Actions.MAX_BATCH_ELEMENTS) {
            revert BatchCount(orders.length, uint64(EL1Actions.MAX_BATCH_ELEMENTS));
        }
        return EL1Actions.batchLimitOrderDeadline(expiresAfter, orders);
    }

    function encodeBatchModifyDeadline(
        uint64 expiresAfter,
        ModifyElem[] calldata modifies
    ) public pure override returns (bytes memory) {
        if (modifies.length == 0 || modifies.length > EL1Actions.MAX_BATCH_ELEMENTS) {
            revert BatchCount(modifies.length, uint64(EL1Actions.MAX_BATCH_ELEMENTS));
        }
        return EL1Actions.batchModifyDeadline(expiresAfter, modifies);
    }

    function withConfirmations(uint256 flags, uint8 confirmations) public pure override returns (uint256) {
        if (confirmations > EL1Write.MAX_CONFIRMATIONS) {
            revert ConfirmationsTooDeep(confirmations, EL1Write.MAX_CONFIRMATIONS);
        }
        return (flags & ~FLAGS_DEPTH_MASK) | uint256(confirmations);
    }

    function withBlocking(uint256 flags, bool blocking) public pure override returns (uint256) {
        return blocking ? (flags | FLAGS_BLOCKING) : flags;
    }

    function nextIntentId(address account, bytes calldata action) external view override returns (bytes32) {
        bytes32 digest = keccak256(action);
        bytes32 txHash = _txHash();
        bytes32 occKey = keccak256(abi.encodePacked(account, txHash, digest));
        return deriveIntentId(block.chainid, address(this), account, txHash, digest, _occurrences[occKey]);
    }

    function cloidFor(
        bytes32 intentId
    ) external pure override returns (uint128) {
        return EL1Write.cloidFor(intentId);
    }

    // --------------------------------------------------------- callback escrow

    function fundCallbacks(
        address account
    ) external payable override {
        if (account == address(0)) revert ZeroRecipient();
        uint256 bal = _callbackBalances[account] + msg.value;
        _callbackBalances[account] = bal;
        emit CallbackEscrowFunded(account, msg.sender, msg.value, bal);
    }

    function withdrawCallbacks(
        uint256 amount
    ) external override {
        uint256 have = _callbackBalances[msg.sender];
        if (have < amount) revert CallbackEscrowInsufficient(have, amount);
        uint256 bal = have - amount;
        _callbackBalances[msg.sender] = bal;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "withdraw failed");
        emit CallbackEscrowWithdrawn(msg.sender, msg.sender, amount, bal);
    }

    function callbackBalanceOf(
        address account
    ) external view override returns (uint256) {
        return _callbackBalances[account];
    }

    function callbackRefundableOf(
        address account
    ) external view override returns (uint256) {
        return _callbackRefundable[account];
    }

    // --------------------------------------------------------- submitter lease

    function declareSubmitter(bytes32 instance, uint64 notBeforeParent) public override {
        if (notBeforeParent <= uint64(block.number)) {
            revert NotBeforeNotInFuture(notBeforeParent, uint64(block.number));
        }
        SubmitterSlot storage slot = _submitters[msg.sender];
        if (!slot.initialized) {
            slot.initialized = true;
            slot.inForce = FOLLOW_OPERATOR_SENTINEL;
        } else if (slot.notBeforeParent != 0 && uint64(block.number) >= slot.notBeforeParent) {
            slot.inForce = slot.pending;
        }
        slot.pending = instance;
        slot.notBeforeParent = notBeforeParent;
        emit SubmitterDeclared(msg.sender, instance, notBeforeParent);
    }

    function FOLLOW_OPERATOR() external pure override returns (bytes32) {
        return FOLLOW_OPERATOR_SENTINEL;
    }

    function followOperator(
        uint64 notBeforeParent
    ) external override {
        declareSubmitter(FOLLOW_OPERATOR_SENTINEL, notBeforeParent);
    }

    function followsOperator(
        address account
    ) external view override returns (bool) {
        return _rawSubmitterInForce(account) == FOLLOW_OPERATOR_SENTINEL;
    }

    function submitterInForce(
        address account
    ) public view override returns (bytes32) {
        bytes32 raw = _rawSubmitterInForce(account);
        return raw == FOLLOW_OPERATOR_SENTINEL ? _operatorSubmitter : raw;
    }

    function submitterOf(
        address account
    ) external view override returns (bytes32 inForce, bytes32 pending, uint64 notBeforeParent) {
        SubmitterSlot storage slot = _submitters[account];
        if (!slot.initialized) return (FOLLOW_OPERATOR_SENTINEL, bytes32(0), 0);
        if (slot.notBeforeParent != 0 && uint64(block.number) >= slot.notBeforeParent) {
            return (slot.pending, bytes32(0), 0);
        }
        return (slot.inForce, slot.pending, slot.notBeforeParent);
    }

    // --------------------------------------------------------- internals

    function _rawSubmitterInForce(
        address account
    ) private view returns (bytes32) {
        SubmitterSlot storage slot = _submitters[account];
        if (!slot.initialized) return FOLLOW_OPERATOR_SENTINEL;
        if (slot.notBeforeParent != 0 && uint64(block.number) >= slot.notBeforeParent) {
            return slot.pending;
        }
        return slot.inForce;
    }

    function _txHash() private view returns (bytes32) {
        return _mockTxHash == bytes32(0) ? bytes32(uint256(1)) : _mockTxHash;
    }

    function _validateAndPriceOptions(
        bytes calldata action,
        IntentOptions calldata o,
        uint24 actionId,
        uint256 batchCount
    ) private view returns (uint256 reserveAmount, uint8 modElements) {
        if (o.maxFills > 0 && o.callbackTo == address(0)) revert FillsNeedCallback(o.maxFills);
        if (o.addFills > 0 && o.callbackTo == address(0)) revert AddFillsNeedCallback(o.addFills);
        if ((o.maxFills > 0 || o.addFills > 0) && o.fillGasLimit == 0) {
            revert FillGasRequired(o.maxFills, o.addFills);
        }
        if (o.maxFills == 0 && o.addFills == 0 && o.fillGasLimit != 0) revert FillGasNotRequested(o.fillGasLimit);
        if (o.minFillNotional != 0 && o.maxFills == 0) revert FillNotionalNeedsFills(o.minFillNotional);
        if ((o.maxFills > 0 || o.addFills > 0) && o.maxFillFee == 0) revert FillFeeRequired(o.maxFills, o.addFills);
        if (o.maxFills == 0 && o.addFills == 0 && o.maxFillFee != 0) revert FillFeeNotRequested(o.maxFillFee);

        if (o.callbackTo == address(0)) {
            if (o.callbackGasLimit != 0) revert CallbackDestinationRequired(o.callbackGasLimit);
            if (o.callbackGasPrice != 0) revert CallbackGasPriceNotRequested(o.callbackGasPrice);
            if (o.maxVerdictFee != 0) revert CallbackFeeNotRequested(o.maxVerdictFee);
            return (0, 0);
        }

        if (o.callbackTo != msg.sender) revert CallbackNotToCaller(o.callbackTo, msg.sender);
        if (o.callbackGasLimit == 0) revert CallbackGasRequired(o.callbackTo);
        if (o.maxVerdictFee == 0) revert CallbackFeeRequired(o.callbackTo);

        IEL1WriteRegistry reg = EL1Write.REGISTRY;
        if (reg.callbackCollector() == address(0)) revert CallbackCollectorUnset();
        if (o.callbackGasLimit < reg.minCallbackGas()) {
            revert CallbackGasTooLow(o.callbackGasLimit, reg.minCallbackGas());
        }
        if (o.callbackGasLimit > reg.maxCallbackGas()) {
            revert CallbackGasTooHigh(o.callbackGasLimit, reg.maxCallbackGas());
        }

        uint256 floorPrice = reg.minCallbackGasPrice();
        if (uint256(o.callbackGasPrice) < floorPrice) revert CallbackGasPriceBelowFloor(o.callbackGasPrice, floorPrice);
        if (o.callbackPriorityFee > o.callbackGasPrice) {
            revert CallbackPriorityFeeAboveGasPrice(o.callbackPriorityFee, o.callbackGasPrice);
        }

        uint256 minVerdict = reg.callbackCostOf(action, o.callbackGasLimit, uint64(floorPrice));
        if (o.maxVerdictFee < minVerdict) revert VerdictFeeTooLow(o.maxVerdictFee, minVerdict);

        reserveAmount = o.maxVerdictFee;

        if (o.maxFills > 0) {
            if (
                actionId != EL1Actions.LIMIT_ORDER && actionId != EL1Actions.BATCH_LIMIT_ORDER
                    && actionId != EL1Actions.BATCH_LIMIT_ORDER_DEADLINE
            ) revert FillsNeedOrder(actionId);
            if (
                (actionId == EL1Actions.BATCH_LIMIT_ORDER || actionId == EL1Actions.BATCH_LIMIT_ORDER_DEADLINE)
                    && uint256(o.maxFills) < batchCount
            ) revert FillsBelowElements(o.maxFills, batchCount);
            if (o.fillGasLimit < reg.minCallbackGas()) revert FillGasTooLow(o.fillGasLimit, reg.minCallbackGas());
            if (o.fillGasLimit > reg.maxCallbackGas()) revert FillGasTooHigh(o.fillGasLimit, reg.maxCallbackGas());
            uint256 minFill = reg.fillCallbackCost(o.fillGasLimit, uint64(floorPrice));
            if (o.maxFillFee < minFill) revert FillFeeTooLow(o.maxFillFee, minFill);
            reserveAmount += o.maxFillFee * uint256(o.maxFills);
        }

        if (o.addFills > 0) {
            if (
                actionId != EL1Actions.MODIFY_ORDER && actionId != EL1Actions.BATCH_MODIFY
                    && actionId != EL1Actions.BATCH_MODIFY_DEADLINE
            ) revert AddFillsNeedModify(actionId);
            if (o.fillGasLimit < reg.minCallbackGas()) revert FillGasTooLow(o.fillGasLimit, reg.minCallbackGas());
            if (o.fillGasLimit > reg.maxCallbackGas()) revert FillGasTooHigh(o.fillGasLimit, reg.maxCallbackGas());
            uint256 minFill = reg.fillCallbackCost(o.fillGasLimit, uint64(floorPrice));
            if (o.maxFillFee < minFill) revert FillFeeTooLow(o.maxFillFee, minFill);
            uint256 elems = actionId == EL1Actions.MODIFY_ORDER ? 1 : batchCount;
            modElements = uint8(elems);
            reserveAmount += o.maxFillFee * uint256(o.addFills) * elems;
        }
    }

    function _signer(
        address account
    ) private view returns (uint256 link, bytes32 submitter) {
        link = EL1Write.REGISTRY.linkOf(account);
        if (address(uint160(link)) == address(0)) revert LinkNotSet(account);
        submitter = submitterInForce(account);
        if (submitter == bytes32(0)) revert SubmitterNotSet(account);
    }

    function _emitOneMemory(
        address account,
        bytes memory action,
        uint256 flags
    ) private returns (bytes32 intentId, bytes memory payload) {
        (uint24 actionId,) = _validateAction(action);
        (uint256 link, bytes32 submitter) = _signer(account);

        bytes32 digest = keccak256(action);
        bytes32 txHash = _txHash();
        uint32 occ = _occurrences[keccak256(abi.encodePacked(account, txHash, digest))]++;
        intentId = deriveIntentId(block.chainid, address(this), account, txHash, digest, occ);

        payload = _copyAndFillCloid(action, actionId, intentId);
        emit Intent(account, intentId, link, flags, submitter, txHash, tx.origin, 0, payload);
    }

    function _copyAndFillCloid(
        bytes memory action,
        uint24 actionId,
        bytes32 intentId
    ) private pure returns (bytes memory payload) {
        payload = new bytes(action.length);
        for (uint256 i = 0; i < action.length; i++) {
            payload[i] = action[i];
        }
        if (actionId == EL1Actions.LIMIT_ORDER) {
            _fillCloidIfZero(payload, 6, intentId);
        } else if (actionId == EL1Actions.MODIFY_ORDER) {
            _fillCloidIfZero(payload, 7, intentId);
        }
    }

    function _fillCloidIfZero(bytes memory payload, uint256 wordIndex, bytes32 intentId) private pure {
        uint256 offset = 4 + wordIndex * 32;
        uint256 cur;
        assembly ("memory-safe") {
            cur := mload(add(add(payload, 32), offset))
        }
        if (cur == 0) {
            uint256 filled = uint256(EL1Write.cloidFor(intentId));
            assembly ("memory-safe") {
                mstore(add(add(payload, 32), offset), filled)
            }
        }
    }

    function _validateAction(
        bytes memory action
    ) private pure returns (uint24 actionId, uint256 batchCount) {
        if (action.length < 4) revert MalformedAction("action too short");
        if (uint8(action[0]) != EL1Actions.ENCODING_VERSION) revert MalformedAction("unsupported version");
        actionId = (uint24(uint8(action[1])) << 16) | (uint24(uint8(action[2])) << 8) | uint24(uint8(action[3]));
        uint256 paramLen = action.length - 4;

        // Batch actions (0x010100..0x010105)
        uint256 elemWords = 0;
        uint256 prefixWords = 0;
        if (actionId == EL1Actions.BATCH_CANCEL_BY_CLOID || actionId == EL1Actions.BATCH_CANCEL_BY_OID) {
            elemWords = 2;
        } else if (actionId == EL1Actions.BATCH_LIMIT_ORDER) {
            elemWords = 7;
        } else if (actionId == EL1Actions.BATCH_MODIFY) {
            elemWords = 8;
        } else if (actionId == EL1Actions.BATCH_LIMIT_ORDER_DEADLINE) {
            elemWords = 7;
            prefixWords = 1;
        } else if (actionId == EL1Actions.BATCH_MODIFY_DEADLINE) {
            elemWords = 8;
            prefixWords = 1;
        }
        if (elemWords != 0) {
            if (paramLen < 32) revert MalformedAction("batch missing count");
            assembly ("memory-safe") {
                batchCount := mload(add(action, 36))
            }
            if (batchCount == 0 || batchCount > EL1Actions.MAX_BATCH_ELEMENTS) {
                revert BatchCount(batchCount, uint64(EL1Actions.MAX_BATCH_ELEMENTS));
            }
            if (paramLen != (1 + prefixWords + batchCount * elemWords) * 32) {
                revert MalformedAction("batch param length");
            }
            return (actionId, batchCount);
        }

        // Scalar actions (exact live allowlist)
        uint256 words;
        if (actionId == EL1Actions.LIMIT_ORDER) words = 7;
        else if (
            actionId == EL1Actions.USD_CLASS_TRANSFER || actionId == EL1Actions.CANCEL_BY_OID
                || actionId == EL1Actions.CANCEL_BY_CLOID || actionId == EL1Actions.SET_ABSTRACTION
        ) words = 2;
        else if (
            actionId == EL1Actions.BORROW_LEND || actionId == EL1Actions.UPDATE_LEVERAGE
                || actionId == EL1Actions.SUB_ACCOUNT_TRANSFER || actionId == EL1Actions.REQUEST_EVM_CONTRACT
        ) words = 3;
        else if (
            actionId == EL1Actions.OUTCOME_OPERATION || actionId == EL1Actions.UPDATE_ISOLATED_MARGIN
                || actionId == EL1Actions.SUB_ACCOUNT_SPOT_TRANSFER
        ) words = 4;
        else if (actionId == EL1Actions.AGENT_SEND_ASSET) words = 6;
        else if (actionId == EL1Actions.MODIFY_ORDER) words = 9;
        else if (
            actionId == EL1Actions.SCHEDULE_CANCEL || actionId == EL1Actions.CREATE_SUB_ACCOUNT
                || actionId == EL1Actions.SET_REFERRER || actionId == EL1Actions.TOGGLE_BIG_BLOCKS
        ) words = 1;
        else if (actionId == EL1Actions.CLAIM_REWARDS) words = 0;
        else revert MalformedAction("unknown action id");

        if (paramLen != words * 32) revert MalformedAction("scalar param length");
    }
}

/**
 * @title EL1WriteTestBase
 * @notice Foundry base contract that etches `MockEL1Write` at `0x3333` & `0x3334` and `MockEL1WriteRegistry`
 *         at `0x3335`, plus sealed verdict & fill signing/delivery helpers.
 */
abstract contract EL1WriteTestBase is Test {
    MockEL1Write internal constant MOCK_CANONICAL = MockEL1Write(EL1Write.CANONICAL_ADDRESS);
    MockEL1Write internal constant MOCK_ATTESTED = MockEL1Write(EL1Write.ATTESTED_ADDRESS);
    MockEL1WriteRegistry internal constant MOCK_REGISTRY = MockEL1WriteRegistry(EL1Write.REGISTRY_ADDRESS);
    bytes32 internal constant DEFAULT_OPERATOR_SUBMITTER = keccak256("elysium-mock-submitter");

    function setUp() public virtual {
        if (block.chainid != 31337) return;
        MockEL1Write laneImpl = new MockEL1Write();
        MockEL1WriteRegistry regImpl = new MockEL1WriteRegistry();
        vm.etch(EL1Write.CANONICAL_ADDRESS, address(laneImpl).code);
        vm.etch(EL1Write.ATTESTED_ADDRESS, address(laneImpl).code);
        vm.etch(EL1Write.REGISTRY_ADDRESS, address(regImpl).code);
        MOCK_CANONICAL.setOperatorSubmitter(DEFAULT_OPERATOR_SUBMITTER);
        MOCK_ATTESTED.setOperatorSubmitter(DEFAULT_OPERATOR_SUBMITTER);
    }

    function _sign(uint256 pk, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function signVerdict(
        uint256 agentPk,
        address deliverTo,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz
    ) internal view returns (bytes memory) {
        return _sign(agentPk, VerdictLib.digest(block.chainid, deliverTo, intentId, status, coreHeight, filledSz));
    }

    function signBatchVerdict(
        uint256 agentPk,
        address deliverTo,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs
    ) internal view returns (bytes memory) {
        bytes32 d = VerdictLib.batchDigest(
            block.chainid,
            deliverTo,
            intentId,
            status,
            coreHeight,
            uint8(statuses.length),
            VerdictLib.batchElementsHash(statuses, keys, oids, filledSzs)
        );
        return _sign(agentPk, d);
    }

    function encodeFill(
        VerdictLib.Fill memory f
    ) internal pure returns (bytes memory) {
        bytes memory head = abi.encodePacked(f.element, f.seq, f.flags, f.step, f.tid, f.oid, f.px);
        bytes memory tail =
            abi.encodePacked(f.sz, f.orderCumSz, f.cumSz, f.cumQuote, f.timeMs, f.coreHeight, f.placedBy);
        return abi.encodePacked(head, tail);
    }

    function signFill(
        uint256 agentPk,
        address deliverTo,
        bytes32 intentId,
        bytes memory fill
    ) internal view returns (bytes memory) {
        return _sign(agentPk, VerdictLib.fillDigest(block.chainid, deliverTo, intentId, fill));
    }

    function deliverVerdict(
        address receiver,
        uint256 agentPk,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint128 filledSz
    ) internal {
        bytes memory sig = signVerdict(agentPk, receiver, intentId, status, coreHeight, filledSz);
        IEL1WriteVerdictReceiver(receiver).onVerdict(intentId, status, coreHeight, filledSz, sig);
    }

    function deliverBatchVerdict(
        address receiver,
        uint256 agentPk,
        bytes32 intentId,
        uint8 status,
        uint64 coreHeight,
        uint8[] memory statuses,
        uint128[] memory keys,
        uint64[] memory oids,
        uint128[] memory filledSzs
    ) internal {
        bytes memory sig =
            signBatchVerdict(agentPk, receiver, intentId, status, coreHeight, statuses, keys, oids, filledSzs);
        IEL1WriteBatchVerdictReceiver(receiver).onBatchVerdict(
            intentId, status, coreHeight, statuses, keys, oids, filledSzs, sig
        );
    }

    function deliverFill(address receiver, uint256 agentPk, bytes32 intentId, VerdictLib.Fill memory fill) internal {
        bytes memory raw = encodeFill(fill);
        bytes memory sig = signFill(agentPk, receiver, intentId, raw);
        IEL1WriteFillReceiver(receiver).onFillVerdict(intentId, raw, sig);
    }
}
