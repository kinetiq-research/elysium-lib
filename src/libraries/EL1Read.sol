// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IEL1Read} from "../interfaces/IEL1Read.sol";
import {IElysiumDispatcher} from "../interfaces/IElysiumDispatcher.sol";

/**
 * @title EL1Read
 * @notice Single-import library for all HyperCore read precompiles on Elysium.
 *
 * Sections:
 *  1. Precompile addresses (`0xE15`, `0x800`–`0x814`, `0x8EF`–`0x8FF`)
 *  2. Status, reason, label & output-cap constants
 *  3. HyperEVM & Elysium return structs + errors
 *  4. Low-level primitives (`tryRead`, `read`, `read(..., maxCoreAgeMs)`, `historyPage`)
 *  5. `0xE15` liveness & metadata (`requireLive`, `requireLiveWithGrace`, `status`, `coreBlock`, `coreBlockAt`, `readCost`, `blockTimeMs`)
 *  6. HyperEVM reads (`0x800`–`0x814`)
 *  7. Elysium dispatcher (`0x8EF`: historical `at`, funding rate & history)
 *  8. Elysium extended reads (`0x8F0`–`0x8FF`)
 *
 * @dev Every function is `internal`, so the library inlines into caller bytecode with zero deployment
 * or extra call-frame overhead. Asset-ID classification/encoding and fill/funding decimal conversions
 * live in `ElysiumTokenLib`.
 *
 * Gas & failure contract:
 * - Every read queries live `0xE15.readCost(at, inputLen, maxOutput)` and enforces an EIP-150 63/64
 *   headroom check before `staticcall`, reverting `ReadFailed` if `readCost` reverts or the caller
 *   starves gas (preventing false `ok == false` coercion on `try*` reads).
 * - Typed readers validate canonical ABI framing / exact lengths and revert `MalformedReply` on
 *   truncated, padded, non-canonical, or zero-placeholder replies.
 * - `try*` variants return `(false, ...)` when the read fails in the current block so callers can
 *   skip or fall back instead of reverting the whole transaction. A failed read (`ok == false` or
 *   `ReadFailed`) is never evidence of an absent value — never treat a failed read as zero.
 *
 * Liveness warning:
 * - Typed readers do **not** call `requireLive` internally (during a HyperCore upgrade halt or stall,
 *   precompiles still serve the last pinned snapshot). Call `requireLive(maxCoreAgeMs)` or
 *   `requireLiveWithGrace(maxCoreAgeMs, gracePeriodSeconds)` once at your entrypoint with your
 *   protocol's staleness tolerance before acting on prices, books, or positions.
 *
 * Declared reads (Pure EIP-2930):
 * - Transactions reading `0x800`–`0x8FF` (other than `0x809` `l1BlockNumber`) must declare their
 *   read keys in their EIP-2930 access list (populated automatically by `eth_createAccessList`);
 *   undeclared reads fail with `EL1ReadUnavailable(2)`.
 * - `eth_call`, `eth_estimateGas` and `eth_createAccessList` answer reads only on RPC nodes with a
 *   HyperCore source configured. If they revert `EL1ReadUnavailable(2)` even for a declared read, the
 *   node has none: build the access list yourself (precompile address, key `abi.encode(input)` per
 *   read) and send with an explicit gas limit.
 */
library EL1Read {
    // --------------------------------------------------------- 1. precompile addresses

    address internal constant CORE_ADDRESS = address(0xE15);
    IEL1Read internal constant CORE = IEL1Read(CORE_ADDRESS);

    // HyperEVM reads (0x800–0x814)
    address internal constant POSITION = address(0x800);
    address internal constant SPOT_BALANCE = address(0x801);
    address internal constant USER_VAULT_EQUITY = address(0x802);
    address internal constant WITHDRAWABLE = address(0x803);
    address internal constant DELEGATIONS = address(0x804);
    address internal constant DELEGATOR_SUMMARY = address(0x805);
    address internal constant MARK_PX = address(0x806);
    address internal constant ORACLE_PX = address(0x807);
    address internal constant SPOT_PX = address(0x808);
    address internal constant L1_BLOCK_NUMBER = address(0x809);
    address internal constant PERP_ASSET_INFO = address(0x80A);
    address internal constant SPOT_INFO = address(0x80B);
    address internal constant TOKEN_INFO = address(0x80C);
    address internal constant TOKEN_SUPPLY = address(0x80D);
    address internal constant BBO = address(0x80E);
    address internal constant ACCOUNT_MARGIN_SUMMARY = address(0x80F);
    address internal constant CORE_USER_EXISTS = address(0x810);
    address internal constant BORROW_LEND_USER_STATE = address(0x811);
    address internal constant BORROW_LEND_RESERVE_STATE = address(0x812);
    address internal constant POSITION2 = address(0x813);
    address internal constant OUTCOME_STATUS = address(0x814);

    // Elysium extended reads (0x8EF–0x8FF)
    address internal constant DISPATCHER = address(0x8EF);
    address internal constant L2_BOOK = address(0x8F0);
    address internal constant L2_BOOK_INFO = address(0x8F1);
    address internal constant USER_FILLS = address(0x8F2);
    address internal constant USER_TWAP_SLICE_FILLS = address(0x8F3);
    address internal constant USER_FILLS_INFO = address(0x8F4);
    address internal constant FILLS_ANCHOR = address(0x8F5);
    address internal constant USER_ORDER_STATUSES = address(0x8F6);
    address internal constant USER_ORDER_STATUSES_INFO = address(0x8F7);
    address internal constant ORDER_STATUS_BY_OID = address(0x8F8);
    address internal constant ORDER_STATUS_BY_CLOID = address(0x8F9);
    address internal constant ORDER_STATUSES_ANCHOR = address(0x8FA);
    address internal constant ORDER_BY_CLOID = address(0x8FB);
    address internal constant OPEN_ORDERS = address(0x8FC);
    address internal constant USER_OPEN_ORDERS = address(0x8FD);
    address internal constant PRICE_RANGE = address(0x8FE);
    address internal constant BBO_RANGE = address(0x8FF);

    // --------------------------------------------------------- 2. status, reason, label & cap constants

    uint256 internal constant MAX_OUTPUT = 16_384;

    uint8 internal constant LIVE = 0;
    uint8 internal constant LAGGING = 1;
    uint8 internal constant DOWN = 2;
    uint8 internal constant HALTED = 3;

    uint8 internal constant REASON_NONE = 0;
    uint8 internal constant REASON_HALTED = 1;
    uint8 internal constant REASON_STALE = 2;
    uint8 internal constant REASON_UNAVAILABLE = 3;

    uint8 internal constant UNAVAILABLE_NOT_PINNED = 1;
    uint8 internal constant UNAVAILABLE_NOT_SUPPLIED = 2;
    uint8 internal constant UNAVAILABLE_CALLDATA_TOO_LONG = 3;

    uint8 internal constant BOOK_SIDE_BID = 0;
    uint8 internal constant BOOK_SIDE_ASK = 1;

    uint8 internal constant PRICE_KIND_MARK = 0;
    uint8 internal constant PRICE_KIND_ORACLE = 1;
    uint8 internal constant PRICE_KIND_SPOT = 2;

    /// @notice No order status known since `completeSinceMs` (NOT "never placed" or "unfilled" unless
    ///         `completeSinceMs <= orderPlacedAtMs`).
    uint8 internal constant ORDER_STATE_UNKNOWN = 0;
    uint8 internal constant ORDER_STATE_OPEN = 1;
    uint8 internal constant ORDER_STATE_FILLED = 2;
    uint8 internal constant ORDER_STATE_CANCELED = 3;
    uint8 internal constant ORDER_STATE_REJECTED = 4;
    uint8 internal constant ORDER_STATE_OTHER = 5;

    /// @dev Labels as `hlcore` writes them, left-aligned in `bytes32`.
    bytes32 internal constant STATUS_OPEN = bytes32("open");
    bytes32 internal constant STATUS_TRIGGERED = bytes32("triggered");
    bytes32 internal constant STATUS_FILLED = bytes32("filled");
    bytes32 internal constant STATUS_CANCELED = bytes32("canceled");
    bytes32 internal constant STATUS_SCHEDULED_CANCEL = bytes32("scheduledCancel");
    bytes32 internal constant STATUS_REJECTED = bytes32("rejected");

    bytes32 internal constant DIR_OPEN_LONG = bytes32("Open Long");
    bytes32 internal constant DIR_OPEN_SHORT = bytes32("Open Short");
    bytes32 internal constant DIR_CLOSE_LONG = bytes32("Close Long");
    bytes32 internal constant DIR_CLOSE_SHORT = bytes32("Close Short");
    bytes32 internal constant DIR_BUY = bytes32("Buy");
    bytes32 internal constant DIR_SELL = bytes32("Sell");

    bytes32 internal constant TIF_GTC = bytes32("Gtc");
    bytes32 internal constant TIF_IOC = bytes32("Ioc");
    bytes32 internal constant TIF_ALO = bytes32("Alo");

    uint64 internal constant L2_BOOK_PAGE_SIZE = 20;
    uint64 internal constant HISTORY_PAGE_SIZE = 10;
    uint16 internal constant MAX_OPEN_ORDERS_LIMIT = 48;
    uint16 internal constant MAX_USER_OPEN_ORDERS_LIMIT = 40;
    uint64 internal constant MAX_HISTORY_HEIGHTS = 100;

    uint256 internal constant OUT_UINT64 = 32;
    uint256 internal constant OUT_WITHDRAWABLE = 32;
    uint256 internal constant OUT_CORE_USER_EXISTS = 32;
    uint256 internal constant OUT_BBO = 64;
    uint256 internal constant OUT_USER_VAULT_EQUITY = 64;
    uint256 internal constant OUT_SPOT_BALANCE = 96;
    uint256 internal constant OUT_OUTCOME_STATUS = 96;
    uint256 internal constant OUT_FUNDING = 96;
    uint256 internal constant OUT_DELEGATOR_SUMMARY = 128;
    uint256 internal constant OUT_ACCOUNT_MARGIN_SUMMARY = 128;
    uint256 internal constant OUT_BORROW_LEND_USER_STATE = 128;
    uint256 internal constant OUT_FUNDING_INFO = 128;
    uint256 internal constant OUT_POSITION = 160;
    uint256 internal constant OUT_BORROW_LEND_RESERVE_STATE = 256;

    uint256 internal constant OUT_L2_BOOK_INFO = 128;
    uint256 internal constant OUT_L2_BOOK_PAGE = 64 + 96 * uint256(L2_BOOK_PAGE_SIZE); // 1,984 bytes (up to 20 levels)
    uint256 internal constant OUT_FILLS_PAGE = 64 + 640 * uint256(HISTORY_PAGE_SIZE); // 6,464 bytes (up to 10 fills)
    uint256 internal constant OUT_USER_FILLS_INFO = 160;
    uint256 internal constant OUT_ANCHOR = 160;
    uint256 internal constant OUT_ORDER_STATUSES_PAGE = 64 + 576 * uint256(HISTORY_PAGE_SIZE); // 5,824 bytes (up to 10 statuses)
    uint256 internal constant OUT_USER_ORDER_STATUSES_INFO = 64;
    uint256 internal constant OUT_ORDER_STATUS_LOOKUP = 64;
    uint256 internal constant OUT_ORDER_BY_CLOID = 416; // bool + Order(10) + height + completeSinceMs
    uint256 internal constant OUT_FUNDING_HISTORY_PAGE = 64 + 96 * uint256(HISTORY_PAGE_SIZE); // 1,024 bytes (up to 10 payments)
    uint256 internal constant OUT_DYNAMIC_INFO_DEFAULT = 1_024; // perpAssetInfo / spotInfo default cap

    // --------------------------------------------------------- 3. structs & errors

    struct Position {
        int64 szi;
        uint64 entryNtl;
        int64 isolatedRawUsd;
        uint32 leverage;
        bool isIsolated;
    }

    struct SpotBalance {
        uint64 total;
        uint64 hold;
        uint64 entryNtl;
    }

    struct UserVaultEquity {
        uint64 equity;
        uint64 lockedUntilTimestamp;
    }

    struct Withdrawable {
        uint64 withdrawable;
    }

    struct Delegation {
        address validator;
        uint64 amount;
        uint64 lockedUntilTimestamp;
    }

    struct DelegatorSummary {
        uint64 delegated;
        uint64 undelegated;
        uint64 totalPendingWithdrawal;
        uint64 nPendingWithdrawals;
    }

    struct PerpAssetInfo {
        string coin;
        uint32 marginTableId;
        uint8 szDecimals;
        uint8 maxLeverage;
        bool onlyIsolated;
    }

    struct SpotInfo {
        string name;
        uint64[2] tokens;
    }

    struct TokenInfo {
        string name;
        uint64[] spots;
        uint64 deployerTradingFeeShare;
        address deployer;
        address evmContract;
        uint8 szDecimals;
        uint8 weiDecimals;
        int8 evmExtraWeiDecimals;
    }

    struct UserBalance {
        address user;
        uint64 balance;
    }

    struct TokenSupply {
        uint64 maxSupply;
        uint64 totalSupply;
        uint64 circulatingSupply;
        uint64 futureEmissions;
        UserBalance[] nonCirculatingUserBalances;
    }

    struct Bbo {
        uint64 bid;
        uint64 ask;
    }

    struct AccountMarginSummary {
        int64 accountValue;
        uint64 marginUsed;
        uint64 ntlPos;
        int64 rawUsd;
    }

    struct BasisAndValue {
        uint64 basis;
        uint64 value;
    }

    struct BorrowLendUserTokenState {
        BasisAndValue borrow;
        BasisAndValue supply;
    }

    struct BorrowLendReserveState {
        uint64 borrowYearlyRateBps;
        uint64 supplyYearlyRateBps;
        uint64 balance;
        uint64 utilizationBps;
        uint64 oraclePx;
        uint64 ltvBps;
        uint64 totalSupplied;
        uint64 totalBorrowed;
    }

    /// @dev `status`: 0 = never existed, 1 = active, 2 = settled, 3 = settled & pruned.
    /// `settledValue` is scaled by `100_000_000` (1.0). `question` is `type(uint32).max` if standalone/unavailable.
    struct OutcomeStatus {
        uint8 status;
        uint64 settledValue;
        uint32 question;
    }

    struct Point {
        uint64 value;
        uint64 height;
        uint64 timestampMs;
    }

    struct BboPoint {
        uint64 bid;
        uint64 ask;
        uint64 height;
        uint64 timestampMs;
    }

    struct Level {
        uint64 px;
        uint64 sz;
        uint64 n;
    }

    /// @notice One fill at HyperEVM integer scales (`px`/`sz` at `l2BookInfo` decimals; perp money fields at `1e6` USD;
    /// spot/outcome money fields in token wei; `fee` includes `builderFee`; `startPosition` at `10^szDecimals` for
    /// perps or base token wei for spot/outcomes).
    struct Fill {
        uint32 asset;
        uint64 px;
        uint64 sz;
        bool isBuy;
        uint64 time;
        int128 startPosition;
        bytes32 dir;
        int64 closedPnl;
        bytes32 hash;
        uint64 oid;
        bool crossed;
        int64 fee;
        uint64 tid;
        uint64 feeToken;
        uint64 twapId;
        uint128 cloid;
        int64 builderFee;
        address liquidatedUser;
        address builder;
        int64 deployerFee;
    }

    /// @notice One order status change at HyperEVM integer scales (`limitPx`, `sz`, `origSz`, `triggerPx` at
    /// `l2BookInfo` decimals; left-aligned `bytes32` strings; millisecond timestamps).
    struct OrderStatus {
        uint32 asset;
        bool isBuy;
        uint64 limitPx;
        uint64 sz;
        uint64 origSz;
        uint64 oid;
        uint64 timestamp;
        uint64 statusTimestamp;
        bytes32 status;
        bytes32 orderType;
        bytes32 tif;
        bool reduceOnly;
        uint128 cloid;
        bool isTrigger;
        uint64 triggerPx;
        bytes32 triggerCondition;
        bool isPositionTpsl;
        uint64 height;
    }

    /// @notice An order joined from the book and its latest status at HyperEVM integer scales.
    /// @dev `state`: `0 = Unknown` (no status known since `completeSinceMs` — NOT "never placed" or "unfilled"),
    ///      `1 = Open`, `2 = Filled`, `3 = Canceled`, `4 = Rejected`, `5 = Other`. `filledSz` (`origSz - sz`) is
    ///      only populated while the order is on the book or within the bounded status history window
    ///      (`orderStatusesAnchor().windowMs` / `maxItems`).
    struct Order {
        uint128 cloid;
        uint64 oid;
        bool isBuy;
        uint64 sz;
        uint64 limitPx;
        uint8 state;
        bytes32 status;
        uint64 origSz;
        uint64 filledSz;
        uint64 statusHeight;
    }

    struct OpenOrder {
        uint32 asset;
        Order order;
    }

    /// @notice One hourly funding payment of a perp (`rate` at `1e10`, positive when longs pay shorts).
    struct Funding {
        int64 rate;
        uint64 timeMs;
        uint64 height;
    }

    struct Anchor {
        uint64 height;
        bytes32 digest;
        uint64 windowMs;
        uint64 maxItems;
        uint64 sinceMs;
    }

    struct CoreStatus {
        uint8 status;
        uint8 reason;
        uint64 since;
        uint64 coreHeight;
        uint64 coreTimeMs;
        uint64 blocksSincePin;
        uint64 coreAgeMs;
        uint64 epoch;
    }

    struct CoreSnapshot {
        uint64 height;
        uint64 timestampMs;
        uint64 pinnedAt;
        uint64 pinnedBlock;
        uint64 epoch;
    }

    error ReadFailed(address at, bytes input);
    error MalformedReply(address at, uint256 length);
    error CoreNotLive(uint8 status, uint64 coreAgeMs);
    error GracePeriodNotOver(uint64 since, uint256 readyAt);
    error InvalidHistoryRange(uint64 from, uint64 to);

    // --------------------------------------------------------- 4. low-level read primitives

    /// @notice Low-level non-reverting read capped at live `0xE15.readCost(atAddr, input.length, maxOutput)`.
    /// @dev Reverts `ReadFailed` if `0xE15.readCost` reverts or the caller did not leave enough gas for the read
    ///      to run under EIP-150's 63/64 rule, preventing gas-starvation coercion into a false `ok == false`.
    ///      Returns `(false, "")` if `readCost` returns a non-64-byte reply or the precompile returns empty bytes.
    function tryRead(
        address atAddr,
        bytes memory input,
        uint256 maxOutput
    ) internal view returns (bool ok, bytes memory output) {
        if (maxOutput > MAX_OUTPUT) maxOutput = MAX_OUTPUT;
        uint256 effectiveOut = maxOutput < 32 ? 32 : maxOutput;
        if (input.length > type(uint64).max) revert ReadFailed(atAddr, input);
        bytes memory quote;
        (ok, quote) = CORE_ADDRESS.staticcall(
            abi.encodeCall(IEL1Read.readCost, (atAddr, uint64(input.length), uint64(effectiveOut)))
        );
        if (!ok) revert ReadFailed(atAddr, input);
        if (quote.length != 64) return (false, "");
        (uint64 gasLimit,) = abi.decode(quote, (uint64, uint64));
        uint256 available = gasleft();
        if (available < 3_000 || ((available - 3_000) * 63) / 64 < gasLimit) revert ReadFailed(atAddr, input);
        (ok, output) = atAddr.staticcall{gas: gasLimit}(input);
        if (output.length == 0) ok = false;
    }

    /// @notice Low-level reverting read capped at live `0xE15.readCost(atAddr, input.length, maxOutput)`.
    function read(address atAddr, bytes memory input, uint256 maxOutput) internal view returns (bytes memory output) {
        bool ok;
        (ok, output) = tryRead(atAddr, input, maxOutput);
        if (!ok) revert ReadFailed(atAddr, input);
    }

    /// @notice Liveness-checked low-level read. Reverts `IEL1Read.NotLive` on outage/staleness, or `ReadFailed`.
    function read(
        address atAddr,
        bytes memory input,
        uint256 maxOutput,
        uint64 maxCoreAgeMs
    ) internal view returns (bytes memory output) {
        requireLive(maxCoreAgeMs);
        return read(atAddr, input, maxOutput);
    }

    /// @notice Absolute page index (`seq / 10`) for `userFills`, `userTwapSliceFills`, `userOrderStatuses`,
    ///         and `fundingHistory`.
    /// @dev Pages are absolute and bounded by each feed's retention window (`fillsAnchor()` / `orderStatusesAnchor()` /
    ///      `fundingAnchor()`). The oldest retained page can be partially evicted, so index item `seq` within its page
    ///      at `seq - max(first, page * HISTORY_PAGE_SIZE)` (not `seq % 10`). When a user's entire retained history
    ///      expires, both `first` and `next` reset to `0`.
    function historyPage(
        uint64 seq
    ) internal pure returns (uint64) {
        return seq / HISTORY_PAGE_SIZE;
    }

    // --------------------------------------------------------- 5. 0xE15 liveness & metadata

    /// @notice Reverts `IEL1Read.NotLive` unless no outage is reported and snapshot age `<= maxCoreAgeMs`.
    function requireLive(
        uint64 maxCoreAgeMs
    ) internal view returns (uint64 coreHeight, uint64 coreTimeMs) {
        return CORE.requireLive(maxCoreAgeMs);
    }

    /// @notice Reverts if HyperCore is halted, not `LIVE`, unpinned (`coreHeight == 0`), older than `maxCoreAgeMs`,
    ///         or still inside `gracePeriodSeconds` after the last outage/recovery transition (`since`).
    function requireLiveWithGrace(
        uint64 maxCoreAgeMs,
        uint64 gracePeriodSeconds
    ) internal view returns (uint64 coreHeight, uint64 coreTimeMs) {
        CoreStatus memory s = status();
        if (s.status != LIVE || s.coreHeight == 0 || s.coreAgeMs > maxCoreAgeMs) {
            revert CoreNotLive(s.status, s.coreAgeMs);
        }
        if (s.since != 0) {
            uint256 readyAt = uint256(s.since) + uint256(gracePeriodSeconds);
            if (block.timestamp < readyAt) revert GracePeriodNotOver(s.since, readyAt);
        }
        return (s.coreHeight, s.coreTimeMs);
    }

    /// @notice Returns the full oracle status from `0xE15` (never reverts).
    function status() internal view returns (CoreStatus memory s) {
        (s.status, s.reason, s.since, s.coreHeight, s.coreTimeMs, s.blocksSincePin, s.coreAgeMs, s.epoch) =
            CORE.status();
    }

    /// @notice Returns the snapshot pinned `pinsAgo` new-height pins ago (`0` = latest).
    function coreBlock(
        uint64 pinsAgo
    ) internal view returns (CoreSnapshot memory snap) {
        (snap.height, snap.timestampMs, snap.pinnedAt, snap.pinnedBlock, snap.epoch) = CORE.coreBlock(pinsAgo);
    }

    /// @notice Returns the newest snapshot with `height <= atHeight` within the latest 36,000 pins.
    function coreBlockAt(
        uint64 atHeight
    ) internal view returns (CoreSnapshot memory snap) {
        (snap.height, snap.timestampMs, snap.pinnedAt, snap.pinnedBlock, snap.epoch) = CORE.coreBlockAt(atHeight);
    }

    /// @notice Queries the live gas price for a read from `0xE15`.
    function readCost(
        address readAddr,
        uint64 inputLen,
        uint64 outputLen
    ) internal view returns (uint64 gas, uint64 calldataGas) {
        return CORE.readCost(readAddr, inputLen, outputLen);
    }

    /// @notice Returns this block's sequencer-attested timestamp in milliseconds (`blockTimeMs() / 1000 == block.timestamp`).
    function blockTimeMs() internal view returns (uint64 timeMs) {
        return CORE.blockTimeMs();
    }

    // --------------------------------------------------------- 6. HyperEVM reads (0x800–0x814)

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function position(address user, uint16 perp) internal view returns (Position memory) {
        return abi.decode(_readStatic(POSITION, abi.encode(user, perp), OUT_POSITION), (Position));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryPosition2(address user, uint32 perp) internal view returns (bool ok, Position memory pos) {
        bytes memory out;
        (ok, out) = _tryStatic(POSITION2, abi.encode(user, perp), OUT_POSITION);
        if (ok) pos = abi.decode(out, (Position));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function position2(address user, uint32 perp) internal view returns (Position memory pos) {
        bool ok;
        (ok, pos) = tryPosition2(user, perp);
        if (!ok) revert ReadFailed(POSITION2, abi.encode(user, perp));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function trySpotBalance(address user, uint64 token) internal view returns (bool ok, SpotBalance memory bal) {
        bytes memory out;
        (ok, out) = _tryStatic(SPOT_BALANCE, abi.encode(user, token), OUT_SPOT_BALANCE);
        if (ok) bal = abi.decode(out, (SpotBalance));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function spotBalance(address user, uint64 token) internal view returns (SpotBalance memory bal) {
        bool ok;
        (ok, bal) = trySpotBalance(user, token);
        if (!ok) revert ReadFailed(SPOT_BALANCE, abi.encode(user, token));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function userVaultEquity(address user, address vault) internal view returns (UserVaultEquity memory) {
        return abi.decode(
            _readStatic(USER_VAULT_EQUITY, abi.encode(user, vault), OUT_USER_VAULT_EQUITY), (UserVaultEquity)
        );
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryWithdrawable(
        address user
    ) internal view returns (bool ok, Withdrawable memory w) {
        bytes memory out;
        (ok, out) = _tryStatic(WITHDRAWABLE, abi.encode(user), OUT_WITHDRAWABLE);
        if (ok) w = abi.decode(out, (Withdrawable));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function withdrawable(
        address user
    ) internal view returns (Withdrawable memory w) {
        bool ok;
        (ok, w) = tryWithdrawable(user);
        if (!ok) revert ReadFailed(WITHDRAWABLE, abi.encode(user));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function delegations(
        address user
    ) internal view returns (Delegation[] memory) {
        (bool ok, bytes memory out) = _tryArray(DELEGATIONS, abi.encode(user), MAX_OUTPUT, 96);
        if (!ok) revert ReadFailed(DELEGATIONS, abi.encode(user));
        return abi.decode(out, (Delegation[]));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function delegatorSummary(
        address user
    ) internal view returns (DelegatorSummary memory) {
        return abi.decode(_readStatic(DELEGATOR_SUMMARY, abi.encode(user), OUT_DELEGATOR_SUMMARY), (DelegatorSummary));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryMarkPx(
        uint32 index
    ) internal view returns (bool ok, uint64 px) {
        return _tryUint64(MARK_PX, abi.encode(index));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function markPx(
        uint32 index
    ) internal view returns (uint64 px) {
        bool ok;
        (ok, px) = tryMarkPx(index);
        if (!ok) revert ReadFailed(MARK_PX, abi.encode(index));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryOraclePx(
        uint32 index
    ) internal view returns (bool ok, uint64 px) {
        return _tryUint64(ORACLE_PX, abi.encode(index));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function oraclePx(
        uint32 index
    ) internal view returns (uint64 px) {
        bool ok;
        (ok, px) = tryOraclePx(index);
        if (!ok) revert ReadFailed(ORACLE_PX, abi.encode(index));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function trySpotPx(
        uint32 index
    ) internal view returns (bool ok, uint64 px) {
        return _tryUint64(SPOT_PX, abi.encode(index));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function spotPx(
        uint32 index
    ) internal view returns (uint64 px) {
        bool ok;
        (ok, px) = trySpotPx(index);
        if (!ok) revert ReadFailed(SPOT_PX, abi.encode(index));
    }

    function tryL1BlockNumber() internal view returns (bool ok, uint64 height) {
        return _tryUint64(L1_BLOCK_NUMBER, "");
    }

    function l1BlockNumber() internal view returns (uint64 height) {
        bool ok;
        (ok, height) = tryL1BlockNumber();
        if (!ok) revert ReadFailed(L1_BLOCK_NUMBER, "");
    }

    function perpAssetInfo(
        uint32 perp
    ) internal view returns (PerpAssetInfo memory) {
        return abi.decode(read(PERP_ASSET_INFO, abi.encode(perp), OUT_DYNAMIC_INFO_DEFAULT), (PerpAssetInfo));
    }

    function spotInfo(
        uint32 spot
    ) internal view returns (SpotInfo memory) {
        return abi.decode(read(SPOT_INFO, abi.encode(spot), OUT_DYNAMIC_INFO_DEFAULT), (SpotInfo));
    }

    function tokenInfo(
        uint32 token
    ) internal view returns (TokenInfo memory) {
        return abi.decode(read(TOKEN_INFO, abi.encode(token), MAX_OUTPUT), (TokenInfo));
    }

    function tokenSupply(
        uint32 token
    ) internal view returns (TokenSupply memory) {
        return abi.decode(read(TOKEN_SUPPLY, abi.encode(token), MAX_OUTPUT), (TokenSupply));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryBbo(
        uint32 asset
    ) internal view returns (bool ok, Bbo memory b) {
        bytes memory out;
        (ok, out) = _tryStatic(BBO, abi.encode(asset), OUT_BBO);
        if (ok) b = abi.decode(out, (Bbo));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function bbo(
        uint32 asset
    ) internal view returns (Bbo memory b) {
        bool ok;
        (ok, b) = tryBbo(asset);
        if (!ok) revert ReadFailed(BBO, abi.encode(asset));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryAccountMarginSummary(
        uint32 perpDexIndex,
        address user
    ) internal view returns (bool ok, AccountMarginSummary memory summary) {
        bytes memory out;
        (ok, out) = _tryStatic(ACCOUNT_MARGIN_SUMMARY, abi.encode(perpDexIndex, user), OUT_ACCOUNT_MARGIN_SUMMARY);
        if (ok) summary = abi.decode(out, (AccountMarginSummary));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function accountMarginSummary(
        uint32 perpDexIndex,
        address user
    ) internal view returns (AccountMarginSummary memory summary) {
        bool ok;
        (ok, summary) = tryAccountMarginSummary(perpDexIndex, user);
        if (!ok) revert ReadFailed(ACCOUNT_MARGIN_SUMMARY, abi.encode(perpDexIndex, user));
    }

    function coreUserExists(
        address user
    ) internal view returns (bool) {
        return abi.decode(_readStatic(CORE_USER_EXISTS, abi.encode(user), OUT_CORE_USER_EXISTS), (bool));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function borrowLendUserState(address user, uint64 token) internal view returns (BorrowLendUserTokenState memory) {
        return abi.decode(
            _readStatic(BORROW_LEND_USER_STATE, abi.encode(user, token), OUT_BORROW_LEND_USER_STATE),
            (BorrowLendUserTokenState)
        );
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function borrowLendReserveState(
        uint64 token
    ) internal view returns (BorrowLendReserveState memory) {
        return abi.decode(
            _readStatic(BORROW_LEND_RESERVE_STATE, abi.encode(token), OUT_BORROW_LEND_RESERVE_STATE),
            (BorrowLendReserveState)
        );
    }

    function tryOutcomeStatus(
        uint32 outcome
    ) internal view returns (bool ok, OutcomeStatus memory st) {
        bytes memory out;
        (ok, out) = _tryStatic(OUTCOME_STATUS, abi.encode(outcome), OUT_OUTCOME_STATUS);
        if (ok) st = abi.decode(out, (OutcomeStatus));
    }

    function outcomeStatus(
        uint32 outcome
    ) internal view returns (OutcomeStatus memory st) {
        bool ok;
        (ok, st) = tryOutcomeStatus(outcome);
        if (!ok) revert ReadFailed(OUTCOME_STATUS, abi.encode(outcome));
    }

    // --------------------------------------------------------- 7. Elysium dispatcher (0x8EF)

    function at(
        address readAddr,
        uint64 height,
        bytes memory input,
        uint256 maxInnerOutput
    ) internal view returns (bytes memory answer) {
        uint256 paddedMax = (maxInnerOutput + 31) & ~uint256(31);
        bytes memory out =
            read(DISPATCHER, abi.encodeCall(IElysiumDispatcher.at, (readAddr, height, input)), 64 + paddedMax);
        if (out.length < 64) revert MalformedReply(DISPATCHER, out.length);
        uint256 offset;
        uint256 len;
        assembly {
            offset := mload(add(out, 32))
            len := mload(add(out, 64))
        }
        if (offset != 32 || len > out.length - 64 || out.length != 64 + ((len + 31) & ~uint256(31))) {
            revert MalformedReply(DISPATCHER, out.length);
        }
        answer = abi.decode(out, (bytes));
    }

    function tryMarkPxAt(uint32 index, uint64 height) internal view returns (bool ok, uint64 px) {
        return _tryPxAt(MARK_PX, index, height);
    }

    function markPxAt(uint32 index, uint64 height) internal view returns (uint64 px) {
        bool ok;
        (ok, px) = tryMarkPxAt(index, height);
        if (!ok) {
            revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.at, (MARK_PX, height, abi.encode(index))));
        }
    }

    function tryOraclePxAt(uint32 index, uint64 height) internal view returns (bool ok, uint64 px) {
        return _tryPxAt(ORACLE_PX, index, height);
    }

    function oraclePxAt(uint32 index, uint64 height) internal view returns (uint64 px) {
        bool ok;
        (ok, px) = tryOraclePxAt(index, height);
        if (!ok) {
            revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.at, (ORACLE_PX, height, abi.encode(index))));
        }
    }

    function trySpotPxAt(uint32 index, uint64 height) internal view returns (bool ok, uint64 px) {
        return _tryPxAt(SPOT_PX, index, height);
    }

    function spotPxAt(uint32 index, uint64 height) internal view returns (uint64 px) {
        bool ok;
        (ok, px) = trySpotPxAt(index, height);
        if (!ok) {
            revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.at, (SPOT_PX, height, abi.encode(index))));
        }
    }

    function tryBboAt(uint32 asset, uint64 height) internal view returns (bool ok, Bbo memory b) {
        bytes memory inner;
        (ok, inner) = _tryAt(BBO, abi.encode(asset), height, OUT_BBO);
        if (ok) b = abi.decode(inner, (Bbo));
    }

    function bboAt(uint32 asset, uint64 height) internal view returns (Bbo memory b) {
        bool ok;
        (ok, b) = tryBboAt(asset, height);
        if (!ok) revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.at, (BBO, height, abi.encode(asset))));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryFundingRate(
        uint32 perp
    ) internal view returns (bool ok, Funding memory latest) {
        bytes memory out;
        (ok, out) = _tryStatic(DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingRate, (perp)), OUT_FUNDING);
        if (ok) latest = abi.decode(out, (Funding));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function fundingRate(
        uint32 perp
    ) internal view returns (Funding memory latest) {
        bool ok;
        (ok, latest) = tryFundingRate(perp);
        if (!ok) revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingRate, (perp)));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryFundingInfo(
        uint32 perp
    ) internal view returns (bool ok, bytes32 coin, uint64 first, uint64 next, uint64 height) {
        bytes memory out;
        (ok, out) = _tryStatic(DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingInfo, (perp)), OUT_FUNDING_INFO);
        if (ok) (coin, first, next, height) = abi.decode(out, (bytes32, uint64, uint64, uint64));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function fundingInfo(
        uint32 perp
    ) internal view returns (bytes32 coin, uint64 first, uint64 next, uint64 height) {
        bool ok;
        (ok, coin, first, next, height) = tryFundingInfo(perp);
        if (!ok) revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingInfo, (perp)));
    }

    function tryFundingHistory(uint32 perp, uint64 page) internal view returns (bool ok, Funding[] memory payments) {
        bytes memory out;
        (ok, out) = _tryArray(
            DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingHistory, (perp, page)), OUT_FUNDING_HISTORY_PAGE, 96
        );
        if (ok) payments = abi.decode(out, (Funding[]));
    }

    function fundingHistory(uint32 perp, uint64 page) internal view returns (Funding[] memory payments) {
        bool ok;
        (ok, payments) = tryFundingHistory(perp, page);
        if (!ok) revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingHistory, (perp, page)));
    }

    function tryFundingAnchor() internal view returns (bool ok, Anchor memory anchor) {
        bytes memory out;
        (ok, out) = _tryStatic(DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingAnchor, ()), OUT_ANCHOR);
        if (ok) anchor = abi.decode(out, (Anchor));
    }

    function fundingAnchor() internal view returns (Anchor memory anchor) {
        bool ok;
        (ok, anchor) = tryFundingAnchor();
        if (!ok) revert ReadFailed(DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingAnchor, ()));
    }

    // --------------------------------------------------------- 8. Elysium extended reads (0x8F0–0x8FF)

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryL2Book(uint32 asset, uint8 side, uint64 page) internal view returns (bool ok, Level[] memory levels) {
        bytes memory out;
        (ok, out) = _tryArray(L2_BOOK, abi.encode(asset, side, page), OUT_L2_BOOK_PAGE, 96);
        if (ok) levels = abi.decode(out, (Level[]));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function l2Book(uint32 asset, uint8 side, uint64 page) internal view returns (Level[] memory levels) {
        bool ok;
        (ok, levels) = tryL2Book(asset, side, page);
        if (!ok) revert ReadFailed(L2_BOOK, abi.encode(asset, side, page));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryL2BookInfo(
        uint32 asset
    ) internal view returns (bool ok, uint8 pxDecimals, uint8 szDecimals, uint64 bidLevels, uint64 askLevels) {
        bytes memory out;
        (ok, out) = _tryStatic(L2_BOOK_INFO, abi.encode(asset), OUT_L2_BOOK_INFO);
        if (ok) (pxDecimals, szDecimals, bidLevels, askLevels) = abi.decode(out, (uint8, uint8, uint64, uint64));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function l2BookInfo(
        uint32 asset
    ) internal view returns (uint8 pxDecimals, uint8 szDecimals, uint64 bidLevels, uint64 askLevels) {
        bool ok;
        (ok, pxDecimals, szDecimals, bidLevels, askLevels) = tryL2BookInfo(asset);
        if (!ok) revert ReadFailed(L2_BOOK_INFO, abi.encode(asset));
    }

    function tryUserFills(address user, uint64 page) internal view returns (bool ok, Fill[] memory fills) {
        bytes memory out;
        (ok, out) = _tryArray(USER_FILLS, abi.encode(user, page), OUT_FILLS_PAGE, 640);
        if (ok) fills = abi.decode(out, (Fill[]));
    }

    function userFills(address user, uint64 page) internal view returns (Fill[] memory fills) {
        bool ok;
        (ok, fills) = tryUserFills(user, page);
        if (!ok) revert ReadFailed(USER_FILLS, abi.encode(user, page));
    }

    function tryUserTwapSliceFills(address user, uint64 page) internal view returns (bool ok, Fill[] memory fills) {
        bytes memory out;
        (ok, out) = _tryArray(USER_TWAP_SLICE_FILLS, abi.encode(user, page), OUT_FILLS_PAGE, 640);
        if (ok) fills = abi.decode(out, (Fill[]));
    }

    function userTwapSliceFills(address user, uint64 page) internal view returns (Fill[] memory fills) {
        bool ok;
        (ok, fills) = tryUserTwapSliceFills(user, page);
        if (!ok) revert ReadFailed(USER_TWAP_SLICE_FILLS, abi.encode(user, page));
    }

    function tryUserFillsInfo(
        address user
    ) internal view returns (bool ok, uint64 first, uint64 next, uint64 twapFirst, uint64 twapNext, uint64 height) {
        bytes memory out;
        (ok, out) = _tryStatic(USER_FILLS_INFO, abi.encode(user), OUT_USER_FILLS_INFO);
        if (ok) (first, next, twapFirst, twapNext, height) = abi.decode(out, (uint64, uint64, uint64, uint64, uint64));
    }

    function userFillsInfo(
        address user
    ) internal view returns (uint64 first, uint64 next, uint64 twapFirst, uint64 twapNext, uint64 height) {
        bool ok;
        (ok, first, next, twapFirst, twapNext, height) = tryUserFillsInfo(user);
        if (!ok) revert ReadFailed(USER_FILLS_INFO, abi.encode(user));
    }

    function tryFillsAnchor() internal view returns (bool ok, Anchor memory anchor) {
        bytes memory out;
        (ok, out) = _tryStatic(FILLS_ANCHOR, "", OUT_ANCHOR);
        if (ok) anchor = abi.decode(out, (Anchor));
    }

    function fillsAnchor() internal view returns (Anchor memory anchor) {
        bool ok;
        (ok, anchor) = tryFillsAnchor();
        if (!ok) revert ReadFailed(FILLS_ANCHOR, "");
    }

    function tryUserOrderStatuses(
        address user,
        uint64 page
    ) internal view returns (bool ok, OrderStatus[] memory statuses) {
        bytes memory out;
        (ok, out) = _tryArray(USER_ORDER_STATUSES, abi.encode(user, page), OUT_ORDER_STATUSES_PAGE, 576);
        if (ok) statuses = abi.decode(out, (OrderStatus[]));
    }

    function userOrderStatuses(address user, uint64 page) internal view returns (OrderStatus[] memory statuses) {
        bool ok;
        (ok, statuses) = tryUserOrderStatuses(user, page);
        if (!ok) revert ReadFailed(USER_ORDER_STATUSES, abi.encode(user, page));
    }

    function tryUserOrderStatusesInfo(
        address user
    ) internal view returns (bool ok, uint64 first, uint64 next) {
        bytes memory out;
        (ok, out) = _tryStatic(USER_ORDER_STATUSES_INFO, abi.encode(user), OUT_USER_ORDER_STATUSES_INFO);
        if (ok) (first, next) = abi.decode(out, (uint64, uint64));
    }

    function userOrderStatusesInfo(
        address user
    ) internal view returns (uint64 first, uint64 next) {
        bool ok;
        (ok, first, next) = tryUserOrderStatusesInfo(user);
        if (!ok) revert ReadFailed(USER_ORDER_STATUSES_INFO, abi.encode(user));
    }

    function tryOrderStatusByOid(address user, uint64 oid) internal view returns (bool ok, bool found, uint64 seq) {
        bytes memory out;
        (ok, out) = _tryStatic(ORDER_STATUS_BY_OID, abi.encode(user, oid), OUT_ORDER_STATUS_LOOKUP);
        if (ok) (found, seq) = abi.decode(out, (bool, uint64));
    }

    function orderStatusByOid(address user, uint64 oid) internal view returns (bool found, uint64 seq) {
        bool ok;
        (ok, found, seq) = tryOrderStatusByOid(user, oid);
        if (!ok) revert ReadFailed(ORDER_STATUS_BY_OID, abi.encode(user, oid));
    }

    function tryOrderStatusByCloid(
        address user,
        uint128 cloid
    ) internal view returns (bool ok, bool found, uint64 seq) {
        bytes memory out;
        (ok, out) = _tryStatic(ORDER_STATUS_BY_CLOID, abi.encode(user, cloid), OUT_ORDER_STATUS_LOOKUP);
        if (ok) (found, seq) = abi.decode(out, (bool, uint64));
    }

    function orderStatusByCloid(address user, uint128 cloid) internal view returns (bool found, uint64 seq) {
        bool ok;
        (ok, found, seq) = tryOrderStatusByCloid(user, cloid);
        if (!ok) revert ReadFailed(ORDER_STATUS_BY_CLOID, abi.encode(user, cloid));
    }

    function tryOrderStatusesAnchor() internal view returns (bool ok, Anchor memory anchor) {
        bytes memory out;
        (ok, out) = _tryStatic(ORDER_STATUSES_ANCHOR, "", OUT_ANCHOR);
        if (ok) anchor = abi.decode(out, (Anchor));
    }

    function orderStatusesAnchor() internal view returns (Anchor memory anchor) {
        bool ok;
        (ok, anchor) = tryOrderStatusesAnchor();
        if (!ok) revert ReadFailed(ORDER_STATUSES_ANCHOR, "");
    }

    /// @notice Non-reverting lookup of an order by `cloid`, joined from the book and bounded status history.
    /// @dev Status retention is bounded by `orderStatusesAnchor().windowMs`, per-user `maxItems` (e.g. ~1 h / 1,000
    ///      statuses), and node history (shortened by restarts/failovers). Once a completed order leaves that window,
    ///      this returns `working == false`, `order.state == ORDER_STATE_UNKNOWN (0)`, and `order.filledSz == 0`.
    ///      `state == 0` means "no status known since `completeSinceMs`", NOT "never placed" or "unfilled" — only treat
    ///      absence as conclusive when `completeSinceMs` is at or before the order's placement time.
    function tryOrderByCloid(
        address user,
        uint32 asset,
        uint128 cloid
    ) internal view returns (bool ok, bool working, Order memory order, uint64 height, uint64 completeSinceMs) {
        bytes memory out;
        (ok, out) = _tryStatic(ORDER_BY_CLOID, abi.encode(user, asset, cloid), OUT_ORDER_BY_CLOID);
        if (ok) (working, order, height, completeSinceMs) = abi.decode(out, (bool, Order, uint64, uint64));
    }

    /// @notice Reverting lookup of an order by `cloid` (see {tryOrderByCloid} for `completeSinceMs` and bounded
    ///         status-window semantics).
    function orderByCloid(
        address user,
        uint32 asset,
        uint128 cloid
    ) internal view returns (bool working, Order memory order, uint64 height, uint64 completeSinceMs) {
        bool ok;
        (ok, working, order, height, completeSinceMs) = tryOrderByCloid(user, asset, cloid);
        if (!ok) revert ReadFailed(ORDER_BY_CLOID, abi.encode(user, asset, cloid));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryOpenOrders(
        address user,
        uint32 asset,
        uint16 limit
    ) internal view returns (bool ok, Order[] memory orders, uint64 height, bool truncated) {
        uint256 effective = limit > MAX_OPEN_ORDERS_LIMIT ? MAX_OPEN_ORDERS_LIMIT : limit;
        bytes memory out;
        (ok, out) = _tryOrderTuple(OPEN_ORDERS, abi.encode(user, asset, limit), 128 + 320 * effective, 320);
        if (ok) (orders, height, truncated) = abi.decode(out, (Order[], uint64, bool));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function openOrders(
        address user,
        uint32 asset,
        uint16 limit
    ) internal view returns (Order[] memory orders, uint64 height, bool truncated) {
        bool ok;
        (ok, orders, height, truncated) = tryOpenOrders(user, asset, limit);
        if (!ok) revert ReadFailed(OPEN_ORDERS, abi.encode(user, asset, limit));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function tryUserOpenOrders(
        address user,
        uint32 start,
        uint16 limit
    ) internal view returns (bool ok, OpenOrder[] memory orders, uint64 height, uint32 total) {
        uint256 effective = limit > MAX_USER_OPEN_ORDERS_LIMIT ? MAX_USER_OPEN_ORDERS_LIMIT : limit;
        bytes memory out;
        (ok, out) = _tryOrderTuple(USER_OPEN_ORDERS, abi.encode(user, start, limit), 128 + 352 * effective, 352);
        if (ok) (orders, height, total) = abi.decode(out, (OpenOrder[], uint64, uint32));
    }

    /// @dev Does not check `requireLive`; guard at your entrypoint with your protocol's freshness policy.
    function userOpenOrders(
        address user,
        uint32 start,
        uint16 limit
    ) internal view returns (OpenOrder[] memory orders, uint64 height, uint32 total) {
        bool ok;
        (ok, orders, height, total) = tryUserOpenOrders(user, start, limit);
        if (!ok) revert ReadFailed(USER_OPEN_ORDERS, abi.encode(user, start, limit));
    }

    function tryPriceRange(
        uint8 kind,
        uint32 index,
        uint64 from,
        uint64 to
    ) internal view returns (bool ok, Point[] memory points) {
        uint256 count = _rangeCount(from, to);
        bytes memory out;
        (ok, out) = _tryArray(PRICE_RANGE, abi.encode(kind, index, from, to), 64 + 96 * count, 96);
        if (ok) points = abi.decode(out, (Point[]));
    }

    function priceRange(
        uint8 kind,
        uint32 index,
        uint64 from,
        uint64 to
    ) internal view returns (Point[] memory points) {
        bool ok;
        (ok, points) = tryPriceRange(kind, index, from, to);
        if (!ok) revert ReadFailed(PRICE_RANGE, abi.encode(kind, index, from, to));
    }

    function tryBboRange(
        uint32 asset,
        uint64 from,
        uint64 to
    ) internal view returns (bool ok, BboPoint[] memory points) {
        uint256 count = _rangeCount(from, to);
        bytes memory out;
        (ok, out) = _tryArray(BBO_RANGE, abi.encode(asset, from, to), 64 + 128 * count, 128);
        if (ok) points = abi.decode(out, (BboPoint[]));
    }

    function bboRange(uint32 asset, uint64 from, uint64 to) internal view returns (BboPoint[] memory points) {
        bool ok;
        (ok, points) = tryBboRange(asset, from, to);
        if (!ok) revert ReadFailed(BBO_RANGE, abi.encode(asset, from, to));
    }

    // --------------------------------------------------------- internals

    function _tryStatic(
        address atAddr,
        bytes memory input,
        uint256 expectedLen
    ) private view returns (bool ok, bytes memory out) {
        (ok, out) = tryRead(atAddr, input, expectedLen);
        if (ok && out.length != expectedLen) revert MalformedReply(atAddr, out.length);
    }

    function _readStatic(
        address atAddr,
        bytes memory input,
        uint256 expectedLen
    ) private view returns (bytes memory out) {
        bool ok;
        (ok, out) = _tryStatic(atAddr, input, expectedLen);
        if (!ok) revert ReadFailed(atAddr, input);
    }

    function _tryArray(
        address atAddr,
        bytes memory input,
        uint256 maxOutput,
        uint256 elemBytes
    ) private view returns (bool ok, bytes memory out) {
        (ok, out) = tryRead(atAddr, input, maxOutput);
        if (!ok) return (false, out);
        if (out.length < 64) revert MalformedReply(atAddr, out.length);
        uint256 offset;
        uint256 len;
        assembly {
            offset := mload(add(out, 32))
            len := mload(add(out, 64))
        }
        if (offset != 32 || len > (out.length - 64) / elemBytes || out.length != 64 + len * elemBytes) {
            revert MalformedReply(atAddr, out.length);
        }
    }

    function _tryOrderTuple(
        address atAddr,
        bytes memory input,
        uint256 maxOutput,
        uint256 elemBytes
    ) private view returns (bool ok, bytes memory out) {
        (ok, out) = tryRead(atAddr, input, maxOutput);
        if (!ok) return (false, out);
        if (out.length < 128) revert MalformedReply(atAddr, out.length);
        uint256 offset;
        uint256 len;
        assembly {
            offset := mload(add(out, 32))
            len := mload(add(out, 128))
        }
        if (offset != 96 || len > (out.length - 128) / elemBytes || out.length != 128 + len * elemBytes) {
            revert MalformedReply(atAddr, out.length);
        }
    }

    function _tryAt(
        address target,
        bytes memory innerIn,
        uint64 height,
        uint256 innerLen
    ) private view returns (bool ok, bytes memory inner) {
        bytes memory out;
        (ok, out) = tryRead(DISPATCHER, abi.encodeCall(IElysiumDispatcher.at, (target, height, innerIn)), 64 + innerLen);
        if (!ok) return (false, inner);
        if (out.length != 64 + innerLen) revert MalformedReply(DISPATCHER, out.length);
        uint256 offset;
        uint256 len;
        assembly {
            offset := mload(add(out, 32))
            len := mload(add(out, 64))
        }
        if (offset != 32 || len != innerLen) revert MalformedReply(DISPATCHER, out.length);
        inner = abi.decode(out, (bytes));
    }

    function _tryUint64(address atAddr, bytes memory input) private view returns (bool ok, uint64 val) {
        bytes memory out;
        (ok, out) = _tryStatic(atAddr, input, OUT_UINT64);
        if (ok) val = abi.decode(out, (uint64));
    }

    function _tryPxAt(address target, uint32 index, uint64 height) private view returns (bool ok, uint64 px) {
        bytes memory inner;
        (ok, inner) = _tryAt(target, abi.encode(index), height, OUT_UINT64);
        if (ok) px = abi.decode(inner, (uint64));
    }

    function _rangeCount(uint64 from, uint64 to) private pure returns (uint256) {
        if (to < from || uint256(to) - uint256(from) >= MAX_HISTORY_HEIGHTS) {
            revert InvalidHistoryRange(from, to);
        }
        return uint256(to) - uint256(from) + 1;
    }
}
