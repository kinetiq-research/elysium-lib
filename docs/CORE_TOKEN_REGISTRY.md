# Populating `CoreTokenRegistry`

`CoreTokenRegistry` ([src/contracts/CoreTokenRegistry.sol](../src/contracts/CoreTokenRegistry.sol)) is a **write-once** onchain registry on Elysium that maps HyperCore `uint32` token indices ↔ HyperEVM ERC-20 addresses:

- **Direct HIP-1 ERC-20s (`register(uint32)` / `batchRegister(uint32[])`):** **100% permissionless** — HyperCore itself enforces deployer consent on `evmContract`, so anyone (keeper, deployer, or user) can register bridged direct HIP-1 tokens with zero admin permissions.
- **`HyperCoreDepositFactory` deposit wallets (`register(uint32,address,address)` / `batchRegister(...)`):** **curator-gated + CREATE2-proven** — requires both `msg.sender == owner()` (the curator) and an onchain CREATE2 proof against `HyperCoreDepositFactory`. Because `HyperCoreDepositFactory.createWallet` is permissionless for any underlying ERC-20, gating deposit-wallet entries to the curator prevents an attacker from wrapping someone else's unregistered ERC-20 under a fake Core ticker and squatting `hyperEvmToCore[erc20]`.
- **Curator = OpenZeppelin `Ownable2Step` owner:** hand over with `transferOwnership` + `acceptOwnership`. `renounceOwnership` is disabled (`RenounceDisabled`) so deposit-wallet registration can never be locked out of this fixed-address registry.
- **Pre-seeded at deploy:** Circle native USDC (`coreToken = 0`) is automatically seeded in the constructor on both Elysium Mainnet (`99901`) and Testnet (`99801`).
- **Native HYPE (`150` mainnet / `1105` testnet):** intentionally disallowed (`HypeDisallowed`); use `ElysiumTokenLib.isHype(coreToken)`.
- **Elysium token address:** never stored in the registry — always resolved live via `ElysiumTokenLib.hyperEvmToElysium(hyperEvmToken)`. Protocols call `ElysiumTokenLib` (`coreToHyperEvm`, `coreToElysium`, `hyperEvmToCore`, `elysiumToCore`, `evmContractToCore`), which reads `ElysiumTokenLib.CORE_TOKEN_REGISTRY` directly so contracts do not need to store or pass a registry address (`CoreTokenRegistry` also exposes `coreToElysium` and `elysiumToCore` views for offchain callers).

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

> **Mainnet:** `CoreTokenRegistry` is not deployed on Elysium mainnet yet, so every `ElysiumTokenLib` function that reads the registry (`coreToHyperEvm`, `coreToElysium`, `hyperEvmToCore`, `elysiumToCore`, `evmContractToCore`) reverts there until it is.

---

## Selecting an Overload

There are two kinds of HyperCore-linked tokens:

1. **Direct HIP-1 ERC-20s** (e.g., `PURR`, `KNTQ`, `uBTC`, `uETH`, `uSOL`): `tokenInfo(coreToken).evmContract` **is** the HyperEVM ERC-20 itself.
   - Use the **1-arg** overload: `register(uint32 coreToken)` (or `batchRegister(uint32[] coreTokens)`).
   - Requires the token to already be bridged between HyperEVM and Elysium (`ElysiumTokenLib.hyperEvmToElysium(evmContract) != address(0)`).
   - Safe against misuse: calling 1-arg `register(coreToken)` on a deposit-wallet token always reverts `NotBridgedDirectToken` rather than recording the deposit wallet as the ERC-20.

2. **`HyperCoreDepositFactory` tokens** (e.g., graduated Elysium-native mirror tokens like `EACCAT`, `MONTRA`): `tokenInfo(coreToken).evmContract` is a **deposit wallet proxy** on HyperEVM that escrows the real HyperEVM ERC-20.
   - Because Elysium contracts cannot read HyperEVM contract storage directly — and `HyperCoreDepositFactory.createWallet` is permissionless for arbitrary underlyings — the curator (`owner()`) submits the ERC-20 address and linkage finalizer to the **3-arg** overload: `register(uint32 coreToken, address hyperEvmToken, address finalizer)` (or `batchRegister(uint32[], address[], address[])`).
   - `CoreTokenRegistry` checks `msg.sender == owner()` **and** cryptographically proves onchain that `CREATE2(depositFactory, salt(hyperEvmToken, coreToken, finalizer), BeaconProxy(depositBeacon, initialize(...))) == tokenInfo(coreToken).evmContract`.

---

## Case 1: Registering Direct HIP-1 Tokens (1 Parameter)

If you know the HyperCore `uint32` token index (e.g., `1` for `PURR`, `124` for `KNTQ`, `197` for `uBTC`), and the token is already bridged to Elysium:

```bash
# Single token
cast send $REGISTRY "register(uint32)" 197 \
  --rpc-url $ELYSIUM_RPC --private-key $PRIVATE_KEY

# Batch (skips any already-registered indices; safe against keeper races)
cast send $REGISTRY "batchRegister(uint32[])" "[1,124,197,221,254]" \
  --rpc-url $ELYSIUM_RPC --private-key $PRIVATE_KEY
```

---

## Case 2: Registering `HyperCoreDepositFactory` Tokens (3 Parameters)

To call `register(uint32 coreToken, address hyperEvmToken, address finalizer)`, you need three values:
1. **`coreToken`**: HyperCore `uint32` spot token index.
2. **`hyperEvmToken`**: the underlying HyperEVM ERC-20 escrowed by the deposit wallet.
3. **`finalizer`**: the `hyperCoreDeployer` address passed to `HyperCoreDepositFactory.createWallet(underlying, tickerIndex, hyperCoreDeployer)` when the wallet was deployed.
   - *Note:* If `finalizer == tokenInfo(coreToken).deployer`, passing `address(0)` works too, because `CoreTokenRegistry` falls back to `info.deployer`. However, on mainnet tokens like `EACCAT` (`1332`) and `MONTRA` (`1334`), the linkage finalizer differs from `info.deployer`, so reading the explicit `finalizer` from HyperEVM always works.

### Method A: Manual Lookup for One Token (via `cast` + HyperEVM RPC)

**Step 1 — Get `evmContract` for `coreToken`**

Query HyperCore's `spotMeta` API (or `0x80C` `tokenInfo(coreToken)` on Elysium):

```bash
# Using HyperCore REST API (returns evmContract address for the given token index)
curl -s -X POST https://api.hyperliquid.xyz/info \
  -H "Content-Type: application/json" \
  -d '{"type":"spotMeta"}' \
  | jq '.tokens[] | select(.index == 1332) | {name, index, evmContract: .evmContract.address}'
```

For mainnet `EACCAT` (`1332`), `evmContract` is `0x86f273A9DfB892Cb09d9E54fd2e72F2E41f8141F`.

**Step 2 — Read `hyperEvmToken` (`underlying`) and `finalizer` from the deposit wallet on HyperEVM**

`HyperCoreDepositWallet` exposes `underlying()` as a view function and stores `hyperCoreDeployer` (`finalizer`) at the fixed storage slot `keccak256("HyperCore deployer") = 0x8c306a6a12fff1951878e8621be6674add1102cd359dd968efbbe797629ef84f`:

```bash
WALLET=0x86f273A9DfB892Cb09d9E54fd2e72F2E41f8141F

# 1. Read underlying HyperEVM ERC-20
UNDERLYING=$(cast call $WALLET "underlying()(address)" --rpc-url $HYPEREVM_RPC)

# 2. Read finalizer from storage slot keccak256("HyperCore deployer")
RAW_FINALIZER=$(cast storage $WALLET \
  0x8c306a6a12fff1951878e8621be6674add1102cd359dd968efbbe797629ef84f \
  --rpc-url $HYPEREVM_RPC)
FINALIZER=$(cast parse-bytes32-address $RAW_FINALIZER)

echo "underlying: $UNDERLYING"
echo "finalizer:  $FINALIZER"
```

*(For mainnet `EACCAT` `1332`, this returns `underlying = 0x5Ad6fb021897aD25aA755F67D8Cb934a49704Aaf` and `finalizer = 0x23817fB5CB329D3F59b80deC6719B1Aac7eFE79F`.)*

**Step 3 — Verify the CREATE2 proof locally before sending**

```bash
PREDICTED=$(cast call $REGISTRY \
  "predictDepositWallet(address,uint64,address)(address)" \
  $UNDERLYING 1332 $FINALIZER \
  --rpc-url $ELYSIUM_RPC)

echo "predicted: $PREDICTED"
echo "expected:  $WALLET"
```

If `predicted == WALLET`, the onchain proof is guaranteed to pass.

**Step 4 — Register on Elysium**

```bash
cast send $REGISTRY "register(uint32,address,address)" \
  1332 $UNDERLYING $FINALIZER \
  --rpc-url $ELYSIUM_RPC --private-key $PRIVATE_KEY
```

---

### Method B: Automated Keeper / Indexer Flow

An offchain keeper can help keep `CoreTokenRegistry` populated using two distinct workflows — **note that deposit-wallet registrations MUST NOT be blindly automated** (see security warning below):

#### 1. Deposit-Wallet Tokens (Curator-Verified Event Indexing on HyperEVM)

> **SECURITY WARNING — Never blindly register every `WalletDeployed` event:**
> `HyperCoreDepositFactory.createWallet(underlying, tickerIndex, hyperCoreDeployer)` is **permissionless** and allows **multiple genuine deposit wallets to be created for the exact same HyperEVM ERC-20** under different `tickerIndex` values.
>
> An attacker can deploy a worthless HIP-1 token `X` on HyperCore, deploy a genuine Kinetiq deposit wallet wrapping someone else's real ERC-20 `T` under ticker `X`, and finalize the link on HyperCore. That wallet will pass both `tokenInfo(X).evmContract == wallet` **and** `CoreTokenRegistry`'s onchain CREATE2 proof!
>
> - If a curator keeper blindly registers `(X, T, attacker)`, it **permanently squats `hyperEvmToCore[T] = X`** (write-once!) and tricks downstream protocols using the registry into bridging real `T` into the attacker's worthless ticker `X` (**token robbery**).
> - **Required curator rule:** Use `WalletDeployed` logs only as a *candidate discovery feed*, and **verify offchain that `tickerIndex` is the canonical, issuer-authorized HyperCore token for `underlying`** (and that `underlying` is not a direct HIP-1 token or another project's ERC-20) before signing `register` / `batchRegister` with the `curator` key.

To discover candidate deployments, index `WalletDeployed` logs emitted by `HyperCoreDepositFactory` on HyperEVM:

- **Event signature:** `WalletDeployed(address indexed wallet, address indexed underlying, uint64 indexed tickerIndex, address hyperCoreDeployer)`
- **Topic 0:** `0xea18739a63bdbee94f1ea13b65d326b3d9b4c7978338ddc3d4d216941df68714`

```bash
cast logs \
  --address 0x9aD2639eB48FD7dd0f6F310F04aF5A9f7937cf6c \
  "WalletDeployed(address indexed wallet, address indexed underlying, uint64 indexed tickerIndex, address hyperCoreDeployer)" \
  --from-block 0 --rpc-url $HYPEREVM_RPC
```

For each emitted `(wallet, underlying, tickerIndex, hyperCoreDeployer)`:
1. Skip if `registry.coreToHyperEvm(tickerIndex) != address(0)` or `registry.hyperEvmToCore(underlying)` already exists.
2. Check on HyperCore (`spotMeta` or Elysium `0x80C`) that `tokenInfo(tickerIndex).evmContract == wallet` (confirms `finalizeEvmContract` has already executed on HyperCore — wallets deployed *before* finalization will revert `NotLinkedToEvm` until finalized).
3. **Curator verification gate (mandatory):** Confirm `(underlying, tickerIndex)` against your canonical allowlist / issuer verification (e.g., official Elysium launchpad graduation records). **Never auto-approve unverified `WalletDeployed` events.**
4. Submit verified entries from the curator (`owner()`) account via:
   ```solidity
   registry.batchRegister(coreTokens, hyperEvmTokens, finalizers);
   ```
   `batchRegister` skips any `coreToken` already registered onchain, so concurrent curator submissions never revert on races.

#### 2. Direct HIP-1 Tokens (Periodic Poll of HyperCore `spotMeta`)
1. Fetch `{"type":"spotMeta"}` from the HyperCore API and filter tokens where `evmContract.address != null` and `index != hypeTokenId`.
2. Skip any `index` where `registry.coreToHyperEvm(index) != address(0)`.
3. For each remaining `(index, evmContract)`, check on Elysium whether `ElysiumTokenLib.hyperEvmToElysium(evmContract) != address(0)` (e.g., via `eth_call` simulation of `register(index)`).
   - If non-zero → it is a bridged direct HIP-1 ERC-20; include `index` in a `batchRegister(uint32[])` transaction.
   - If zero → either the token is not yet bridged to Elysium, or `evmContract` is a deposit wallet (handled by loop #1 above).

---

## Troubleshooting Reverts

| Error | Cause & Fix |
|---|---|
| `HypeDisallowed(coreToken)` | Tried to register native HYPE (`150` mainnet / `1105` testnet). Not stored in the registry; use `ElysiumTokenLib.isHype`. |
| `AlreadyRegistered(coreToken)` | `coreToken` is already registered (single `register` reverts; use `batchRegister` to auto-skip). |
| `NotLinkedToEvm(coreToken)` | `EL1Read.tokenInfo(coreToken).evmContract == address(0)`. Wait until `finalizeEvmContract` completes on HyperCore. |
| `NotBridgedDirectToken(coreToken, target)` | Called 1-arg `register(coreToken)` (or passed `hyperEvmToken == evmContract`), but `ElysiumTokenLib.hyperEvmToElysium(target) == address(0)`. Either bridge the token to Elysium first, or — if `target` is a deposit wallet — use the 3-arg `register(coreToken, underlying, finalizer)` overload. |
| `InvalidDepositWalletProof(coreToken, target, evmContract)` | `predictDepositWallet(target, coreToken, finalizer) != evmContract`. Verify `underlying()` and storage slot `0x8c306a6a...9ef84f` on `evmContract` on HyperEVM; note that only wallets deployed by Kinetiq's `HyperCoreDepositFactory` are supported. |
| `HyperEvmTokenAlreadyRegistered` / `EvmContractAlreadyRegistered` | The HyperEVM ERC-20 or linked `evmContract` is already mapped to another `coreToken` (1:1 uniqueness invariant). |
