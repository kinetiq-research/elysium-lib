// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EL1Read} from "elysium-lib/libraries/EL1Read.sol";
import {ElysiumTokenLib} from "elysium-lib/libraries/ElysiumTokenLib.sol";

/// @title QuickstartReader
/// @notice Minimal example showing safe `EL1Read` usage: entrypoint liveness checks, CoreWriter `1e8` price
///         conversion, and non-reverting `try*` fallback reads.
/// @dev Remember: read-only `eth_call` needs no access list, while transactions reading `0x800`–`0x8FF` (except
///      `0x809`) must populate `tx.accessList` via `eth_createAccessList` before estimation and submission.
contract QuickstartReader {
    uint64 public constant MAX_CORE_AGE_MS = 2_000;
    uint64 public constant LIQUIDATION_GRACE_SEC = 3_600;

    /// @notice Returns oracle status and perp `0` (BTC) mark price (`eth_call` smoke check).
    function smokeCheck() external view returns (EL1Read.CoreStatus memory st, uint64 btcMarkPx) {
        st = EL1Read.status();
        btcMarkPx = EL1Read.markPx(0);
    }

    /// @notice Guarded mark price in `1e8` fixed-point for quoting/trading (`requireLive` once at entrypoint).
    function livePerpMarkPx1e8(
        uint32 perp
    ) external view returns (uint64 px1e8, uint64 coreHeight) {
        (coreHeight,) = EL1Read.requireLive(MAX_CORE_AGE_MS);
        px1e8 = ElysiumTokenLib.markPx1e8(perp);
    }

    /// @notice Guarded oracle price for liquidations/borrowing (enforces post-outage grace period).
    function liquidationOraclePx1e8(
        uint32 perp
    ) external view returns (uint64 px1e8, uint64 coreHeight) {
        (coreHeight,) = EL1Read.requireLiveWithGrace(MAX_CORE_AGE_MS, LIQUIDATION_GRACE_SEC);
        px1e8 = ElysiumTokenLib.oraclePx1e8(perp);
    }

    /// @notice Best-effort mid price from `bbo`, falling back to `oraclePx` if `bbo` is unavailable in this block.
    /// @dev Converts `perp` index to unified `asset` via `ElysiumTokenLib.perpAsset` for `tryBbo` (required for HIP-3
    ///      perps, where raw indices `10_000..99_999` would otherwise collide with spot asset IDs).
    function midOrOraclePx(
        uint32 perp
    ) external view returns (uint64 px, bool fromBbo) {
        EL1Read.requireLive(MAX_CORE_AGE_MS);
        (bool ok, EL1Read.Bbo memory b) = EL1Read.tryBbo(ElysiumTokenLib.perpAsset(perp));
        if (ok && b.bid > 0 && b.ask > 0) {
            return (uint64((uint256(b.bid) + uint256(b.ask)) / 2), true);
        }
        return (EL1Read.oraclePx(perp), false);
    }
}
