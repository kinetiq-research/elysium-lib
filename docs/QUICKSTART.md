# Elysium Developer Quickstart

> [!WARNING]
> **Experimental software — use at your own risk.** `elysium-lib` is under active development and has not been formally audited as a standalone library. Provided **"AS IS"** without warranty or liability of any kind; see [README](../README.md#disclaimer) and [LICENSE](../LICENSE).

`elysium-lib` gives Elysium smart contracts four building blocks for interacting with HyperCore: **`EL1Read`** (read HyperCore state onchain), **`EL1Write`** (execute orders and margin actions via an enclave agent), **`CoreAccount`** (the HyperEVM companion contract for agent rotation and bridging), and **`ElysiumTokenLib`** (token/asset ID resolution and price scaling).

This walkthrough takes you end-to-end on **Elysium Testnet (`99801`) + HyperEVM Testnet (`998`) + HyperCore Testnet**:
1. Smoke-check live HyperCore reads (`EL1Read`) and EIP-2930 access lists.
2. Predict, activate, and deploy a same-address **`CoreLinkedProtocol` + `CoreAccount`** pair.
3. Approve and sync the enclave API agent across HyperCore → HyperEVM → Elysium (`rotateAndSync`).
4. Execute real HyperCore actions via **`EL1Write`** (`usdClassTransfer`, `limitOrder`, `cancelByCloid`) with sealed `onVerdict` callbacks.
5. Verify outcomes both onchain (`FillStreamLib` + `EL1Read`) and offchain (HyperCore `/info` API).

---

## 0. Network Reference & Prerequisites

| Item | Testnet (`99801`) | Mainnet (`99901`) |
|---|---|---|
| Elysium Chain ID / RPC | `99801` / `https://testnet-rpc.elysium.kinetiq.xyz` | `99901` / `https://rpc.elysium.kinetiq.xyz` *(EL1Read/EL1Write pending)* |
| HyperEVM Chain ID / RPC | `998` / `https://rpc.hyperliquid-testnet.xyz/evm` | `999` / `https://rpc.hyperliquid.xyz/evm` |
| HyperCore Info API | `https://api.hyperliquid-testnet.xyz/info` | `https://api.hyperliquid.xyz/info` |
| HyperEVM Arbitrum `Inbox` | `0x11178Df40CBf87a4343f4B3F8B09B366ceFA8Ec0` | `0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff` |
| `EL1Read` metadata (`IEL1Read`) | `0x0000000000000000000000000000000000000E15` | `0x0000000000000000000000000000000000000E15` *(pending)* |
| `EL1Read` read precompiles | `0x0000000000000000000000000000000000000800`–`0x00000000000000000000000000000000000008FF` | `0x0000000000000000000000000000000000000800`–`0x00000000000000000000000000000000000008FF` *(pending)* |
| `EL1Write.CANONICAL` | `0x0000000000000000000000000000000000003333` | `0x0000000000000000000000000000000000003333` *(pending)* |
| `EL1Write.ATTESTED` | `0x0000000000000000000000000000000000003334` | `0x0000000000000000000000000000000000003334` *(pending)* |
| `EL1Write.REGISTRY` | `0x0000000000000000000000000000000000003335` | `0x0000000000000000000000000000000000003335` *(pending)* |
| `ElysiumAccountFactory` / `CoreAccountFactory` (`F`) | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` *(same address on `99801` & `998`)* | Pending |
| `CoreAccount` implementation (HyperEVM) | `0xE2D3138f9fe9Ac023F9037ec5BAf5476597a7F85` | Pending |
| `CoreTokenRegistry` | `0x1EB4ed82F4997D4f181e9706aeA925AeCbA62B4A` | Pending |
| `VerdictDispatcher` | `0xBE24C17BD7737129602484D028338d8CA3D6dc64` | Pending |
| Enclave shard pubkeys (`0`–`31`) | [config/shards/testnet-99801.json](../config/shards/testnet-99801.json) (`epoch = 0`, `model = 0`) | Pending |

### Prerequisites

- **Tools:** Foundry (`forge`, `cast`), `jq`, and `curl`.
- **Deployer wallet (`PRIVATE_KEY`) funded with:**
  - `~0.1 HYPE` on **HyperEVM Testnet (`998`)** (for deploying `CoreAccount` and paying the `rotateAndSync` Arbitrum retryable fee).
  - `~0.1 HYPE` on **Elysium Testnet (`99801`)** (for deploying `CoreLinkedProtocol` and funding `EL1Write` callback escrow).
    - Need HYPE on Elysium Testnet? Bridge directly from HyperEVM Testnet (`998`) via the Arbitrum `Inbox` (`depositEth()` arrives on `99801` in ~1–2 min):
      ```bash
      cast send 0x11178Df40CBf87a4343f4B3F8B09B366ceFA8Ec0 "depositEth()" \
        --value 0.1ether --rpc-url https://rpc.hyperliquid-testnet.xyz/evm --private-key "$PRIVATE_KEY"
      ```
  - **`21 testnet USDC` on HyperCore Testnet** (held by any already-activated HyperCore account) to send `20 USDC` to your predicted `CoreAccount` address, plus the `1 USDC` one-time activation fee HyperCore charges the **sender** on top. The `20 USDC` activates the account and funds the `15 USDC` Perp transfer in [§5.2](#52-action-1--move-usdc-from-spot--perp-usdclasstransfer-action-7) above HyperCore's `$10` minimum perp order notional.

---

## 1. Clone the Repository

The commands in this quickstart use the bundled example contracts, Foundry script (`examples/DeployCoreAccount.s.sol`), and testnet shard pubkeys (`config/shards/testnet-99801.json`) from this repository. Clone it with submodules and verify the build:

```bash
git clone --recurse-submodules https://github.com/kinetiq-research/elysium-lib.git
cd elysium-lib
forge build
```

*(If you already cloned without `--recurse-submodules`, run `git submodule update --init --recursive` first. Ready to add `elysium-lib` as a dependency in your own Foundry project instead? See [§7. Installing into an Existing Foundry Project](#7-installing-into-an-existing-foundry-project).)*

---

## 2. Verify HyperCore Reads (`EL1Read`)

### 2.1 Smoke-check read-only `eth_call` (no access list needed)

Export the Testnet endpoints and smoke-check your RPC and HyperCore oracle with read-only `eth_call`:

```bash
export ELYSIUM_RPC=https://testnet-rpc.elysium.kinetiq.xyz
export HYPEREVM_RPC=https://rpc.hyperliquid-testnet.xyz/evm
export HYPERCORE_API=https://api.hyperliquid-testnet.xyz/info

cast chain-id --rpc-url "$ELYSIUM_RPC"   # expected: 99801

# Oracle liveness on 0x0000000000000000000000000000000000000E15 (first value == 0 means LIVE)
cast call 0x0000000000000000000000000000000000000E15 \
  "status()(uint8,uint8,uint64,uint64,uint64,uint64,uint64,uint64)" \
  --rpc-url "$ELYSIUM_RPC"

# Perp 3 (BTC on Testnet; note Mainnet BTC is perp 0, while Testnet perp 0 is SOL)
# Raw uint32 ABI input, no selector:
cast call 0x0000000000000000000000000000000000000806 \
  "$(cast abi-encode "f(uint32)" 3)" \
  --rpc-url "$ELYSIUM_RPC"

# Inspect perp 3 metadata (name, marginTableId, szDecimals, maxLeverage, onlyIsolated)
cast abi-decode "f()((string,uint32,int8,uint8,bool))" "$(
  cast call 0x000000000000000000000000000000000000080A \
    "$(cast abi-encode "f(uint32)" 3)" \
    --rpc-url "$ELYSIUM_RPC"
)"
```

If `0x806` reverts `EL1ReadUnavailable(2)` while `status()` succeeds, the RPC node has no HyperCore source configured — see [RPC without a HyperCore source](EL1READ.md#rpc-without-a-hypercore-source).

### 2.2 Sending transactions that read `EL1Read` (Pure EIP-2930 access lists)

While read-only `eth_call` needs no access list, **every onchain transaction** that calls an `EL1Read` precompile (`0x0800`–`0x08FF`, except `0x0809` `l1BlockNumber`) **reverts `EL1ReadUnavailable(2)` unless the transaction declares its read keys in an EIP-2930 `accessList`**.

Two rules whenever your contract reads HyperCore state inside a transaction:

1. **Check freshness at your entrypoint:** Typed `EL1Read` readers do not check liveness internally. Call `EL1Read.requireLive(maxCoreAgeMs)` (trading/quoting) or `EL1Read.requireLiveWithGrace(maxCoreAgeMs, gracePeriodSeconds)` (liquidations/borrowing) once at your entrypoint.
2. **Generate and attach the EIP-2930 `accessList` before sending:**
   - **Via RPC (`eth_createAccessList`):** Call `eth_createAccessList` on the exact transaction (`from`, `to`, `data`, `value`), verify no `error` is returned, and pass the returned `accessList` (including any chunked keys under `0x0000000000000000000000000000000000000E16` for inputs > 32 bytes) into both `eth_estimateGas` and transaction submission.
   - **Via Foundry CLI:** `cast access-list` inspects the exact keys, and `cast send ... --access-list` automatically calls `eth_createAccessList` and attaches the result (you will run this live in [§5.3](#53-action-2--read-live-markpx-onchain--place-a-resting-gtc-limit-order-el1read--el1write)):
     ```bash
     # Preview the EIP-2930 access list for a raw 0x806 markPx(3) read:
     cast access-list 0x0000000000000000000000000000000000000806 \
       "$(cast abi-encode "f(uint32)" 3)" \
       --rpc-url "$ELYSIUM_RPC"
     ```
   - **Per-tx caps:** **256** total access-list slots, **32** distinct reads total (at most **8** heavy reads).

See [examples/QuickstartReader.sol](../examples/QuickstartReader.sol) and [docs/EL1READ.md](EL1READ.md).

---

## 3. Deploy & Pair `CoreAccount` + Elysium Contract

This section deploys [examples/CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol) (Elysium) and its 45-byte EIP-1167 `CoreAccount` companion (HyperEVM) at the **exact same address `A`** via the canonical `CREATE3` factory pair (`F = 0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7`).

*(Already have an Elysium contract deployed outside the factory? Follow [Path 2 in docs/CORE_ACCOUNT.md](CORE_ACCOUNT.md#path-2--separate-address-deployment-existing-contract), then continue from [§4](#4-approve--sync-the-enclave-agent-rotateandsync) below.)*

### 3.1 Configure environment & predict `A`

Pick a fresh `USER_SALT` (unique per deployment):

```bash
export FACTORY=0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7
export PRIVATE_KEY=0x...                                       # your funded testnet deployer key
export USER_SALT=$(cast keccak "my-elysium-quickstart-v1")     # pick a unique salt per run
export CORE_EPOCH=0
export OWNER_ACTIONS_ENABLED=false                             # Non-Custodial Ops (recommended)

# Predict deterministic address A and its enclave shard (0..31):
forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
  --sig "predictSameAddress()" \
  --rpc-url "$ELYSIUM_RPC"
```

Export the printed `Predicted address (A)` and `Enclave shard (0..31)`, then load that shard's secp256k1 parent key from [config/shards/testnet-99801.json](../config/shards/testnet-99801.json):

```bash
export ACCOUNT=0x...   # Predicted address (A) printed above
export SHARD=0         # Enclave shard (0..31) printed above

export SHARD_PARENT_X=$(jq -r ".shards[$SHARD].parentX" config/shards/testnet-99801.json)
export SHARD_PARENT_Y_ODD=$(jq -r ".shards[$SHARD].parentYOdd" config/shards/testnet-99801.json)
echo "Shard $SHARD: parentX=$SHARD_PARENT_X parentYOdd=$SHARD_PARENT_Y_ODD"
```

### 3.2 Activate `A` on HyperCore BEFORE deploying (mandatory anti-squat step)

HyperCore assigns every address one exclusive role (`user | agent | vault | subAccount | missing`). Activate `ACCOUNT` as a HyperCore `user` **before** broadcasting any deployment transaction so nobody can squat `ACCOUNT` as an API wallet.

Send **`20 testnet USDC`** on HyperCore Testnet to `ACCOUNT` to activate it and cover the `15 USDC` Perp transfer in [§5.2](#52-action-1--move-usdc-from-spot--perp-usdclasstransfer-action-7). The one-time `1 USDC` activation fee is charged to the **sender** on top, so `ACCOUNT` receives the full `20 USDC` and the sender needs at least `21 USDC` (otherwise HyperCore rejects the transfer):
- **Option A (UI):** Open `https://app.hyperliquid-testnet.xyz` → **Portfolio** → **Send** (HyperCore Spot USDC) → send `20 USDC` to `$ACCOUNT`.
- **Option B (CLI via HyperEVM `CoreWriter`, if your `PRIVATE_KEY` EOA already holds HyperCore Spot USDC):**
  ```bash
  # ACTION_SPOT_SEND (6): version 0x01 || uint24(6) || abi.encode(destination, token=0 (USDC), coreWei=20e8)
  PAYLOAD="0x01000006$(cast abi-encode 'f(address,uint64,uint64)' "$ACCOUNT" 0 2000000000 | sed 's/^0x//')"
  cast send 0x3333333333333333333333333333333333333333 "sendRawAction(bytes)" "$PAYLOAD" \
    --rpc-url "$HYPEREVM_RPC" --private-key "$PRIVATE_KEY"
  ```

Wait ~2 seconds, then confirm `userRole == "user"`, HyperCore Spot USDC balance, and HyperEVM `L1Read.coreUserExists(ACCOUNT) == 1`:

```bash
curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"userRole\",\"user\":\"$ACCOUNT\"}" ; echo ""
# expected: {"role":"user"}

curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"spotClearinghouseState\",\"user\":\"$ACCOUNT\"}" | jq -c '.balances'

cast call 0x0000000000000000000000000000000000000810 \
  "$(cast abi-encode "f(address)" "$ACCOUNT")" \
  --rpc-url "$HYPEREVM_RPC"
# expected: 0x000...0001
```

### 3.3 Deploy both sides at `A`

Deploy the Elysium contract first (`--skip-simulation` is required because `0x3335` stores `0xfe` sentinel bytecode onchain; the live Elysium node estimates and executes `setLink` natively), then deploy the HyperEVM `CoreAccount`:

```bash
# 1. Elysium Testnet (99801): deploys CoreLinkedProtocol at A and links 0x3335
forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
  --sig "deploySameAddressElysium()" \
  --rpc-url "$ELYSIUM_RPC" --skip-simulation --broadcast

# 2. HyperEVM Testnet (998): deploys 45-byte EIP-1167 CoreAccount at exact same address A
forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
  --sig "deploySameAddressHyperEvm()" \
  --rpc-url "$HYPEREVM_RPC" --broadcast
```

Verify both contracts landed at `A` and `0x3335` is linked:

```bash
# HyperEVM: 45-byte EIP-1167 proxy (92 hex chars including 0x) & linked elysiumAccount == ACCOUNT
cast code "$ACCOUNT" --rpc-url "$HYPEREVM_RPC"
cast call "$ACCOUNT" "elysiumAccount()(address)" --rpc-url "$HYPEREVM_RPC"

# Elysium: (epoch=0, highestR=0, linkedCore=ACCOUNT, activeAgent=0x0, aliasedCore)
cast call "$ACCOUNT" "linkStatus()(uint32,uint32,address,address,address)" --rpc-url "$ELYSIUM_RPC"
```

---

## 4. Approve & Sync the Enclave Agent (`rotateAndSync`)

`CoreAccount.rotateAndSync` approves a freshly derived enclave API wallet (`"cw-a"`) on HyperCore via `CoreWriter` (~350 ms) and simultaneously sends an Arbitrum retryable ticket calling `onAgentRotated(epoch, highestR, agent)` on your Elysium contract (~1–2 min).

### 4.1 Quote the retryable fee & call `rotateAndSync` on HyperEVM (`998`)

```bash
# onAgentRotated(uint32,uint32,address) calldata is 100 bytes (4 + 32*3).
# Quote submission fee on HyperEVM Testnet Inbox and apply a safe floor:
BASE_FEE=$(cast base-fee --rpc-url "$HYPEREVM_RPC")
SUB_FEE=$(cast call 0x11178Df40CBf87a4343f4B3F8B09B366ceFA8Ec0 \
  "calculateRetryableSubmissionFee(uint256,uint256)(uint256)" 100 "$BASE_FEE" \
  --rpc-url "$HYPEREVM_RPC" | awk '{print $1}')

MAX_SUBMISSION=$(( SUB_FEE * 2 > 200000000000000 ? SUB_FEE * 2 : 200000000000000 ))   # >= 0.0002 HYPE
GAS_LIMIT=400000
MAX_FEE_PER_GAS=2000000000                                                            # 2 gwei
RETRYABLE_FEE=$(( MAX_SUBMISSION + GAS_LIMIT * MAX_FEE_PER_GAS ))                     # ~0.001 HYPE

cast send "$ACCOUNT" "rotateAndSync(uint256,uint256,uint256)(uint256)" \
  "$MAX_SUBMISSION" "$GAS_LIMIT" "$MAX_FEE_PER_GAS" \
  --value "$RETRYABLE_FEE" \
  --rpc-url "$HYPEREVM_RPC" --private-key "$PRIVATE_KEY"
```

### 4.2 Verify HyperCore approval & Elysium retryable sync

Check the approved agent on HyperEVM and HyperCore right away:

```bash
# HyperEVM CoreAccount state (lastAgent is field 10, highestR is field 8):
cast call "$ACCOUNT" \
  "accountState()((address,bool,uint32,uint16,bytes32,bool,uint8,uint32,uint32,address,uint32))" \
  --rpc-url "$HYPEREVM_RPC"

# HyperCore extraAgents (should list {"name":"cw-a","address":"<lastAgent>","validUntil":...}):
curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"extraAgents\",\"user\":\"$ACCOUNT\"}" | jq '.'
```

Wait ~1–2 minutes for the Arbitrum retryable ticket to land on Elysium, then poll `linkStatus()` until `highestR > 0` and `activeAgent` matches `lastAgent`:

```bash
cast call "$ACCOUNT" "linkStatus()(uint32,uint32,address,address,address)" --rpc-url "$ELYSIUM_RPC"

# Also confirm 0x3333 has an active enclave submitter in force (non-zero bytes32):
cast call 0x0000000000000000000000000000000000003333 \
  "submitterInForce(address)(bytes32)" "$ACCOUNT" \
  --rpc-url "$ELYSIUM_RPC"
```

> **Keep your agent fresh:** HyperCore API-wallet approvals expire (up to ~180 days; observed as short as ~60 days) and are dropped if the HyperCore account balance hits zero. Monitor `extraAgents.validUntil` offchain and re-run `rotateAndSync` periodically ahead of expiry.

---

## 5. Execute HyperCore Actions via `EL1Write`

`CoreLinkedProtocol` handles the `EL1Write` callback quoting flow automatically:
- Picks `callbackGasPrice >= 2 * EL1Write.REGISTRY.minCallbackGasPrice()` (`quoteCallback` reverts on `0` or below floor).
- Calls `EL1Write.quoteCallback(action, opts)` and applies **`1.5x` fee-cap headroom** (`(vCost * 3) / 2`) so the offchain deliverer's `9/8` data-fee margin is always cleared (unused escrow is refunded).
- Calls `EL1Write.CANONICAL.emitIntentWithOptions{value: msg.value}(action, opts)` and records `_recordIntentAgent(intentId)` so `onVerdict` verifies the emit-time agent signature.

### 5.1 Quote or pre-fund callback escrow

`quoteOrderReserve(0)` returns the contract's required reserve (which already incorporates `CoreLinkedProtocol`'s `1.5x` headroom over bare `quoteCallback`). Because the underlying L1 data-fee estimate can drift slightly between blocks, **re-quote right before each action with a small funding buffer (e.g., `+10%`)** — or **pre-fund callback escrow once** on `0x3333` — so a slight fee uptick never reverts with `CallbackEscrowInsufficient`. Any unreserved excess remains credited to `callbackBalanceOf(ACCOUNT)`.

```bash
# Helper: re-quote fresh with a +10% funding buffer before each emit
quote_reserve() {
  local raw
  raw=$(cast call "$ACCOUNT" "quoteOrderReserve(uint64)(uint256,uint64)" 0 \
    --rpc-url "$ELYSIUM_RPC" | head -n 1 | awk '{print $1}')
  echo $(( raw * 11 / 10 ))
}

echo "Current buffered reserve (wei): $(quote_reserve)"

# Optional alternative: pre-fund 0.001 HYPE once on 0x3333 (then you can pass --value 0 on each emit):
# cast send 0x0000000000000000000000000000000000003333 "fundCallbacks(address)" "$ACCOUNT" \
#   --value 0.001ether --rpc-url "$ELYSIUM_RPC" --private-key "$PRIVATE_KEY"
```

> **Nitro gas estimation note:** Never hardcode small fixed gas limits (like `21000` or `100000`) on Elysium — Arbitrum Nitro includes `gasUsedForL1` in intrinsic gas. Let `cast send` / `eth_estimateGas` size the gas limit automatically.

### 5.2 Action 1 — Move USDC from Spot → Perp (`usdClassTransfer`, action `7`)

Freshly activated HyperCore accounts hold their USDC in **Spot**. Move `15 USDC` (`15_000_000` in `1e6` scale) into Perp margin:

```bash
RESERVE=$(quote_reserve)
XFER_TX=$(cast send "$ACCOUNT" "transferSpotToPerp(uint64,uint64)" 15000000 0 \
  --value "$RESERVE" \
  --rpc-url "$ELYSIUM_RPC" --private-key "$PRIVATE_KEY" --json | jq -r '.transactionHash')
echo "transferSpotToPerp tx: $XFER_TX"

# Extract intentId from ActionEmitted(bytes32 indexed intentId, uint24 indexed actionId, uint256 reserved):
ACTION_TOPIC=$(cast keccak "ActionEmitted(bytes32,uint24,uint256)")
XFER_INTENT_ID=$(cast receipt "$XFER_TX" --rpc-url "$ELYSIUM_RPC" --json \
  | jq -r ".logs[] | select(.topics[0] == \"$ACTION_TOPIC\") | .topics[1]")
echo "XFER_INTENT_ID: $XFER_INTENT_ID"
```

**Wait ~5–10 seconds and confirm the margin transfer settled before placing an order** (submitting §5.3 before the transfer lands on HyperCore will reject for insufficient margin):

```bash
# Returns (settlement, status, neverRested, settledAt) — expect settlement == 2 (Final), status == 1 (ACCEPTED):
cast call "$ACCOUNT" "verdictState(bytes32)((uint8,uint8,uint64,uint40))" \
  "$XFER_INTENT_ID" --rpc-url "$ELYSIUM_RPC"

# Confirm 15.0 USDC is now available in HyperCore Perp margin:
curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"clearinghouseState\",\"user\":\"$ACCOUNT\"}" \
  | jq '{accountValue: .marginSummary.accountValue, withdrawable}'
```

### 5.3 Action 2 — Read live `markPx` onchain & place a resting GTC Limit Order (`EL1Read` + `EL1Write`)

Before emitting a perp order, keep HyperCore's order rules in mind (violations return `STATUS_REJECTED` from HyperCore):
- **Minimum notional:** `$10` (for non-reduce-only orders).
- **Price precision:** At most **5 significant figures** (integers exempt) and `6 - szDecimals` decimal places for perps (`8 - szDecimals` for spot). Raw `EL1Read.markPx` / `ElysiumTokenLib.markPx1e8` values can exceed 5 significant figures (e.g. `$47,171.5`); always pass order prices through `ElysiumTokenLib.roundPxToTick1e8(px1e8, szDecimals, isSpot, roundUp)` before `EL1Actions.limitOrder` / `modifyOrder` (`CoreLinkedProtocol.placeLimitOrderFromMark` does this automatically).
- **Size precision:** Rounded to `szDecimals` (`1e8` fixed-point for `EL1Actions.limitOrder`).
- **Asset ID vs. perp index:** Main-dex perps use the same ID in both spaces (Testnet BTC is **`3`**, SOL is `0`), but **HIP-3 perps** (`perp >= 10_000`) use `100_000 + perp` as their unified asset ID — always convert via `ElysiumTokenLib.perpAsset(perp)` before calling `EL1Actions.limitOrder`, `cancelByCloid`, `EL1Read.bbo`, or `EL1Read.orderByCloid` (passing a raw HIP-3 perp index collides with spot markets `10_000..99_999`).

`CoreLinkedProtocol.placeLimitOrderFromMark` combines **`EL1Read` and `EL1Write` in one atomic transaction**: it checks `EL1Read.requireLive(2_000)`, reads Testnet BTC `markPx` + `perpAssetInfo` via `ElysiumTokenLib.markPx1e8(3)`, sets a resting buy at **90% of live mark** (`priceBps = 9000`, floored to `$100` ticks = `10000000000` in `1e8`) for `0.0005 BTC` (`50000` in `1e8`, ~$20–$25 notional), and emits the GTC limit order.

Because this transaction reads `0x0806` (`markPx`) and `0x080A` (`perpAssetInfo`) onchain, it **requires an EIP-2930 access list** (omitting `--access-list` reverts `EL1ReadUnavailable(2)`):

```bash
OWNER=$(cast wallet address --private-key "$PRIVATE_KEY")
RESERVE=$(quote_reserve)

# 1. Preview the EIP-2930 access list discovered by eth_createAccessList
#    (should include 0x...0806 key 3 and 0x...080A key 3):
cast access-list "$ACCOUNT" \
  "placeLimitOrderFromMark(uint32,bool,uint16,uint64,uint64,uint64)" \
  3 true 9000 10000000000 50000 0 \
  --from "$OWNER" --value "$RESERVE" --rpc-url "$ELYSIUM_RPC"

# 2. Broadcast with --access-list (cast calls eth_createAccessList and attaches the EIP-2930 access list):
ORDER_TX=$(cast send "$ACCOUNT" \
  "placeLimitOrderFromMark(uint32,bool,uint16,uint64,uint64,uint64)" \
  3 true 9000 10000000000 50000 0 \
  --value "$RESERVE" --access-list \
  --rpc-url "$ELYSIUM_RPC" --private-key "$PRIVATE_KEY" --json | jq -r '.transactionHash')
echo "placeLimitOrderFromMark tx: $ORDER_TX"

# Extract intentId and auto-derived cloid from OrderEmitted(bytes32 indexed intentId, uint128 indexed cloid, uint32 indexed perp, uint256 reserved):
ORDER_TOPIC=$(cast keccak "OrderEmitted(bytes32,uint128,uint32,uint256)")
ORDER_INTENT_ID=$(cast receipt "$ORDER_TX" --rpc-url "$ELYSIUM_RPC" --json \
  | jq -r ".logs[] | select(.topics[0] == \"$ORDER_TOPIC\") | .topics[1]")
CLOID=$(cast receipt "$ORDER_TX" --rpc-url "$ELYSIUM_RPC" --json \
  | jq -r ".logs[] | select(.topics[0] == \"$ORDER_TOPIC\") | .topics[2]" | xargs cast to-dec)
echo "ORDER_INTENT_ID: $ORDER_INTENT_ID"
echo "CLOID (uint128): $CLOID"
```

---

## 6. Verify Results Onchain & Offchain (and Clean Up)

Wait ~5–10 seconds for the enclave to execute the limit order on HyperCore and `VerdictDispatcher` to deliver `onVerdict` back to your contract.

### 6.1 Verify sealed order verdict & escrow on Elysium

```bash
# Returns (settlement, status, neverRested, settledAt):
# settlement == 2 means Final; status == 1 means STATUS_ACCEPTED
cast call "$ACCOUNT" "verdictState(bytes32)((uint8,uint8,uint64,uint40))" \
  "$ORDER_INTENT_ID" --rpc-url "$ELYSIUM_RPC"

# Inspect available callback escrow & pending refund balance on 0x3333:
cast call 0x0000000000000000000000000000000000003333 \
  "callbackBalanceOf(address)(uint256)" "$ACCOUNT" --rpc-url "$ELYSIUM_RPC"
cast call 0x0000000000000000000000000000000000003333 \
  "callbackRefundableOf(address)(uint256)" "$ACCOUNT" --rpc-url "$ELYSIUM_RPC"
```

### 6.2 Verify the live resting order on HyperCore (`EL1Read` + `/info` API)

```bash
# 1. Onchain via EL1Read.orderByCloid (working == true, order.state == 1 (OPEN)):
cast call "$ACCOUNT" \
  "verifyOrderOnCore(uint32,uint128)(bool,(uint128,uint64,bool,uint64,uint64,uint8,bytes32,uint64,uint64,uint64),uint64,uint64)" \
  3 "$CLOID" --rpc-url "$ELYSIUM_RPC"

# 2. Offchain via HyperCore /info API (perp margin + open orders):
curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"clearinghouseState\",\"user\":\"$ACCOUNT\"}" | jq '{accountValue: .marginSummary.accountValue, withdrawable}'

curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"openOrders\",\"user\":\"$ACCOUNT\"}" | jq '.'
```

### 6.3 Action 3 — Cancel the test order (`cancelByCloid`, action `11`) & confirm cleanup

```bash
RESERVE=$(quote_reserve)
CANCEL_TX=$(cast send "$ACCOUNT" "cancelLimitOrder(uint32,uint128,uint64)" \
  3 "$CLOID" 0 \
  --value "$RESERVE" \
  --rpc-url "$ELYSIUM_RPC" --private-key "$PRIVATE_KEY" --json | jq -r '.transactionHash')
echo "cancelLimitOrder tx: $CANCEL_TX"

CANCEL_INTENT_ID=$(cast receipt "$CANCEL_TX" --rpc-url "$ELYSIUM_RPC" --json \
  | jq -r ".logs[] | select(.topics[0] == \"$ACTION_TOPIC\") | .topics[1]")
echo "CANCEL_INTENT_ID: $CANCEL_INTENT_ID"
```

After ~5–10 seconds, confirm the cancel verdict settled (`status == 1`) and the order is no longer resting (`working == false`, `state == 3` `ORDER_STATE_CANCELED`):

```bash
cast call "$ACCOUNT" "verdictState(bytes32)((uint8,uint8,uint64,uint40))" \
  "$CANCEL_INTENT_ID" --rpc-url "$ELYSIUM_RPC"

cast call "$ACCOUNT" \
  "verifyOrderOnCore(uint32,uint128)(bool,(uint128,uint64,bool,uint64,uint64,uint8,bytes32,uint64,uint64,uint64),uint64,uint64)" \
  3 "$CLOID" --rpc-url "$ELYSIUM_RPC"

curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"openOrders\",\"user\":\"$ACCOUNT\"}" | jq '.'
# expected: []
```

#### What if the order partially or completely fills?

Although `priceBps = 9000` (10% below mark) normally rests without filling, thin testnet liquidity or a sharp price move can partially or fully fill the buy before you cancel it:

- **Partial fill** (`working == true`, `state == 1`, `filledSz > 0`): `cancelLimitOrder` cancels only the remaining resting size; the filled portion stays open as a long BTC perp position.
- **Complete fill** (`working == false`, `state == 2` `ORDER_STATE_FILLED`, `filledSz == origSz`): `openOrders` is already `[]` and `cancelLimitOrder` settles `STATUS_REJECTED` (nothing left to cancel); the full `0.0005 BTC` is now an open long position.

To flatten any filled position, emit a **reduce-only** opposite-side IOC order (in production, `EL1Actions.limitOrder(3, false, limitPx1e8, filledSz1e8, true /* reduceOnly */, EL1Actions.TIF_IOC, 0)` priced slightly below mark; or in this example contract, `placeLimitOrderFromMark` with `isBuy = false`, `priceBps = 9500`, and `sz1e8` set to the filled size), then verify the position is closed (`szi == 0`) both onchain (`EL1Read.position2` at `0x0813`) and offchain:

```bash
# Onchain via EL1Read.position2 (0x0813): returns (szi, entryNtl, isolatedRawUsd) — first value == 0 means flat
cast abi-decode "f()((int64,uint64,int64))" "$(
  cast call 0x0000000000000000000000000000000000000813 \
    "$(cast abi-encode "f(address,uint32)" "$ACCOUNT" 3)" \
    --rpc-url "$ELYSIUM_RPC"
)"

# Offchain via HyperCore /info API (expected: [] when no open perp positions remain):
curl -s -X POST "$HYPERCORE_API" -H "Content-Type: application/json" \
  -d "{\"type\":\"clearinghouseState\",\"user\":\"$ACCOUNT\"}" | jq '.assetPositions'
```

### 6.4 Production Callback & Reconciliation Safety Rules

In your `IEL1WriteCallback` handlers ([examples/CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol), [examples/QuickstartTrader.sol](../examples/QuickstartTrader.sol), [test/helpers/FillStreamReceiver.sol](../test/helpers/FillStreamReceiver.sol)):

1. **Authenticate by signature against the emit-time agent (never `msg.sender`):** Call `VerdictLib.requireSignedBy(_activeIntentAgent(intentId), ...)` for verdicts; for fills, decode `f = VerdictLib.decodeFill(fill)` first and verify against **`_activeIntentAgent(f.placedBy)`**. Fill-report fields (`px`, `sz`, `cumSz`, `cumQuote`, `FILL_CROSSED`, `FILL_TERMINAL`) are **host-witnessed** within enclave bounds — never pay out proceeds on fill-report totals alone; cross-check via `EL1Read` ([docs/FILL_STREAMS.md](FILL_STREAMS.md#trust-boundary-host-witnessed-fill-fields)).
2. **Check gas before settling:** Call `VerdictLib.requireGas(VerdictLib.forwardable(REACTION_GAS, OVERHEAD))` before `FillStreamLib.notePlace` / `settle` / `applyFill` so a low-gas relayer cannot starve your post-settle reaction.
3. **Reconcile before retrying on silence, `STATUS_UNKNOWN` (`6`), or `STOPPED` (`8`):** Unfamiliar nonzero statuses verify over the raw wire status and normalize to `STATUS_UNKNOWN`. Only `STATUS_NOT_SUBMITTED` (`4`) is unconditionally retry-safe (fix the [cause](EL1WRITE.md#5-keep-a-timeout-and-reconcile-via-el1read) first, or the retry fails the same way); otherwise check `EL1Read.orderByCloid`, `EL1Read.openOrders`, and `EL1Read.userFillsInfo` / `userFills` first. **Retention-window caveat:** `orderByCloid` retains completed orders only within `orderStatusesAnchor().windowMs` / `maxItems` (shortened by node restarts); after eviction it returns `working == false`, `state == 0` (`ORDER_STATE_UNKNOWN`), `filledSz == 0`. Never treat `state == 0` as "never placed" or "unfilled" unless the snapshot is in the same `epoch`, `completeSinceMs <= emitCoreMs`, and `height >= requiredHeight` (and wait past expiry before replacing an order).

---

## 7. Installing into an Existing Foundry Project

To use `elysium-lib` as a library dependency inside your own Foundry project:

```bash
forge install kinetiq-research/elysium-lib
```

Pinned submodules: `lib/forge-std` (`429be6ed`, `v1.18.0`), `lib/openzeppelin-contracts` (`56a3de2c`), `lib/openzeppelin-contracts-upgradeable` (`c9f48f0d`, `v5.6.0`), `lib/solady` (`017c8fcf`, `v0.1.27`).

Add to your project's `remappings.txt` (required so Forge maps `elysium-lib/` to `src/` instead of the repo root):

```txt
elysium-lib/=lib/elysium-lib/src/
```

Add to `foundry.toml`:

```toml
[profile.default]
solc = "0.8.28"
evm_version = "cancun"
optimizer = true
optimizer_runs = 200
```

> **Contract size tip:** If a single contract combines `EL1Read`, `EL1Write`, `ElysiumCoreLinked`, `FillStreamLib`, and `VerdictLib`, enable `via_ir = true` or lower `optimizer_runs` to stay comfortably under the 24 KB EIP-170 runtime limit.

---

## 8. Reference Docs

| Topic | Guide |
|---|---|
| Reading HyperCore (`EL1Read`), gas capping, Pure EIP-2930 access lists | [docs/EL1READ.md](EL1READ.md) |
| Writing to HyperCore (`EL1Write`), 25 `EL1Actions`, callback escrow, rate limits | [docs/EL1WRITE.md](EL1WRITE.md) |
| Tracking verdicts & resting-order fills (`FillStreamLib`) | [docs/FILL_STREAMS.md](FILL_STREAMS.md) |
| HyperEVM companion contract (`CoreAccount`), deployment paths & bridging | [docs/CORE_ACCOUNT.md](CORE_ACCOUNT.md) |
| Three-layer token resolution (`ElysiumTokenLib` & `CoreTokenRegistry`) | [docs/CORE_TOKEN_REGISTRY.md](CORE_TOKEN_REGISTRY.md) |
| Compiling examples | [examples/CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol), [examples/DeployCoreAccount.s.sol](../examples/DeployCoreAccount.s.sol), [examples/QuickstartReader.sol](../examples/QuickstartReader.sol), [examples/QuickstartTrader.sol](../examples/QuickstartTrader.sol), [test/helpers/FillStreamReceiver.sol](../test/helpers/FillStreamReceiver.sol) |
