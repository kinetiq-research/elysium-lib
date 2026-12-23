// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IEL1Read} from "../../src/interfaces/IEL1Read.sol";
import {IElysiumDispatcher} from "../../src/interfaces/IElysiumDispatcher.sol";
import {EL1Read} from "../../src/libraries/EL1Read.sol";

/**
 * @title MockEL1ReadCore
 * @notice Faithful Foundry stand-in for Elysium's `EL1Read` precompile at `0xE15`.
 */
contract MockEL1ReadCore is IEL1Read {
    uint64 public constant DEFAULT_BASE_GAS = 1_000;
    uint64 public constant DEFAULT_BYTE_GAS = 33;
    uint64 public constant DEFAULT_STATUS_LAG_MS = 2_000;

    address public immutable operator;

    struct Snapshot {
        uint64 height;
        uint64 timestampMs;
        uint64 pinnedAt;
        uint64 pinnedBlock;
        uint64 epoch;
    }

    uint64 private _baseGas;
    uint64 private _byteGas;
    uint64 private _epoch;
    uint64 private _totalPins;
    uint8 private _reason;
    uint64 private _since;
    uint64 private _blockTimeMsOverride;
    Snapshot[] private _snapshots;

    error NotOperator(address caller);

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator(msg.sender);
        _;
    }

    constructor() {
        operator = msg.sender;
    }

    function pin(uint64 height, uint64 timestampMs) external onlyOperator {
        if (_reason != 0) {
            _reason = 0;
            _since = uint64(block.timestamp);
        }
        _snapshots.push(
            Snapshot({
                height: height,
                timestampMs: timestampMs,
                pinnedAt: uint64(block.timestamp),
                pinnedBlock: uint64(block.number),
                epoch: _epoch
            })
        );
        _totalPins++;
    }

    function setOutage(uint8 reason_, uint64 since_) external onlyOperator {
        _reason = reason_;
        _since = since_;
    }

    function resetPins(
        bool
    ) external onlyOperator {
        delete _snapshots;
        _epoch = _totalPins;
    }

    function setReadGas(uint64 baseGas_, uint64 byteGas_) external onlyOperator {
        _baseGas = baseGas_;
        _byteGas = byteGas_;
    }

    function setBlockTimeMs(
        uint64 timeMs_
    ) external onlyOperator {
        _blockTimeMsOverride = timeMs_;
    }

    function readCost(
        address read,
        uint64 inputLen,
        uint64 outputLen
    ) external view override returns (uint64 gas, uint64 calldataGas) {
        uint64 baseGas = _baseGas == 0 ? DEFAULT_BASE_GAS : _baseGas;
        uint64 byteGas = _byteGas == 0 ? DEFAULT_BYTE_GAS : _byteGas;
        uint64 effOut = outputLen < 32 ? 32 : outputLen;
        gas = baseGas + byteGas * (inputLen + effOut);
        calldataGas = read == EL1Read.L1_BLOCK_NUMBER ? 0 : byteGas * (inputLen + outputLen);
    }

    function blockTimeMs() external view override returns (uint64 timeMs) {
        return _blockTimeMsOverride != 0 ? _blockTimeMsOverride : uint64(block.timestamp) * 1_000;
    }

    function coreBlock(
        uint64 pinsAgo
    )
        external
        view
        override
        returns (uint64 height, uint64 timestampMs, uint64 pinnedAt, uint64 pinnedBlock, uint64 epoch)
    {
        uint256 len = _snapshots.length;
        if (len == 0) revert NotPinned();
        if (pinsAgo >= len || pinsAgo >= 36_000) revert NotAvailable(pinsAgo);
        Snapshot storage s = _snapshots[len - 1 - pinsAgo];
        return (s.height, s.timestampMs, s.pinnedAt, s.pinnedBlock, s.epoch);
    }

    function coreBlockAt(
        uint64 at
    )
        external
        view
        override
        returns (uint64 height, uint64 timestampMs, uint64 pinnedAt, uint64 pinnedBlock, uint64 epoch)
    {
        uint256 len = _snapshots.length;
        if (len == 0) revert NotPinned();
        if (at > _snapshots[len - 1].height || at < _snapshots[0].height) revert NotAvailable(at);
        uint256 lo = 0;
        uint256 hi = len - 1;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (_snapshots[mid].height <= at) lo = mid;
            else hi = mid - 1;
        }
        Snapshot storage s = _snapshots[lo];
        return (s.height, s.timestampMs, s.pinnedAt, s.pinnedBlock, s.epoch);
    }

    function status()
        public
        view
        override
        returns (
            uint8 st,
            uint8 reason,
            uint64 since,
            uint64 coreHeight,
            uint64 coreTimeMs,
            uint64 blocksSincePin,
            uint64 coreAgeMs,
            uint64 epoch
        )
    {
        reason = _reason;
        since = _since;
        epoch = _epoch;

        uint64 nowMs = uint64(block.timestamp) * 1_000;
        uint256 len = _snapshots.length;
        if (len > 0) {
            Snapshot storage latest = _snapshots[len - 1];
            coreHeight = latest.height;
            coreTimeMs = latest.timestampMs;
            blocksSincePin = uint64(block.number) >= latest.pinnedBlock ? uint64(block.number) - latest.pinnedBlock : 0;
            coreAgeMs = nowMs > coreTimeMs ? nowMs - coreTimeMs : 0;
        } else {
            coreAgeMs = nowMs;
        }

        uint64 lagMs = DEFAULT_STATUS_LAG_MS;
        if (reason == 1) {
            st = EL1Read.HALTED;
        } else if (reason == 2 || reason == 3) {
            st = EL1Read.DOWN;
        } else if (len == 0 || coreAgeMs > lagMs) {
            st = EL1Read.LAGGING;
        } else {
            st = EL1Read.LIVE;
        }
    }

    function requireLive(
        uint64 maxCoreAgeMs
    ) external view override returns (uint64 coreHeight, uint64 coreTimeMs) {
        (uint8 st, uint8 reason,, uint64 h, uint64 ts,, uint64 ageMs,) = status();
        if (_snapshots.length == 0 || reason != 0 || ageMs > maxCoreAgeMs) {
            revert NotLive(st, ageMs);
        }
        return (h, ts);
    }
}

abstract contract EL1ReadTestBase is Test {
    MockEL1ReadCore internal constant MOCK_CORE = MockEL1ReadCore(EL1Read.CORE_ADDRESS);
    address internal constant FORK_CALL_TARGET = address(0xE1E1);

    function setUp() public virtual {
        if (_isForked()) return;
        for (uint160 a = 0x800; a <= 0x8FF; a++) {
            vm.etch(address(a), hex"fe");
        }
        MockEL1ReadCore impl = new MockEL1ReadCore();
        vm.etch(address(MOCK_CORE), address(impl).code);
    }

    function _isForked() internal view returns (bool) {
        return block.chainid != 31337;
    }

    function pinLive(
        uint64 height
    ) internal {
        pinAt(height, uint64(block.timestamp) * 1_000);
    }

    function pinAt(uint64 height, uint64 timestampMs) internal {
        MOCK_CORE.pin(height, timestampMs);
        vm.mockCall(EL1Read.L1_BLOCK_NUMBER, bytes(""), abi.encode(height));
    }

    function mockUnavailable(address precompile, bytes memory input, uint8 reason) internal {
        vm.mockCallRevert(precompile, input, abi.encodeWithSelector(IEL1Read.EL1ReadUnavailable.selector, reason));
    }

    function mockPosition(address user, uint16 perp, EL1Read.Position memory pos) internal {
        vm.mockCall(EL1Read.POSITION, abi.encode(user, perp), abi.encode(pos));
    }

    function mockPosition2(address user, uint32 perp, EL1Read.Position memory pos) internal {
        vm.mockCall(EL1Read.POSITION2, abi.encode(user, perp), abi.encode(pos));
    }

    function mockSpotBalance(address user, uint64 token, EL1Read.SpotBalance memory bal) internal {
        vm.mockCall(EL1Read.SPOT_BALANCE, abi.encode(user, token), abi.encode(bal));
    }

    function mockUserVaultEquity(address user, address vault, EL1Read.UserVaultEquity memory eq) internal {
        vm.mockCall(EL1Read.USER_VAULT_EQUITY, abi.encode(user, vault), abi.encode(eq));
    }

    function mockWithdrawable(address user, uint64 amount) internal {
        vm.mockCall(EL1Read.WITHDRAWABLE, abi.encode(user), abi.encode(EL1Read.Withdrawable(amount)));
    }

    function mockDelegations(address user, EL1Read.Delegation[] memory items) internal {
        vm.mockCall(EL1Read.DELEGATIONS, abi.encode(user), abi.encode(items));
    }

    function mockDelegatorSummary(address user, EL1Read.DelegatorSummary memory summary) internal {
        vm.mockCall(EL1Read.DELEGATOR_SUMMARY, abi.encode(user), abi.encode(summary));
    }

    function mockMarkPx(uint32 index, uint64 px) internal {
        vm.mockCall(EL1Read.MARK_PX, abi.encode(index), abi.encode(px));
    }

    function mockOraclePx(uint32 index, uint64 px) internal {
        vm.mockCall(EL1Read.ORACLE_PX, abi.encode(index), abi.encode(px));
    }

    function mockSpotPx(uint32 index, uint64 px) internal {
        vm.mockCall(EL1Read.SPOT_PX, abi.encode(index), abi.encode(px));
    }

    function mockPerpAssetInfo(uint32 perp, EL1Read.PerpAssetInfo memory info) internal {
        vm.mockCall(EL1Read.PERP_ASSET_INFO, abi.encode(perp), abi.encode(info));
    }

    function mockSpotInfo(uint32 spot, EL1Read.SpotInfo memory info) internal {
        vm.mockCall(EL1Read.SPOT_INFO, abi.encode(spot), abi.encode(info));
    }

    function mockTokenInfo(uint32 token, EL1Read.TokenInfo memory info) internal {
        vm.mockCall(EL1Read.TOKEN_INFO, abi.encode(token), abi.encode(info));
    }

    function mockTokenSupply(uint32 token, EL1Read.TokenSupply memory supply) internal {
        vm.mockCall(EL1Read.TOKEN_SUPPLY, abi.encode(token), abi.encode(supply));
    }

    function mockBbo(uint32 asset, uint64 bid, uint64 ask) internal {
        vm.mockCall(EL1Read.BBO, abi.encode(asset), abi.encode(EL1Read.Bbo(bid, ask)));
    }

    function mockAccountMarginSummary(
        uint32 perpDexIndex,
        address user,
        EL1Read.AccountMarginSummary memory summary
    ) internal {
        vm.mockCall(EL1Read.ACCOUNT_MARGIN_SUMMARY, abi.encode(perpDexIndex, user), abi.encode(summary));
    }

    function mockCoreUserExists(address user, bool exists) internal {
        vm.mockCall(EL1Read.CORE_USER_EXISTS, abi.encode(user), abi.encode(exists));
    }

    function mockBorrowLendUserState(
        address user,
        uint64 token,
        EL1Read.BorrowLendUserTokenState memory state
    ) internal {
        vm.mockCall(EL1Read.BORROW_LEND_USER_STATE, abi.encode(user, token), abi.encode(state));
    }

    function mockBorrowLendReserveState(uint64 token, EL1Read.BorrowLendReserveState memory state) internal {
        vm.mockCall(EL1Read.BORROW_LEND_RESERVE_STATE, abi.encode(token), abi.encode(state));
    }

    function mockOutcomeStatus(uint32 outcome, EL1Read.OutcomeStatus memory st) internal {
        vm.mockCall(EL1Read.OUTCOME_STATUS, abi.encode(outcome), abi.encode(st));
    }

    function mockDispatcherAt(address readAddr, uint64 height, bytes memory input, bytes memory answer) internal {
        vm.mockCall(
            EL1Read.DISPATCHER, abi.encodeCall(IElysiumDispatcher.at, (readAddr, height, input)), abi.encode(answer)
        );
    }

    function mockFundingRate(uint32 perp, EL1Read.Funding memory latest) internal {
        vm.mockCall(EL1Read.DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingRate, (perp)), abi.encode(latest));
    }

    function mockFundingInfo(uint32 perp, bytes32 coin, uint64 first, uint64 next, uint64 height) internal {
        vm.mockCall(
            EL1Read.DISPATCHER,
            abi.encodeCall(IElysiumDispatcher.fundingInfo, (perp)),
            abi.encode(coin, first, next, height)
        );
    }

    function mockFundingHistory(uint32 perp, uint64 page, EL1Read.Funding[] memory payments) internal {
        vm.mockCall(
            EL1Read.DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingHistory, (perp, page)), abi.encode(payments)
        );
    }

    function mockFundingAnchor(
        EL1Read.Anchor memory anchor
    ) internal {
        vm.mockCall(EL1Read.DISPATCHER, abi.encodeCall(IElysiumDispatcher.fundingAnchor, ()), abi.encode(anchor));
    }

    function mockL2Book(uint32 asset, uint8 side, uint64 page, EL1Read.Level[] memory levels) internal {
        vm.mockCall(EL1Read.L2_BOOK, abi.encode(asset, side, page), abi.encode(levels));
    }

    function mockL2BookInfo(
        uint32 asset,
        uint8 pxDecimals,
        uint8 szDecimals,
        uint64 bidLevels,
        uint64 askLevels
    ) internal {
        vm.mockCall(EL1Read.L2_BOOK_INFO, abi.encode(asset), abi.encode(pxDecimals, szDecimals, bidLevels, askLevels));
    }

    function mockUserFills(address user, uint64 page, EL1Read.Fill[] memory fills) internal {
        vm.mockCall(EL1Read.USER_FILLS, abi.encode(user, page), abi.encode(fills));
    }

    function mockUserTwapSliceFills(address user, uint64 page, EL1Read.Fill[] memory fills) internal {
        vm.mockCall(EL1Read.USER_TWAP_SLICE_FILLS, abi.encode(user, page), abi.encode(fills));
    }

    function mockUserFillsInfo(
        address user,
        uint64 first,
        uint64 next,
        uint64 twapFirst,
        uint64 twapNext,
        uint64 height
    ) internal {
        vm.mockCall(EL1Read.USER_FILLS_INFO, abi.encode(user), abi.encode(first, next, twapFirst, twapNext, height));
    }

    function mockFillsAnchor(
        EL1Read.Anchor memory anchor
    ) internal {
        vm.mockCall(EL1Read.FILLS_ANCHOR, bytes(""), abi.encode(anchor));
    }

    function mockUserOrderStatuses(address user, uint64 page, EL1Read.OrderStatus[] memory statuses) internal {
        vm.mockCall(EL1Read.USER_ORDER_STATUSES, abi.encode(user, page), abi.encode(statuses));
    }

    function mockUserOrderStatusesInfo(address user, uint64 first, uint64 next) internal {
        vm.mockCall(EL1Read.USER_ORDER_STATUSES_INFO, abi.encode(user), abi.encode(first, next));
    }

    function mockOrderStatusByOid(address user, uint64 oid, bool found, uint64 seq) internal {
        vm.mockCall(EL1Read.ORDER_STATUS_BY_OID, abi.encode(user, oid), abi.encode(found, seq));
    }

    function mockOrderStatusByCloid(address user, uint128 cloid, bool found, uint64 seq) internal {
        vm.mockCall(EL1Read.ORDER_STATUS_BY_CLOID, abi.encode(user, cloid), abi.encode(found, seq));
    }

    function mockOrderStatusesAnchor(
        EL1Read.Anchor memory anchor
    ) internal {
        vm.mockCall(EL1Read.ORDER_STATUSES_ANCHOR, bytes(""), abi.encode(anchor));
    }

    function mockOrderByCloid(
        address user,
        uint32 asset,
        uint128 cloid,
        bool working,
        EL1Read.Order memory order,
        uint64 height,
        uint64 completeSinceMs
    ) internal {
        vm.mockCall(
            EL1Read.ORDER_BY_CLOID, abi.encode(user, asset, cloid), abi.encode(working, order, height, completeSinceMs)
        );
    }

    function mockOpenOrders(
        address user,
        uint32 asset,
        uint16 limit,
        EL1Read.Order[] memory orders,
        uint64 height,
        bool truncated
    ) internal {
        vm.mockCall(EL1Read.OPEN_ORDERS, abi.encode(user, asset, limit), abi.encode(orders, height, truncated));
    }

    function mockUserOpenOrders(
        address user,
        uint32 start,
        uint16 limit,
        EL1Read.OpenOrder[] memory orders,
        uint64 height,
        uint32 total
    ) internal {
        vm.mockCall(EL1Read.USER_OPEN_ORDERS, abi.encode(user, start, limit), abi.encode(orders, height, total));
    }

    function mockPriceRange(uint8 kind, uint32 index, uint64 from, uint64 to, EL1Read.Point[] memory points) internal {
        vm.mockCall(EL1Read.PRICE_RANGE, abi.encode(kind, index, from, to), abi.encode(points));
    }

    function mockBboRange(uint32 asset, uint64 from, uint64 to, EL1Read.BboPoint[] memory points) internal {
        vm.mockCall(EL1Read.BBO_RANGE, abi.encode(asset, from, to), abi.encode(points));
    }
}
