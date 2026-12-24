# Token Resolution & `CoreTokenRegistry`

Tokens in the Elysium stack exist across three layers:

```text
HyperCore (uint32 index)  <── CoreTokenRegistry ──>  HyperEVM (ERC-20)  <── Arbitrum Gateway (live) ──>  Elysium (ERC-20)
```

- **If you are building a protocol on Elysium:** Just call [`ElysiumTokenLib`](../src/libraries/ElysiumTokenLib.sol) (`coreToHyperEvm`, `coreToElysium`, `hyperEvmToCore`, `elysiumToCore`, `evmContractToCore`, `isHype`). You never need to store or pass a registry address — `ElysiumTokenLib` reads `CORE_TOKEN_REGISTRY` automatically and resolves the Elysium ERC-20 live through the Arbitrum bridge gateway.
- **If a token is missing from the registry (or you run a keeper/curator):** Use the steps below to register it in [`CoreTokenRegistry`](../src/contracts/CoreTokenRegistry.sol).

## How `CoreTokenRegistry` Works

`CoreTokenRegistry` is a **write-once** registry on Elysium mapping HyperCore `uint32` token indices ↔ HyperEVM ERC-20 addresses:

- **Direct HIP-1 ERC-20s (`register(uint32)` / `batchRegister(uint32[])`):** **100% permissionless.** HyperCore enforces deployer consent on `evmContract`, so anyone can register a bridged direct HIP-1 token.
- **`HyperCoreDepositFactory` deposit wallets (`register(uint32,address,address)` / `batchRegister(...)`):** **Curator-gated + CREATE2-proven.** Requires `msg.sender == owner()` (the curator) **and** an onchain CREATE2 proof against `HyperCoreDepositFactory`. Because `createWallet` on HyperEVM is permissionless for any underlying ERC-20, curator gating stops attackers from wrapping someone else's ERC-20 under a fake Core ticker and squatting its mapping.
- **Curator ownership:** Managed via OpenZeppelin `Ownable2Step` (`transferOwnership` + `acceptOwnership`). `renounceOwnership` is disabled so deposit-wallet registration can never be permanently locked.
- **Pre-seeded & special tokens:**
  - **Circle USDC (`coreToken = 0`)** is pre-seeded at deploy on both Mainnet (`99901`) and Testnet (`99801`).
  - **Native HYPE (`150` mainnet / `1105` testnet)** is intentionally disallowed (`HypeDisallowed`); check `ElysiumTokenLib.isHype(coreToken)` instead.

---

## Network Addresses

| Parameter | Elysium Mainnet (`99901`) | Elysium Testnet (`99801`) |
|---|---|---|
| Elysium RPC | `https://rpc.elysium.kinetiq.xyz` | `https://testnet-rpc.elysium.kinetiq.xyz` |
| HyperEVM RPC | `https://rpc.hyperliquid.xyz/evm` | `https://rpc.hyperliquid-testnet.xyz/evm` |
| HyperCore API | `https://api.hyperliquid.xyz/info` | `https://api.hyperliquid-testnet.xyz/info` |
| `HyperCoreDepositFactory` (HyperEVM) | `0x9aD2639eB48FD7dd0f6F310F04aF5A9f7937cf6c` | `0x3eE2213b911014BF4A38d469205A1D9ea6B4a0f6` |
| `HyperCoreDepositWallet` Beacon (HyperEVM) | `0x14C57681F6454FB8BfC736D39c649C4d9FefE672` | `0x50F1d3B48c34ef36430f60dD432c4E2bF31ff0E1` |
| `CoreTokenRegistry` (Elysium, deterministic CREATE2) | Not yet deployed | `0x1EB4ed82F4997D4f181e9706aeA925AeCbA62B4A` |

> **Mainnet status:** `CoreTokenRegistry` is not deployed on Elysium mainnet yet, so every `ElysiumTokenLib` helper that reads the registry (`coreToHyperEvm`, `coreToElysium`, `hyperEvmToCore`, `elysiumToCore`, `evmContractToCore`) reverts on mainnet until it is deployed.

---

## Which Overload to Use

HyperCore-linked tokens fall into two shapes:

1. **Direct HIP-1 ERC-20s** (e.g., `PURR`, `KNTQ`, `uBTC`, `uETH`, `uSOL`): `tokenInfo(coreToken).evmContract` **is** the HyperEVM ERC-20 itself.
   - Call the **1-arg** overload: `register(uint32 coreToken)` or `batchRegister(uint32[] coreTokens)`.
   - The token must already be bridged between HyperEVM and Elysium (`ElysiumTokenLib.hyperEvmToElysium(evmContract) != address(0)`).
   - Safe against mistakes: calling 1-arg `register(coreToken)` on a deposit-wallet token reverts `NotBridgedDirectToken` instead of recording the deposit wallet as the ERC-20.

2. **`HyperCoreDepositFactory` tokens** (e.g., graduated Elysium-native mirror tokens like `EACCAT`, `MONTRA`): `tokenInfo(coreToken).evmContract` is a **deposit wallet proxy** on HyperEVM that escrows the real HyperEVM ERC-20.
   - Because Elysium contracts cannot read HyperEVM contract storage directly — and `HyperCoreDepositFactory.createWallet` is permissionless — the curator (`owner()`) calls the **3-arg** overload: `register(uint32 coreToken, address hyperEvmToken, address finalizer)` or `batchRegister(uint32[], address[], address[])`.
   - `CoreTokenRegistry` checks `msg.sender == owner()` **and** proves onchain that `CREATE2(depositFactory, salt(hyperEvmToken, coreToken, finalizer), BeaconProxy(depositBeacon, initialize(...))) == tokenInfo(coreToken).evmContract`.

---

## Case 1: Registering Direct HIP-1 Tokens (Permissionless, 1 Param)

If you know the HyperCore `uint32` token index (e.g., `1` for `PURR`, `124` for `KNTQ`, `197` for `uBTC`) and the token is already bridged to Elysium:

```bash
# Single token
cast send $REGISTRY "register(uint32)" 197 \
  --rpc-url $ELYSIUM_RPC --private-key $PRIVATE_KEY

# Batch (skips already-registered indices; safe against keeper races)
cast send $REGISTRY "batchRegister(uint32[])" "[1,124,197,221,254]" \
  --rpc-url $ELYSIUM_RPC --private-key $PRIVATE_KEY
```

---

## Case 2: Registering `HyperCoreDepositFactory` Tokens (Curator, 3 Params)

To call `register(uint32 coreToken, address hyperEvmToken, address finalizer)`, gather three values:

1. **`coreToken`**: HyperCore `uint32` spot token index.
2. **`hyperEvmToken`**: the underlying HyperEVM ERC-20 escrowed by the deposit wallet.
3. **`finalizer`**: the `hyperCoreDeployer` address passed to `HyperCoreDepositFactory.createWallet(underlying, tickerIndex, hyperCoreDeployer)` at wallet creation.
   - *Tip:* If `finalizer == tokenInfo(coreToken).deployer`, passing `address(0)` also works (the registry falls back to `info.deployer`). Because some mainnet tokens (like `EACCAT` `1332` and `MONTRA` `1334`) use a different finalizer than `info.deployer`, reading the explicit `finalizer` from HyperEVM is always safest.

### Method A: Manual Lookup for One Token

**Step 1 — Look up `evmContract` for `coreToken`**

Query HyperCore's `spotMeta` API (or Elysium's `tokenInfo` precompile at `0x000000000000000000000000000000000000080C`):

```bash
curl -s -X POST https://api.hyperliquid.xyz/info \
  -H "Content-Type: application/json" \
  -d '{"type":"spotMeta"}' \
  | jq '.tokens[] | select(.index == 1332) | {name, index, evmContract: .evmContract.address}'
```

For mainnet `EACCAT` (`1332`), `evmContract` is `0x86f273A9DfB892Cb09d9E54fd2e72F2E41f8141F`.

**Step 2 — Read `hyperEvmToken` (`underlying`) and `finalizer` from HyperEVM**

`HyperCoreDepositWallet` exposes `underlying()` and stores `finalizer` (`hyperCoreDeployer`) at storage slot `keccak256("HyperCore deployer") = 0x8c306a6a12fff1951878e8621be6674add1102cd359dd968efbbe797629ef84f`:

```bash
WALLET=0x86f273A9DfB892Cb09d9E54fd2e72F2E41f8141F

UNDERLYING=$(cast call $WALLET "underlying()(address)" --rpc-url $HYPEREVM_RPC)

RAW_FINALIZER=$(cast storage $WALLET \
  0x8c306a6a12fff1951878e8621be6674add1102cd359dd968efbbe797629ef84f \
  --rpc-url $HYPEREVM_RPC)
FINALIZER=$(cast parse-bytes32-address $RAW_FINALIZER)

echo "underlying: $UNDERLYING"
echo "finalizer:  $FINALIZER"
```

*(For mainnet `EACCAT` `1332`: `underlying = 0x5Ad6fb021897aD25aA755F67D8Cb934a49704Aaf`, `finalizer = 0x23817fB5CB329D3F59b80deC6719B1Aac7eFE79F`.)*

**Step 3 — Dry-run the CREATE2 proof**

```bash
PREDICTED=$(cast call $REGISTRY \
  "predictDepositWallet(address,uint64,address)(address)" \
  $UNDERLYING 1332 $FINALIZER \
  --rpc-url $ELYSIUM_RPC)

echo "predicted: $PREDICTED"
echo "expected:  $WALLET"
```

If `predicted == WALLET`, the onchain proof will succeed.

**Step 4 — Register on Elysium (from the curator account)**

```bash
cast send $REGISTRY "register(uint32,address,address)" \
  1332 $UNDERLYING $FINALIZER \
  --rpc-url $ELYSIUM_RPC --private-key $PRIVATE_KEY
```

---

### Method B: Automated Keeper / Indexer Flow

An offchain keeper can keep `CoreTokenRegistry` populated using two workflows — **never blindly automate deposit-wallet approvals**:

#### 1. Deposit-Wallet Tokens (Curator-Verified Event Indexing on HyperEVM)

> **SECURITY WARNING — Never blindly register every `WalletDeployed` event:**
> `HyperCoreDepositFactory.createWallet(underlying, tickerIndex, hyperCoreDeployer)` is **permissionless** and allows **multiple genuine deposit wallets for the exact same HyperEVM ERC-20** under different `tickerIndex` values.
>
> An attacker can create a worthless HIP-1 token `X` on HyperCore, wrap someone else's real ERC-20 `T` in a genuine Kinetiq deposit wallet under ticker `X`, and finalize the link on HyperCore. That wallet passes both `tokenInfo(X).evmContract == wallet` **and** `CoreTokenRegistry`'s CREATE2 proof.
>
> - Blindly registering `(X, T, attacker)` **permanently squats `hyperEvmToCore[T] = X`** (write-once!) and causes downstream protocols to bridge real `T` into the attacker's worthless ticker `X` (**token robbery**).
> - **Required curator rule:** Treat `WalletDeployed` logs strictly as a *candidate feed*, and verify offchain that `tickerIndex` is the canonical, issuer-authorized HyperCore token for `underlying` before signing `register` / `batchRegister`.

Index `WalletDeployed` logs emitted by `HyperCoreDepositFactory` on HyperEVM:

- **Event:** `WalletDeployed(address indexed wallet, address indexed underlying, uint64 indexed tickerIndex, address hyperCoreDeployer)`
- **Topic 0:** `0xea18739a63bdbee94f1ea13b65d326b3d9b4c7978338ddc3d4d216941df68714`

```bash
cast logs \
  --address 0x9aD2639eB48FD7dd0f6F310F04aF5A9f7937cf6c \
  "WalletDeployed(address indexed wallet, address indexed underlying, uint64 indexed tickerIndex, address hyperCoreDeployer)" \
  --from-block 0 --rpc-url $HYPEREVM_RPC
```

For each `(wallet, underlying, tickerIndex, hyperCoreDeployer)`:
1. Skip if `registry.coreToHyperEvm(tickerIndex) != address(0)` or `registry.hyperEvmToCore(underlying)` already exists.
2. Check on HyperCore (`spotMeta` or Elysium `0x000000000000000000000000000000000000080C`) that `tokenInfo(tickerIndex).evmContract == wallet` (wallets deployed before `finalizeEvmContract` revert `NotLinkedToEvm`).
3. **Curator verification gate (mandatory):** Verify `(underlying, tickerIndex)` against canonical issuer / launchpad records.
4. Submit verified entries from the curator account:
   ```solidity
   registry.batchRegister(coreTokens, hyperEvmTokens, finalizers);
   ```
   `batchRegister` auto-skips already-registered indices so concurrent submissions never race.

#### 2. Direct HIP-1 Tokens (Periodic Poll of HyperCore `spotMeta`)

1. Fetch `{"type":"spotMeta"}` from the HyperCore API and filter tokens with `evmContract.address != null` and `index != hypeTokenId`.
2. Skip any `index` where `registry.coreToHyperEvm(index) != address(0)`.
3. For each remaining `(index, evmContract)`, check on Elysium whether `ElysiumTokenLib.hyperEvmToElysium(evmContract) != address(0)` (or simulate `register(index)` via `eth_call`):
   - Non-zero → bridged direct HIP-1 ERC-20; include `index` in `batchRegister(uint32[])`.
   - Zero → either not bridged to Elysium yet, or `evmContract` is a deposit wallet (handled by workflow #1).

---

## Troubleshooting Reverts

| Error | Cause & Fix |
|---|---|
| `HypeDisallowed(coreToken)` | Tried to register native HYPE (`150` mainnet / `1105` testnet). Use `ElysiumTokenLib.isHype` instead. |
| `AlreadyRegistered(coreToken)` | `coreToken` is already registered (single `register` reverts; `batchRegister` skips it). |
| `NotLinkedToEvm(coreToken)` | `EL1Read.tokenInfo(coreToken).evmContract == address(0)`. Wait for `finalizeEvmContract` to execute on HyperCore. |
| `NotBridgedDirectToken(coreToken, target)` | Called 1-arg `register(coreToken)` (or passed `hyperEvmToken == evmContract`), but `ElysiumTokenLib.hyperEvmToElysium(target) == address(0)`. Bridge the token to Elysium first, or — if `target` is a deposit wallet — use the 3-arg curator overload. |
| `InvalidDepositWalletProof(coreToken, target, evmContract)` | `predictDepositWallet(target, coreToken, finalizer) != evmContract`. Re-check `underlying()` and storage slot `0x8c306a6a12fff1951878e8621be6674add1102cd359dd968efbbe797629ef84f` on `evmContract` on HyperEVM (only Kinetiq `HyperCoreDepositFactory` wallets are supported). |
| `HyperEvmTokenAlreadyRegistered` / `EvmContractAlreadyRegistered` | The HyperEVM ERC-20 or linked `evmContract` is already mapped to another `coreToken` (1:1 uniqueness). |
