// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IEL1Write} from "../../interfaces/IEL1Write.sol";

/**
 * @title EL1Actions
 * @notice Pure typed payload encoders for all trading, lending, HIP-4 outcome, batch, and account-config
 *         HyperCore actions supported by Elysium's `EL1Write` precompile.
 *
 * @dev Each encoder returns `version(1) || uint24 id (BE) || abi.encode(params)`. Pass the returned bytes to
 *      `EL1Write.CANONICAL.emitIntent*` or `EL1Write.ATTESTED.emitIntent*`.
 *
 *      Action groups (all 25 live trading/DeFi/account actions; one-off `spotDeploy` genesis admin actions omitted):
 *      - Orders & lending: `limitOrder` (1), `cancelByOid` (10), `cancelByCloid` (11), `borrowLend` (15),
 *        `modifyOrder` (0x010000).
 *      - Batches (1–39 elements, HyperCore weight 1): `batchCancelByCloid` (0x010100), `batchCancelByOid` (0x010101),
 *        `batchLimitOrder` (0x010102), `batchModify` (0x010103), `batchLimitOrderDeadline` (0x010104),
 *        `batchModifyDeadline` (0x010105).
 *      - Transfers & margin: `usdClassTransfer` (7), `setAbstraction` (16), `updateLeverage` (0x010001),
 *        `updateIsolatedMargin` (0x010002), `subAccountTransfer` (0x010004), `subAccountSpotTransfer` (0x010005),
 *        `agentSendAsset` (0x01000a).
 *      - HIP-4 outcomes (id 17): `splitOutcome`, `mergeOutcome`, `mergeQuestion`, `negateOutcome`.
 *      - Account config: `scheduleCancel` / `unsetScheduledCancel` (0x010003), `createSubAccount` (0x010006),
 *        `claimRewards` (0x010007), `setReferrer` (0x010008), `toggleBigBlocks` (0x010009),
 *        `requestEvmContract` (0x01000b).
 */
library EL1Actions {
    // --------------------------------------------------------- constants

    uint8 internal constant ENCODING_VERSION = 1;

    // Native CoreWriter agent-signable action IDs
    uint24 internal constant LIMIT_ORDER = 1;
    uint24 internal constant USD_CLASS_TRANSFER = 7;
    uint24 internal constant CANCEL_BY_OID = 10;
    uint24 internal constant CANCEL_BY_CLOID = 11;
    uint24 internal constant BORROW_LEND = 15;
    uint24 internal constant SET_ABSTRACTION = 16;
    uint24 internal constant OUTCOME_OPERATION = 17;

    // Elysium extended action IDs (dense numbering)
    uint24 internal constant MODIFY_ORDER = 0x010000;
    uint24 internal constant UPDATE_LEVERAGE = 0x010001;
    uint24 internal constant UPDATE_ISOLATED_MARGIN = 0x010002;
    uint24 internal constant SCHEDULE_CANCEL = 0x010003;
    uint24 internal constant SUB_ACCOUNT_TRANSFER = 0x010004;
    uint24 internal constant SUB_ACCOUNT_SPOT_TRANSFER = 0x010005;
    uint24 internal constant CREATE_SUB_ACCOUNT = 0x010006;
    uint24 internal constant CLAIM_REWARDS = 0x010007;
    uint24 internal constant SET_REFERRER = 0x010008;
    uint24 internal constant TOGGLE_BIG_BLOCKS = 0x010009;
    uint24 internal constant AGENT_SEND_ASSET = 0x01000a;
    uint24 internal constant REQUEST_EVM_CONTRACT = 0x01000b;

    // Elysium batch action IDs (1–39 elements, HyperCore weight 1)
    uint24 internal constant BATCH_CANCEL_BY_CLOID = 0x010100;
    uint24 internal constant BATCH_CANCEL_BY_OID = 0x010101;
    uint24 internal constant BATCH_LIMIT_ORDER = 0x010102;
    uint24 internal constant BATCH_MODIFY = 0x010103;
    uint24 internal constant BATCH_LIMIT_ORDER_DEADLINE = 0x010104;
    uint24 internal constant BATCH_MODIFY_DEADLINE = 0x010105;

    /// @notice Limit-order time-in-force values accepted by HyperCore & the enclave.
    uint8 internal constant TIF_ALO = 1;
    uint8 internal constant TIF_GTC = 2;
    uint8 internal constant TIF_IOC = 3;

    /// @notice `borrowLend` operations.
    uint8 internal constant BORROW_LEND_SUPPLY = 0;
    uint8 internal constant BORROW_LEND_WITHDRAW = 1;

    /// @notice `setAbstraction` modes (signed as `agentSetAbstraction`).
    uint8 internal constant ABSTRACTION_DISABLED = 1;
    uint8 internal constant ABSTRACTION_UNIFIED_ACCOUNT = 2;
    uint8 internal constant ABSTRACTION_PORTFOLIO_MARGIN = 3;

    /// @notice HIP-4 `outcomeOperation` codes (id 17).
    uint8 internal constant OUTCOME_SPLIT = 0;
    uint8 internal constant OUTCOME_MERGE = 1;
    uint8 internal constant OUTCOME_MERGE_QUESTION = 2;
    uint8 internal constant OUTCOME_NEGATE = 3;

    /// @notice Maximum elements in one batch action (`cw_intent::MAX_BATCH_ELEMENTS`, HyperCore weight-1 ceiling).
    uint256 internal constant MAX_BATCH_ELEMENTS = 39;

    // --------------------------------------------------------- errors

    error InvalidBatchCount(uint256 count);
    error BatchLengthMismatch(uint256 assets, uint256 values);
    error InvalidTif(uint8 tif);
    error InvalidBorrowLendOperation(uint8 operation);
    error InvalidAbstraction(uint8 abstraction);
    error InvalidExpiresAfter(uint64 expiresAfter);
    error InvalidReferrerCode(bytes code);
    error InvalidSubAccountName(bytes name);
    error ZeroCloid();

    // --------------------------------------------------------- orders & lending

    /// @notice CoreWriter `limitOrder` (id 1), 7 words. `limitPx` and `sz` are `1e8`-scaled; `tif` is `TIF_ALO`, `TIF_GTC`, or `TIF_IOC`.
    /// @dev Passing `cloid == 0` causes the precompile to auto-fill `EL1Write.cloidFor(intentId)`.
    function limitOrder(
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        uint8 tif,
        uint128 cloid
    ) internal pure returns (bytes memory) {
        _tif(tif);
        return abi.encodePacked(_head(LIMIT_ORDER), abi.encode(asset, isBuy, limitPx, sz, reduceOnly, tif, cloid));
    }

    /// @notice CoreWriter `cancelByOid` (id 10), 2 words.
    function cancelByOid(uint32 asset, uint64 oid) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(CANCEL_BY_OID), abi.encode(asset, oid));
    }

    /// @notice CoreWriter `cancelByCloid` (id 11), 2 words.
    /// @dev Reverts {ZeroCloid} on `cloid == 0` (a zero `cloid` would cancel nothing while HyperCore reports success).
    function cancelByCloid(uint32 asset, uint128 cloid) internal pure returns (bytes memory) {
        if (cloid == 0) revert ZeroCloid();
        return abi.encodePacked(_head(CANCEL_BY_CLOID), abi.encode(asset, cloid));
    }

    /// @notice CoreWriter `borrowLend` (id 15), 3 words: supply (`0`) or withdraw (`1`) on HyperCore lending.
    function borrowLend(uint8 operation, uint64 token, uint64 wei_) internal pure returns (bytes memory) {
        if (operation > BORROW_LEND_WITHDRAW) revert InvalidBorrowLendOperation(operation);
        return abi.encodePacked(_head(BORROW_LEND), abi.encode(operation, token, wei_));
    }

    /// @notice `modifyOrder` (`0x010000`), 9 words: replace the resting order named `targetCloid` in one action.
    /// @dev `expiresAfter` (Unix ms, `0` for none) is signed as HyperCore's `expiresAfter`.
    ///      `targetCloid` must be non-zero (never auto-filled); replacement `cloid == 0` is auto-filled with
    ///      `EL1Write.cloidFor(intentId)`. Only resting TIFs (`TIF_ALO`, `TIF_GTC`) are accepted on modify.
    function modifyOrder(
        uint128 targetCloid,
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        uint8 tif,
        uint128 cloid,
        uint64 expiresAfter
    ) internal pure returns (bytes memory) {
        if (targetCloid == 0) revert ZeroCloid();
        _modifyTif(tif);
        return abi.encodePacked(
            _head(MODIFY_ORDER),
            abi.encode(targetCloid, asset, isBuy, limitPx, sz),
            abi.encode(reduceOnly, tif, cloid, expiresAfter)
        );
    }

    // --------------------------------------------------------- batches (1–39 elements, weight 1)

    /// @notice Batch `cancelByCloid` (`0x010100`): 1 to 39 `(asset, cloid)` pairs in one HyperCore action.
    function batchCancelByCloid(
        uint32[] memory assets,
        uint128[] memory cloids
    ) internal pure returns (bytes memory out) {
        uint256 n = assets.length;
        if (cloids.length != n) revert BatchLengthMismatch(n, cloids.length);
        out = _batch(BATCH_CANCEL_BY_CLOID, n, 0, 2);
        for (uint256 i = 0; i < n; i++) {
            if (cloids[i] == 0) revert ZeroCloid();
            _put(out, 1 + 2 * i, assets[i]);
            _put(out, 2 + 2 * i, cloids[i]);
        }
    }

    /// @notice Batch `cancelByOid` (`0x010101`): 1 to 39 `(asset, oid)` pairs in one HyperCore action.
    function batchCancelByOid(uint32[] memory assets, uint64[] memory oids) internal pure returns (bytes memory out) {
        uint256 n = assets.length;
        if (oids.length != n) revert BatchLengthMismatch(n, oids.length);
        out = _batch(BATCH_CANCEL_BY_OID, n, 0, 2);
        for (uint256 i = 0; i < n; i++) {
            _put(out, 1 + 2 * i, assets[i]);
            _put(out, 2 + 2 * i, oids[i]);
        }
    }

    /// @notice Batch `limitOrder` (`0x010102`): 1 to 39 `IEL1Write.OrderElem` orders in one HyperCore action.
    function batchLimitOrder(
        IEL1Write.OrderElem[] memory orders
    ) internal pure returns (bytes memory out) {
        uint256 n = orders.length;
        out = _batch(BATCH_LIMIT_ORDER, n, 0, 7);
        _writeOrders(out, 1, orders);
    }

    /// @notice Batch `limitOrder` with batch-wide `expiresAfter` (`0x010104`, Unix ms, non-zero).
    function batchLimitOrderDeadline(
        uint64 expiresAfter,
        IEL1Write.OrderElem[] memory orders
    ) internal pure returns (bytes memory out) {
        out = _batch(BATCH_LIMIT_ORDER_DEADLINE, orders.length, 1, 7);
        if (expiresAfter == 0) revert InvalidExpiresAfter(expiresAfter);
        _put(out, 1, expiresAfter);
        _writeOrders(out, 2, orders);
    }

    /// @notice Batch `modifyOrder` (`0x010103`): 1 to 39 8-word `IEL1Write.ModifyElem` modifies in one action.
    function batchModify(
        IEL1Write.ModifyElem[] memory modifies
    ) internal pure returns (bytes memory out) {
        uint256 n = modifies.length;
        out = _batch(BATCH_MODIFY, n, 0, 8);
        _writeModifies(out, 1, modifies);
    }

    /// @notice Batch `modifyOrder` with batch-wide `expiresAfter` (`0x010105`, Unix ms, non-zero).
    function batchModifyDeadline(
        uint64 expiresAfter,
        IEL1Write.ModifyElem[] memory modifies
    ) internal pure returns (bytes memory out) {
        out = _batch(BATCH_MODIFY_DEADLINE, modifies.length, 1, 8);
        if (expiresAfter == 0) revert InvalidExpiresAfter(expiresAfter);
        _put(out, 1, expiresAfter);
        _writeModifies(out, 2, modifies);
    }

    // --------------------------------------------------------- transfers & margin

    /// @notice CoreWriter `usdClassTransfer` (id 7), 2 words: move `ntl` USDC (`1e6`) between perp and spot.
    /// @dev Enclave signs this as `agentSendAsset` to the linked core account.
    function usdClassTransfer(uint64 ntl, bool toPerp) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(USD_CLASS_TRANSFER), abi.encode(ntl, toPerp));
    }

    /// @notice CoreWriter `setAbstraction` (id 16), 2 words: set account abstraction mode (`1..3`).
    /// @dev Enclave signs this as `agentSetAbstraction` for the linked core account.
    function setAbstraction(address user, uint8 abstraction) internal pure returns (bytes memory) {
        if (abstraction < ABSTRACTION_DISABLED || abstraction > ABSTRACTION_PORTFOLIO_MARGIN) {
            revert InvalidAbstraction(abstraction);
        }
        return abi.encodePacked(_head(SET_ABSTRACTION), abi.encode(user, abstraction));
    }

    /// @notice `updateLeverage` (`0x010001`), 3 words. The enclave rejects `leverage == 0`.
    function updateLeverage(uint32 asset, bool isCross, uint32 leverage) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(UPDATE_LEVERAGE), abi.encode(asset, isCross, leverage));
    }

    /// @notice `updateIsolatedMargin` (`0x010002`), 4 words: add/remove `ntli` (`1e6` USD) isolated margin.
    function updateIsolatedMargin(
        uint32 asset,
        bool isBuy,
        bool isAdd,
        uint64 ntli
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(UPDATE_ISOLATED_MARGIN), abi.encode(asset, isBuy, isAdd, ntli));
    }

    /// @notice `subAccountTransfer` (`0x010004`), 3 words: move `usd` (`1e6`) perp balance to/from `subAccount`.
    function subAccountTransfer(address subAccount, bool isDeposit, uint64 usd) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(SUB_ACCOUNT_TRANSFER), abi.encode(subAccount, isDeposit, usd));
    }

    /// @notice `subAccountSpotTransfer` (`0x010005`), 4 words: move `wei_` of spot `token` to/from `subAccount`.
    function subAccountSpotTransfer(
        address subAccount,
        bool isDeposit,
        uint64 token,
        uint64 wei_
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(SUB_ACCOUNT_SPOT_TRANSFER), abi.encode(subAccount, isDeposit, token, wei_));
    }

    /// @notice `agentSendAsset` (`0x01000a`), 6 words: agent-signable transfer across dexes (perp = `0`, spot = `type(uint32).max`).
    function agentSendAsset(
        address destination,
        address subAccount,
        uint32 sourceDex,
        uint32 destinationDex,
        uint64 token,
        uint64 wei_
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(
            _head(AGENT_SEND_ASSET), abi.encode(destination, subAccount, sourceDex, destinationDex, token, wei_)
        );
    }

    // --------------------------------------------------------- HIP-4 outcome operations (id 17)

    /// @notice Split `wei_` of quote token into Yes and No shares of `outcome` (id 17).
    function splitOutcome(uint32 outcome, uint64 wei_) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(OUTCOME_OPERATION), abi.encode(OUTCOME_SPLIT, uint32(0), outcome, wei_));
    }

    /// @notice Merge `wei_` Yes and No share pairs of `outcome` back into quote token (id 17).
    function mergeOutcome(uint32 outcome, uint64 wei_) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(OUTCOME_OPERATION), abi.encode(OUTCOME_MERGE, uint32(0), outcome, wei_));
    }

    /// @notice Merge `wei_` Yes shares of every outcome of `question` back into quote token (id 17).
    function mergeQuestion(uint32 question, uint64 wei_) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(OUTCOME_OPERATION), abi.encode(OUTCOME_MERGE_QUESTION, question, uint32(0), wei_));
    }

    /// @notice Convert `wei_` No shares of `outcome` into Yes shares of every other outcome of `question` (id 17).
    function negateOutcome(uint32 question, uint32 outcome, uint64 wei_) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(OUTCOME_OPERATION), abi.encode(OUTCOME_NEGATE, question, outcome, wei_));
    }

    // --------------------------------------------------------- account config

    /// @notice `scheduleCancel` (`0x010003`), 1 word: arm dead-man's switch at `timeMs` (Unix ms), or `0` to unset.
    function scheduleCancel(
        uint64 timeMs
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(SCHEDULE_CANCEL), abi.encode(timeMs));
    }

    /// @notice Clear an armed `scheduleCancel` (`timeMs = 0`). Does not cancel orders immediately.
    function unsetScheduledCancel() internal pure returns (bytes memory) {
        return scheduleCancel(0);
    }

    /// @notice `createSubAccount` (`0x010006`), 1 word: 1–32 printable ASCII (`0x21`–`0x7e`) bytes, left-aligned.
    function createSubAccount(
        string memory name
    ) internal pure returns (bytes memory) {
        bytes memory b = bytes(name);
        if (!_isWordString(b)) revert InvalidSubAccountName(b);
        return abi.encodePacked(_head(CREATE_SUB_ACCOUNT), bytes32(b));
    }

    /// @notice `claimRewards` (`0x010007`), 0 words (4-byte envelope only).
    function claimRewards() internal pure returns (bytes memory) {
        return _head(CLAIM_REWARDS);
    }

    /// @notice `setReferrer` (`0x010008`), 1 word: 1–32 printable ASCII (`0x21`–`0x7e`) bytes, left-aligned.
    function setReferrer(
        string memory code
    ) internal pure returns (bytes memory) {
        bytes memory b = bytes(code);
        if (!_isWordString(b)) revert InvalidReferrerCode(b);
        return abi.encodePacked(_head(SET_REFERRER), bytes32(b));
    }

    /// @notice `toggleBigBlocks` (`0x010009`), 1 word: route this account's HyperEVM txs into big blocks.
    function toggleBigBlocks(
        bool usingBigBlocks
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(TOGGLE_BIG_BLOCKS), abi.encode(usingBigBlocks));
    }

    /// @notice `requestEvmContract` (`0x01000b`), 3 words: request HyperCore link from spot `token` to `evmContract`.
    function requestEvmContract(
        uint32 token,
        address evmContract,
        int8 evmExtraWeiDecimals
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(_head(REQUEST_EVM_CONTRACT), abi.encode(token, evmContract, evmExtraWeiDecimals));
    }

    // --------------------------------------------------------- internals

    function _head(
        uint24 id
    ) private pure returns (bytes memory) {
        return abi.encodePacked(ENCODING_VERSION, id);
    }

    function _tif(
        uint8 tif
    ) private pure {
        if (tif < TIF_ALO || tif > TIF_IOC) revert InvalidTif(tif);
    }

    function _modifyTif(
        uint8 tif
    ) private pure {
        if (tif != TIF_ALO && tif != TIF_GTC) revert InvalidTif(tif);
    }

    function _batch(
        uint24 id,
        uint256 n,
        uint256 prefixWords,
        uint256 elementWords
    ) private pure returns (bytes memory out) {
        if (n == 0 || n > MAX_BATCH_ELEMENTS) revert InvalidBatchCount(n);
        out = new bytes(4 + 32 * (1 + prefixWords + n * elementWords));
        assembly ("memory-safe") {
            mstore(add(out, 32), shl(224, or(0x01000000, id)))
        }
        _put(out, 0, n);
    }

    function _writeOrders(bytes memory out, uint256 startWord, IEL1Write.OrderElem[] memory orders) private pure {
        uint256 n = orders.length;
        for (uint256 i = 0; i < n; i++) {
            IEL1Write.OrderElem memory o = orders[i];
            _tif(o.tif);
            uint256 w = startWord + 7 * i;
            _put(out, w, o.asset);
            _put(out, w + 1, o.isBuy ? 1 : 0);
            _put(out, w + 2, o.limitPx);
            _put(out, w + 3, o.sz);
            _put(out, w + 4, o.reduceOnly ? 1 : 0);
            _put(out, w + 5, o.tif);
            _put(out, w + 6, o.cloid);
        }
    }

    function _writeModifies(bytes memory out, uint256 startWord, IEL1Write.ModifyElem[] memory modifies) private pure {
        uint256 n = modifies.length;
        for (uint256 i = 0; i < n; i++) {
            IEL1Write.ModifyElem memory m = modifies[i];
            if (m.targetCloid == 0) revert ZeroCloid();
            _modifyTif(m.tif);
            uint256 w = startWord + 8 * i;
            _put(out, w, m.targetCloid);
            _put(out, w + 1, m.asset);
            _put(out, w + 2, m.isBuy ? 1 : 0);
            _put(out, w + 3, m.limitPx);
            _put(out, w + 4, m.sz);
            _put(out, w + 5, m.reduceOnly ? 1 : 0);
            _put(out, w + 6, m.tif);
            _put(out, w + 7, m.cloid);
        }
    }

    function _put(bytes memory out, uint256 i, uint256 v) private pure {
        assembly ("memory-safe") {
            mstore(add(add(out, 36), mul(i, 32)), v)
        }
    }

    function _isWordString(
        bytes memory b
    ) private pure returns (bool) {
        if (b.length == 0 || b.length > 32) return false;
        for (uint256 i = 0; i < b.length; i++) {
            if (uint8(b[i]) < 0x21 || uint8(b[i]) > 0x7e) return false;
        }
        return true;
    }
}
