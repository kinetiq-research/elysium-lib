# `CoreAccount` Specification

`CoreAccount` ([src/contracts/hyperevm/CoreAccount.sol](../src/contracts/hyperevm/CoreAccount.sol)) is the canonical HyperEVM companion contract paired with an Elysium protocol contract using `EL1Write` ([ElysiumCoreLinked.sol](../src/contracts/ElysiumCoreLinked.sol)).

Because HyperEVM's `CoreWriter` (`0x3333333333333333333333333333333333333333`) attributes actions to `msg.sender`, **`address(this)` IS the HyperCore account**.

---

## 1. Architecture & Deployment Model

- **Two factories, one address:** Same-address deployments use a pair of factories that live at the **same address `F`** on both chains but run **different code**:
  - [ElysiumAccountFactory](../src/contracts/ElysiumAccountFactory.sol) (Elysium only): `deployElysium(userSalt, creationCode)` deploys any contract, plus the `elysiumDeployment` registry that `ElysiumCoreLinked` checks.
  - [CoreAccountFactory](../src/contracts/hyperevm/CoreAccountFactory.sol) (HyperEVM only): deploys `CoreAccount` proxies only (`deployFromElysium`, `deployCoreAccount`, `deployDirectForExistingElysium`). It has no way to deploy arbitrary bytecode, so every contract it creates runs the canonical `coreAccountImplementation`. No chain-ID guards are needed: each side simply lacks the other side's entrypoints.
- **Immutable HyperEVM EIP-1167 minimal proxy via Solady `CREATE3`:** `CoreAccountFactory` deploys a canonical 45-byte EIP-1167 minimal proxy via Solady `CREATE3` and atomically calls `initialize` in the same transaction. The implementation address is hardcoded in the proxy bytecode (no ERC-1967 storage slot) and `CoreAccount` exposes **no upgrade function**, so the HyperEVM Core account remains permanently immutable regardless of what contract pattern the linked Elysium side uses.
- **Same-address cross-chain identity (no proxy required on Elysium):** `CREATE3` computes a child address purely from `(F, salt)`, independent of `creationCode`. Deploying **any** Elysium contract (a plain non-proxy contract with normal `constructor` and `immutable`s, a UUPS `ERC1967Proxy`, or a Diamond) via `ElysiumAccountFactory.deployElysium` and its HyperEVM companion via `CoreAccountFactory.deployFromElysium` (Outbox-authenticated) or `deployCoreAccount` (same deployer) places both contracts at the **exact same address `A`** on Elysium and HyperEVM.
- **Existing Elysium contracts:** Protocols already deployed without `deployElysium` can deploy a separate-address `CoreAccount` via `CoreAccountFactory.deployDirectForExistingElysium` (the salt binds the caller, so it cannot be front-run) and link it with `_initCoreLink(epoch, coreAccount, address(0))`.
- **Storage layout:** ERC-7201 namespaced storage (`erc7201:elysium.storage.CoreAccount` at slot `0x8ba036241e336a049ff5009c41c7156da036929c54c80e9e58e8b2b88f447e00`), paired with OpenZeppelin v5 `Initializable`, `Ownable2StepUpgradeable`, and `ReentrancyGuardTransient` (EIP-1153 transient storage, zero persistent storage slots).

### 1.1 Address Derivation

Both factories derive the same salt and predict with Solady `CREATE3.predictDeterministicAddress`, so `computeAddress` returns the same `A` on both chains. `A` depends on exactly three inputs: `F`, `deployer`, and `userSalt`.

```solidity
salt = keccak256(abi.encode(deployer, userSalt));                          // binds the deployer: no front-running
stub = keccak256(0xff ++ F ++ salt ++ CREATE3.PROXY_INITCODE_HASH)[12:];   // CREATE2 of Solady's stub
A    = keccak256(0xd6 ++ 0x94 ++ stub ++ 0x01)[12:];                       // stub's CREATE at nonce 1
```

Separate-address Core accounts (`CoreAccountFactory` only) use domain-separated salts so they never collide with same-address pairs.

### 1.2 Deploying the Factory Pair

Because the two factories have different bytecode, `F` cannot come from plain `CREATE2` (which hashes the init code). Deploy both through a **caller-bound `CREATE3` deployer** with the same deployer key and salt on each chain (e.g. CreateX with a permissioned salt: first 20 bytes = deployer address, byte 21 = `0x00` so the chain ID is **not** mixed in). A fresh EOA doing plain `CREATE` at the same nonce on both chains also works, but requires strict nonce discipline.

The address `F` no longer proves which code is at `F`, so the deployment itself carries the trust:

1. **Caller-bound salt is mandatory.** Otherwise anyone could place their own contract at `F` on a chain where it is not yet deployed: on Elysium, a factory that hands out arbitrary `A`s, which then pass `deployFromElysium`'s `l2ToL1Sender() == A` check; on HyperEVM, arbitrary code at users' addresses.
2. **Deploy both sides together.** Until `F` exists on a chain, the deployer key decides what code goes there. Once both exist, the key has no further power (code at `F` can never be replaced).
3. **Verify code hashes.** Integrators should check `F`'s runtime code hash on each chain against the published `ElysiumAccountFactory` / `CoreAccountFactory` hashes in [§1.3](#13-deployed-code-hashes) (the `CoreAccountFactory` hash includes its `coreAccountImplementation` immutable).

### 1.3 Deployed Code Hashes

`keccak256` of the runtime code at each address (`cast keccak $(cast code <address> --rpc-url <rpc>)`; Elysium also serves `cast codehash`). Mainnet: not yet deployed.

| Contract | Chain | Address | Runtime code hash |
|---|---|---|---|
| `ElysiumAccountFactory` | Elysium Testnet (`99801`) | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` | `0x135cadec4c4b203bc3c949317aefa536fb11cbe81495bc45a1102293628fa0fc` |
| `CoreAccountFactory` | HyperEVM Testnet (`998`) | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` | `0x1badc63d9140cb60fef7a286eddaccbc47cb02cb9f1415c95e291179fe9c8de0` |
| `CoreAccount` implementation | HyperEVM Testnet (`998`) | `0xE2D3138f9fe9Ac023F9037ec5BAf5476597a7F85` | `0x8fc58baba350c11d0fc4a0397d183b7719b2149182b94f0fda2e032670265dfc` |

Built from this repository at `0980338` with solc `0.8.28`, `evm_version = "cancun"`, optimizer `200` runs and `bytecode_hash = "none"` (no metadata hash in the runtime code). The `CoreAccountFactory` was deployed with `coreAccountImplementation = 0xE2D3138f9fe9Ac023F9037ec5BAf5476597a7F85`.

---

## 2. Authorization Model & Operational Modes

`CoreAccount` uses an **Elysium-sovereign two-tier authorization model**:

1. **`linkedElysium` (via Arbitrum `Bridge` + `Outbox.l2ToL1Sender()`):**
   - Verified by checking `msg.sender == bridgeCfg.bridge`, `outbox = IBridge(bridge).activeOutbox()`, and `IOutbox(outbox).l2ToL1Sender() == elysiumAccount`.
   - **Always has unconditional authority over every function**, including custodial CoreWriter actions, bridging/sweeps, arbitrary calls, config updates, agent rotation, and sovereign ownership override (`transferOwnership` / `renounceOwnership`).
   - Can never be locked out by `owner`.
2. **`owner` (OpenZeppelin `Ownable2StepUpgradeable`, optional `address(0)`):**
   - Controlled by `(owner, ownerActionsEnabled)` with three distinct operational modes:

| Mode | Configuration | What `owner` Can Do | What `linkedElysium` Can Do |
|---|---|---|---|
| **Guarded Launch** | `owner != address(0)`, `ownerActionsEnabled == true` | Full access (all CoreWriter actions, all bridging including deposit wallets, `execute*`, `updateShardParent`, `setOwnerActionsEnabled`, `rotate*`, 2-step `transferOwnership`, `renounceOwnership`) | Everything, plus immediate 1-step `transferOwnership` / `renounceOwnership` |
| **Non-Custodial Ops** | `owner != address(0)`, `ownerActionsEnabled == false` | **Only** non-ruggable ops: agent rotation (`rotate*`, `syncRotationToElysium`), self-directed bridging (`bridgeToCore` for HYPE/USDC/direct HIP-1 only, `bridgeFromCore`, `bridgeToElysium`) — always paying retryable fees from `msg.value` and never touching Kinetiq deposit wallets — plus 2-step `transferOwnership` / `renounceOwnership`. Cannot send funds outside `{linkedElysium, address(this)}`, call CoreWriter, call `execute*`, change `parentX`, add arbitrary API wallets, or re-enable `ownerActionsEnabled`. | Everything, plus immediate 1-step `transferOwnership` / `renounceOwnership` |
| **100% Elysium-Only** | `owner == address(0)` | Nothing — no HyperEVM EOA/Safe can call any state-changing function, including `rotate*` or bridging. | Everything (including appointing a new `owner` later via `transferOwnership`, which starts with `ownerActionsEnabled == false`). **Required before `renounceOwnership()`:** ensure the linked Elysium contract exposes a path to dispatch `rotateAndSync` (and `syncRotationToElysium`) via `_sendToCoreAccount`, because HyperCore agent approvals expire and require periodic rotation (§4.2). |

### Ownership Invariants
- **`owner() == address(0) ==> !ownerActionsEnabled`** is enforced everywhere (`initialize`, `setOwnerActionsEnabled`, `renounceOwnership`, and `linkedElysium`'s `transferOwnership(address(0))`). Renouncing ownership always clears `ownerActionsEnabled` so any later owner appointment by `linkedElysium` starts in non-custodial mode unless `linkedElysium` explicitly calls `setOwnerActionsEnabled(true)`.
- **2-step for `owner`, immediate 1-step for `linkedElysium`:**
  - `owner` calling `transferOwnership(newOwner)` stages `pendingOwner` (`address(0)` cancels `pendingOwner` without renouncing or changing `ownerActionsEnabled`).
  - `linkedElysium` calling `transferOwnership(newOwner)` immediately calls `_transferOwnership(newOwner)`, atomically evicting any compromised `owner` and wiping any staged `pendingOwner`.
  - Either `owner` or `linkedElysium` can call `renounceOwnership()` to immediately drop to `owner == address(0)` + `ownerActionsEnabled == false` + `pendingOwner == address(0)`.

---

## 3. Complete Function Permissions Matrix

| Function | `linkedElysium` (Outbox) | `owner` (`ownerActionsEnabled == true`) | `owner` (`ownerActionsEnabled == false`) | Stranger / `owner == 0` |
|---|:---:|:---:|:---:|:---:|
| `initialize` | One-time (`initializer`) | One-time (`initializer`) | One-time (`initializer`) | One-time (`initializer`) |
| `rotateAndSync` | Yes (balance or `msg.value`) | Yes (balance or `msg.value`) | Yes (`msg.value >= fee`) | Reverts `Unauthorized` |
| `syncRotationToElysium` | Yes (balance or `msg.value`) | Yes (balance or `msg.value`) | Yes (`msg.value >= fee`) | Reverts `Unauthorized` |
| `transferOwnership(newOwner)` | Immediate 1-step override | 2-step (sets `pendingOwner`) | 2-step (sets `pendingOwner`) | Reverts `OwnableUnauthorizedAccount` |
| `acceptOwnership()` | — | — | — | Only `pendingOwner` |
| `renounceOwnership()` | Immediate revoke + disables `ownerActionsEnabled` | Immediate revoke + disables `ownerActionsEnabled` | Immediate revoke | Reverts `OwnableUnauthorizedAccount` |
| `updateShardParent` | Yes | Yes | Reverts `Unauthorized` | Reverts `Unauthorized` |
| `setOwnerActionsEnabled` | Yes | Yes (one-way if setting `false`) | Reverts `Unauthorized` | Reverts `Unauthorized` |
| `execute` / `executeBatch` | Yes | Yes | Reverts `Unauthorized` | Reverts `Unauthorized` |
| `bridgeToCore` | Yes (all 4 asset shapes; `uint256.max` sweeps) | Yes (all 4 asset shapes; `uint256.max` sweeps) | Yes (HYPE/USDC/direct HIP-1 only; blocks deposit wallets) | Reverts `Unauthorized` |
| `bridgeFromCore` | Yes (linked tokens only) | Yes (linked tokens only) | Yes (linked tokens only; credits `address(this)`) | Reverts `Unauthorized` |
| `bridgeToElysium` | Yes (HYPE via `address(0)` or ERC-20; balance or `msg.value`; `uint256.max` sweeps) | Yes (HYPE via `address(0)` or ERC-20; balance or `msg.value`; `uint256.max` sweeps) | Yes (`msg.value >= fee`; credits `linkedElysium`) | Reverts `Unauthorized` |

---

## 4. Functional Specifications

### 4.1 Initialization & Configuration
- **`initialize(address elysiumAccount_, InitConfig calldata cfg_)`** (payable): Network constants come from `HyperCoreBridge.configForChain()` (HyperEVM Mainnet `999` / Testnet `998`), read from code on every use rather than copied into storage: the account has no upgrade path, so they are as fixed as the implementation.
- **Init checks:**
  - Reverts `ZeroAddress()` if `elysiumAccount_ == address(0)`.
  - Validates `(parentX, parentYOdd)` lies on secp256k1 by running `agentFor(1)`.
- **`updateShardParent(uint32 newEpoch, bytes32 newParentX, bool newParentYOdd)`** (`onlyAuthorized`): Strictly requires `newEpoch > epoch` (`EpochNotMonotonic`), validates on-curve derivation via `agentFor(...)`, and updates `(epoch, parentX, parentYOdd)`. Does **not** overwrite `lastAgent` / `lastAgentEpoch` so pending syncs still ship the actually-approved agent triple.
- **`setOwnerActionsEnabled(bool enabled)`** (`onlyAuthorized`): Updates `ownerActionsEnabled` (normalized to `false` if `owner() == address(0)`). Once `owner` sets it to `false`, `owner` can no longer re-enable it.

### 4.2 Enclave Agent Rotation & Elysium Sync
- **Always synced:** `rotateAndSync` approves the agent and sends the sync retryable in one call; `syncRotationToElysium` only re-sends the latest approval (a failed or expired retryable). There is no approve-only entrypoint: with 3 name slots, the third unsynced rotation would replace the slot of the agent Elysium still links to, and the enclave would sign for a deregistered agent.
- **Onchain derivation:** Uses [AgentDerivation.deriveAgent](../src/libraries/hyperevm/AgentDerivation.sol) (`~3.8k` gas single `ecrecover`) over `(parentX, parentYOdd, elysiumChainId, shard, elysiumAccount, address(this), r, model)`.
- **Fail-fast activation check:** Reverts `CoreAccountNotActivated()` if `L1Read.coreUserExists(address(this))` is `false` (otherwise HyperCore silently drops `addApiWallet`). Note: HyperCore roles are exclusive (`User | Agent | Vault | SubAccount | Missing`), so an address that was approved as another account's API wallet before activation can never become a HyperCore `User` — activate the predicted address **before** deploying (§6) and verify `userRole(address(this))` offchain if this check reverts.
- **Agent approval expiry & mandatory periodic rotation:** HyperCore API-wallet approvals have a finite validity period (up to ~180 days from approval; remaining shelf life observed as short as ~60 days) and are silently removed on expiry (or if the account's HyperCore balance drops to zero). Expiry is invisible from Elysium and cannot be read via `L1Read` / `EL1Read`: the enclave keeps signing intents with the linked agent until HyperCore rejects every action. Monitor `extraAgents` (`validUntil`) offchain and call `rotateAndSync` on a regular schedule well ahead of expiry (e.g. every 30 days) rather than waiting for signing failures. Nothing triggers rotation automatically: in 100% Elysium-only mode (`owner == address(0)`), the linked Elysium contract **must** retain a way to dispatch `rotateAndSync` (and `syncRotationToElysium`) through `_sendToCoreAccount`.
- **Unpredictable jump & dust check:**
  - Draws entropy from `keccak256(blockhash(block.number - 1), address(this), baseR)` with `JUMP_RANGE = 1 << 16` (`65,536`), yielding `r = baseR + jump >= 1` so `EL1Write.advanceHighestR` never collides with `0`.
  - Reverts `CandidateDusted(agent)` if `L1Read.coreUserExists(agent) == true` (an attacker dusted the drawn address into a HyperCore user, which can never become an agent); retrying in the next block draws a fresh candidate. A `uint32` overflow of `r` reverts via checked arithmetic.
- **Shard:** `AgentDerivation.shardFor(address(this))` (`0..31`), computed on use rather than stored.
- **Strict round-robin naming:** Cycles 3 non-empty API-wallet names (`"cw-a"`, `"cw-b"`, `"cw-c"`) via `rotationCount % 3`, replacing the oldest slot while keeping the 2 previous agents alive for in-flight fills/verdicts (provided those prior approvals have not expired or been deregistered).
- **Approved-triple snapshot (`lastAgent`, `lastAgentEpoch`, `highestR`):**
  - `rotateAndSync` and `syncRotationToElysium` send `Inbox.unsafeCreateRetryableTicket` (no L1→L2 recipient aliasing, critical for same-address contracts) calling `elysiumAccount.onAgentRotated(lastAgentEpoch, highestR, lastAgent)`.
  - Always requires `gasLimit > 0 && maxFeePerGas > 0` (`InvalidRetryableParams`). Authorized callers (`linkedElysium` or custodial `owner`) may draw retryable fees from contract HYPE balance; non-custodial `owner` must cover fees via `msg.value` (`InsufficientHypeBalance`).

### 4.3 HyperCore `CoreWriter` Actions
Every CoreWriter action is sent through `execute` (§4.4) with `target == CORE_WRITER`:

```solidity
bytes memory data = abi.encodeCall(
    ICoreWriter.sendRawAction,
    (L1Write.encodeAction(L1Write.ACTION_SPOT_SEND, abi.encode(destination, token, coreWei)))
);
account.execute(L1Write.CORE_WRITER, 0, data); // from Elysium: _sendToCoreAccount(abi.encodeCall(ICoreAccount.execute, (...)), 0)
```

This covers `vaultTransfer` (`2`; HyperCore itself rejects withdrawals while the vault is locked, asynchronously), the master-only actions `spotSend` (`6`), `sendAsset` (`13`), `approveBuilderFee` (`12`), and `finalizeEvmContract` (`8`), and manual API-wallet approvals (`addApiWallet`, `9`). No action is blocked, because `execute` callers are already fully trusted: a manual approval under an empty name replaces the account's default API wallet, and one under `"cw-a"`/`"cw-b"`/`"cw-c"` replaces a rotation slot, so use other names for manual keys. Agent-signable trading actions (orders, cancels, `usdClassTransfer`, `setAbstraction`, `borrowLend`, `outcomeOperation`) are better sent with `EL1Write` API agents on Elysium.

### 4.4 Arbitrary EVM Calls
- **`execute(target, value, data)`** and **`executeBatch(Call[] calldata calls)`** (`onlyAuthorized`, `nonReentrant`, `payable`):
  - No target restrictions: callers are fully trusted, and a self-call runs with `msg.sender == address(this)`, which is never authorized.
  - Bubbles target revert data wrapped in `CallFailed(index, reason)`.

### 4.5 Bridging (`HyperCoreBridge`)
Backed by [HyperCoreBridge.sol](../src/libraries/hyperevm/HyperCoreBridge.sol). Every bridge entrypoint on `CoreAccount` is **strictly self-directed** — funds only ever move between `{linkedElysium, address(this) on HyperEVM, address(this) on HyperCore}` — and supports **`type(uint256).max`** to sweep the entire available balance:

- **HyperEVM → HyperCore (`bridgeToCore(token, coreToken, evmAmount, destinationDex)`):** Always credits `address(this)` on HyperCore. Passing `evmAmount == type(uint256).max` bridges the full balance (ERC-20, or native HYPE including any `msg.value`), flooring sub-Core-wei dust. Handles all 4 HyperCore asset shapes:
  1. **Native HYPE (`token == address(0)`, `coreToken == cfg.hypeCoreToken`):** Sends `1e10`-aligned native HYPE to `0x2222...2222` (`SPOT_DEX` only).
  2. **Circle USDC (`coreToken == 0`, `token == cfg.usdc`):** Enforces strict bijective binding (`token == cfg.usdc && coreToken == 0`), approves `circleDepositWallet`, and calls `deposit` to `destinationDex`.
  3. **Direct HIP-1 ERC-20 (`L1Read.tokenEvmLink(coreToken).evmContract == token`):** Validates `evmExtraWeiDecimals` alignment + `uint64` max (flooring dust when `evmAmount == type(uint256).max`) and transfers to `systemAddress(coreToken)` (`0x20 || uint152(coreToken)`), `SPOT_DEX` only.
  4. **Kinetiq `HyperCoreDepositWallet` (`evmContract != token`):** **Requires full authority (`onlyAuthorized`)** — reverts `DepositWalletNotAllowed` for non-custodial `owner` to prevent fake-ticker token robbery (see §7). Verifies `cfg.depositFactory.walletFor(token, coreToken, getHyperCoreDeployer()) == evmContract`, `wallet.underlying() == token`, and `wallet.tickerIndex() == coreToken`, then calls `deposit`.
- **HyperCore → HyperEVM (`bridgeFromCore(coreToken, coreWei, sourceDex)`):** Verifies `L1Read.tokenEvmLink(uint32(coreToken)).evmContract != address(0)` for non-HYPE, non-USDC tokens (preventing permanent burns to dead `0x2000...` addresses), then calls `L1Write.sendSpot` (`sourceDex == SPOT_DEX`) or `L1Write.sendAsset` (perp DEX) targeting `systemAddress(coreToken, cfg.hypeCoreToken)` to credit `address(this)` on HyperEVM. *(Note: non-custodial `owner` cannot steal funds via `bridgeFromCore`, but pulling margin from a perp DEX can affect leveraged positions; if you do not trust `owner` for margin ops, renounce ownership to 100% Elysium-only mode. Requires small HYPE spot balance on HyperCore for non-HYPE withdrawals.)*
- **HyperEVM → Elysium (`bridgeToElysium(token, refundTo, amount, maxSubmissionCost, gasLimit, maxFeePerGas)`):**
  - Always targets `$.elysiumAccount` as the L2 recipient and requires `gasLimit > 0 && maxFeePerGas > 0` (`InvalidRetryableParams`).
  - Pass `token == address(0)` for native HYPE (unused `refundTo`, pass `address(0)`) or an ERC-20 address (`refundTo` must be an EOA with `code.length == 0`).
  - Passing `amount == type(uint256).max` bridges all HYPE minus the retryable fee (`token == address(0)`) or the entire ERC-20 balance (`token != address(0)`).
  - **Retryable fee rule:** `onlyAuthorized` may draw retryable fees from contract HYPE balance; non-custodial `owner` **must** pay `msg.value >= fee` so `refundTo` can never siphon contract HYPE.
- **Paying fees (`payable`):** `rotateAndSync`, `syncRotationToElysium`, and `bridgeToElysium` take `msg.value` for retryable fees, including from the linked Elysium contract's Outbox calls (`sendTxToL1{value: fee}`). Authorized callers may instead let the contract's own HYPE cover any shortfall (`InsufficientHypeBalance` if it cannot). There is no reserved balance: a `type(uint256).max` sweep takes everything, so keep HYPE in the account (plain transfers hit `receive()`) or attach `msg.value` to later fee-paying calls.
  - Native HYPE (`address(0)`) uses `Inbox.unsafeCreateRetryableTicket` (no recipient/refund aliasing for same-address contracts); ERC-20s use `L1GatewayRouter.outboundTransferCustomRefund` (skipping approval on `l1ReverseGateway` where mirror tokens burn via `bridgeBurn`).

### 4.6 Views & Diagnostics
- `elysiumAccount()` (the HyperCore account is `address(this)`).
- `accountState()` → the stored state: `(elysiumAccount, ownerActionsEnabled, epoch, shard, parentX, parentYOdd, model, highestR, rotationCount, lastAgent, lastAgentEpoch)`. HyperCore state and balances are not included; read them with `L1Read` or RPC.
- `agentFor(uint32 r)` → derived enclave agent address for current `(epoch, shard, parentX, parentYOdd, model)`.

---

## 5. Verified Network Constants (`HyperCoreBridge.configForChain()`)

| Constant | HyperEVM Mainnet (`999`) | HyperEVM Testnet (`998`) |
|---|---|---|
| `elysiumChainId` | `99901` | `99801` |
| `hypeCoreToken` | `150` | `1105` |
| `bridge` | `0x503D572157113fAaaD4DbeD2647Bb10b949216B6` | `0x36dAbc3CEE2E1084B7d04c8015Ef68Cac78f4f37` |
| `inbox` | `0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff` | `0x11178Df40CBf87a4343f4B3F8B09B366ceFA8Ec0` |
| `l1GatewayRouter` | `0x5D24f760DD7664b4214bDD4B04a3f62B9edd68c0` | `0x1aAE2caD8B0249905492087EF230FcCEa3707C45` |
| `l1ReverseGateway` | `0x9a8560FAcBb4B0967B719a70Da2b003112C433aE` | `0x08922Faa84aC2a54aa3cFD3725b03ca256F52Da2` |
| `usdc` | `0xb88339CB7199b77E23DB6E890353E22632Ba630f` | `0x2B3370eE501B4a559b57D449569354196457D8Ab` |
| `circleDepositWallet` | `0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24` | `0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206` |
| `depositFactory` | `0x9aD2639eB48FD7dd0f6F310F04aF5A9f7937cf6c` | `0x3eE2213b911014BF4A38d469205A1D9ea6B4a0f6` |

---

## 6. Deploying a CoreAccount

Canonical factory addresses (`ElysiumAccountFactory` on Elysium and `CoreAccountFactory` on HyperEVM share the exact same address `F`):

| Network | Elysium Chain ID | HyperEVM Chain ID | Factory Pair (`F`) | `CoreAccount` Implementation (HyperEVM) |
|---|---|---|---|---|
| **Testnet** | `99801` | `998` | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` | `0xE2D3138f9fe9Ac023F9037ec5BAf5476597a7F85` |
| **Mainnet** | `99901` | `999` | Pending | Pending |

A complete compiling example contract and multi-step Foundry script live in:
- [examples/CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol) — minimal `ElysiumCoreLinked` + `IEL1WriteVerdictReceiver` protocol supporting both factory paths.
- [examples/DeployCoreAccount.s.sol](../examples/DeployCoreAccount.s.sol) — `forge script` entrypoints for both paths (defaults `FACTORY` to testnet `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7`).

### Common Environment Setup

```bash
export ELYSIUM_RPC=https://testnet-rpc.elysium.kinetiq.xyz
export HYPEREVM_RPC=https://rpc.hyperliquid-testnet.xyz/evm
export FACTORY=0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7
export PRIVATE_KEY=0x...                                  # or omit and pass --keystore/--account + DEPLOYER=0x...
export OWNER=0x...                                        # admin EOA/Safe (defaults to deployer)
export USER_SALT=$(cast keccak "my-protocol-v1")          # unique per deployment
export CORE_EPOCH=0                                       # active enclave key epoch
export OWNER_ACTIONS_ENABLED=false                        # true for guarded launch, false for non-custodial ops
```

> **Foundry `--skip-simulation` on Elysium (`0x3335`):** Elysium Nitro precompiles such as `0x3335` (`EL1WriteRegistry`) store `0xfe` sentinel bytecode onchain, so Foundry's local REVM fork cannot simulate `0x3335.setLink`. `DeployCoreAccount.s.sol` mocks `0x3335` during local script collection, and passing `--skip-simulation --broadcast` sends the real transaction to Elysium where the node estimates and executes `0x3335` natively. (HyperEVM `CoreAccount` deployments do not call custom Nitro precompiles and simulate normally.)

> **Shard parent key (`SHARD_PARENT_X`, `SHARD_PARENT_Y_ODD`):** `CoreAccount` derives agents from the enclave shard assigned to its own HyperEVM address (`shard = AgentDerivation.shardFor(coreAccount)` in `0..31`). Predict the `CoreAccount` address first (Step 1 below), read the shard index, then set `SHARD_PARENT_X` (32-byte x-coordinate) and `SHARD_PARENT_Y_ODD` (`true` for `0x03`, `false` for `0x02`) for that shard before deploying on HyperEVM. `CoreAccount.initialize` validates the point on secp256k1 via `agentFor(1)`.

---

### Path 1 — Same-Address Deployment (`A` on Elysium == `A` on HyperEVM)

Use this path for **new** Elysium contracts (plain contracts with constructors/`immutable`s, UUPS `ERC1967Proxy`s, or Diamonds). Both factories use `keccak256(abi.encode(deployer, userSalt))`, so deploying with the same `deployer` key and `USER_SALT` lands both contracts at the **exact same address `A`**.

> **Constructor gotcha (`CREATE3`):** Inside a constructor run by `ElysiumAccountFactory.deployElysium`, `msg.sender` is Solady's `CREATE3` stub — **not** your deployer EOA. Always pass `owner`/`admin` explicitly as constructor arguments (see [CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol)).

1. **Predict `A` and its enclave shard** (identical on both chains):
   ```bash
   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "predictSameAddress()" \
     --rpc-url "$ELYSIUM_RPC"
   ```
   Set `SHARD_PARENT_X` and `SHARD_PARENT_Y_ODD` for the printed shard index (`0..31`).

2. **Activate `A` on HyperCore BEFORE deploying (mandatory anti-squat step):**
   - HyperCore gives every address one exclusive role (`User | Agent | Vault | SubAccount | Missing`), and `approveAgent` is signed by the master alone. If `A` is published on-chain while still `Missing`, an outsider can approve `A` as an API wallet of their own HyperCore account — permanently preventing `A` from becoming a HyperCore `User` (even if later funded) and making the fixed-address pair unable to rotate or trade.
   - Before broadcasting any deployment transaction that reveals `A`, send at least the one-time activation fee (1 quote token, e.g. 1 USDC; see [Hyperliquid: activation gas fee](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/activation-gas-fee)) from an already activated HyperCore account to `A` on HyperCore, and confirm `userRole(A) == "user"` (an activated `User` can never be approved as an agent). Bridging HYPE from HyperEVM (`bridgeToCore`) is not documented to activate the sending contract's Core account, so do not rely on it.
   - If an already-published `A` was squatted as another account's agent, do not send funds to `A` on HyperCore — pick a fresh `USER_SALT`, predict the new `A`, and activate it before deploying.

3. **Deploy your Elysium contract at `A`** via `ElysiumAccountFactory.deployElysium(userSalt, creationCode)`:
   - Inside its `constructor` (or proxy `initData`), call `_initCoreLink(epoch, address(this), F)`, which verifies `ElysiumAccountFactory(F).elysiumDeployment(address(this))` and calls `EL1Write.setLink(epoch, 0, address(this))`.
   ```bash
   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "deploySameAddressElysium()" \
     --rpc-url "$ELYSIUM_RPC" --skip-simulation --broadcast
   ```

4. **Deploy the companion 45-byte EIP-1167 `CoreAccount` at the exact same address `A` on HyperEVM:**
   - **Direct path (immediate, recommended):** call `CoreAccountFactory(F).deployCoreAccount(userSalt, cfg)` from the same `deployer` EOA:
     ```bash
     export SHARD_PARENT_X=0x...
     export SHARD_PARENT_Y_ODD=false

     forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
       --sig "deploySameAddressHyperEvm()" \
       --rpc-url "$HYPEREVM_RPC" --broadcast
     ```
   - **Outbox-authenticated alternative (no HyperEVM deployer key required):** instead of `_initCoreLink` + `deployCoreAccount`, call `_deployCoreAccountAtSameAddress(F, cfg, initialHype)` on Elysium, which dispatches `ICoreAccountFactory.deployFromElysium(deployer, userSalt, cfg)` via `ArbSys.sendTxToL1(F, ...)`. Once the Arbitrum Outbox finalizes on HyperEVM, anyone can execute the withdrawal to deploy `CoreAccount` at `A`.

---

### Path 2 — Separate-Address Deployment (Existing Elysium Contract)

Use this path when your Elysium contract (`ELYSIUM_ACCOUNT`) is **already deployed** outside `ElysiumAccountFactory.deployElysium`. `CoreAccountFactory.deployDirectForExistingElysium` uses a domain-separated, caller-bound salt (`keccak256(abi.encode(DOMAIN, msg.sender, elysiumAccount, userSalt))`) so it cannot collide with same-address pairs or be front-run.

1. **Set `ELYSIUM_ACCOUNT`** (or deploy a standalone example on Elysium first):
   ```bash
   # Optional: deploy a standalone CoreLinkedProtocol to test Path 2
   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "deployExistingElysium()" \
     --rpc-url "$ELYSIUM_RPC" --broadcast

   export ELYSIUM_ACCOUNT=0x...
   ```

2. **Predict the separate-address `CoreAccount` and its enclave shard:**
   ```bash
   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "predictForExisting()" \
     --rpc-url "$HYPEREVM_RPC"
   ```
   Set `SHARD_PARENT_X` and `SHARD_PARENT_Y_ODD` for the printed shard index (`0..31`).

3. **Activate the predicted `CoreAccount` address on HyperCore BEFORE deploying:**
   Send at least 1 quote token (e.g. 1 USDC) from an activated HyperCore account to the predicted `CoreAccount` address and confirm `userRole == "user"` before broadcasting Step 4, so an outsider watching `CoreAccountDeployed` cannot squat the address as an API wallet (same anti-squat rule as Path 1 Step 2).

4. **Deploy the `CoreAccount` on HyperEVM** via `CoreAccountFactory(F).deployDirectForExistingElysium(elysiumAccount, userSalt, cfg)`:
   ```bash
   export SHARD_PARENT_X=0x...
   export SHARD_PARENT_Y_ODD=false

   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "deployForExistingHyperEvm()" \
     --rpc-url "$HYPEREVM_RPC" --broadcast
   ```

5. **Link your Elysium contract to the deployed `CoreAccount`** (`_initCoreLink(epoch, coreAccount, address(0))` — passing `address(0)` as `accountFactory` skips the `ElysiumAccountFactory` check):
   ```bash
   export CORE_ACCOUNT=0x...   # printed in Step 4

   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "linkExistingElysium()" \
     --rpc-url "$ELYSIUM_RPC" --skip-simulation --broadcast
   ```

---

### Post-Deployment Checklist (Both Paths)

1. **Verify both sides onchain:**
   - HyperEVM: `cast code "$CORE_ACCOUNT" --rpc-url "$HYPEREVM_RPC"` returns 45 bytes (`0x363d3d373d3d3d363d73<impl>5af43d82803e903d91602b57fd5bf3`), and `CoreAccount.elysiumAccount()` equals your Elysium contract address.
   - Elysium: `EL1Write.linkOf(elysiumAccount)` returns `(epoch, 0, coreAccount)`.
2. **Confirm HyperCore activation (`userRole == "user"`):** Verify `L1Read.coreUserExists(CORE_ACCOUNT)` is `true` and `userRole(CORE_ACCOUNT)` is `"user"` (from the pre-deploy activation step above). `rotateAndSync` reverts `CoreAccountNotActivated()` while `coreUserExists` is `false`. Do not bridge HyperCore funds to `CORE_ACCOUNT` if its role is `Agent`.
3. **Initial agent approval & sync:** Call `rotateAndSync{value: retryableFee}(maxSubmissionCost, gasLimit, maxFeePerGas)` on HyperEVM. `CoreWriter` approves agent `a1` (`"cw-a"`) on HyperCore (~350 ms), then the retryable calls `elysiumAccount.onAgentRotated(epoch, r1, a1)` on Elysium (~1–2 min), recording `a1` in `knownAgents` and advancing `EL1Write` to `(epoch, r1, coreAccount)`.
4. **Operate, rotate periodically, and lock down:** Elysium emits `EL1Write` intents directly; `CoreAccount` handles master-only CoreWriter actions, bridging, and periodic agent rotations. **Schedule recurring `rotateAndSync` calls well ahead of HyperCore's agent approval expiry** (watch `extraAgents.validUntil` offchain; e.g. rotate every 30 days) — expired agents fail silently from Elysium's view. When ready to lock down, call `setOwnerActionsEnabled(false)` (non-custodial ops) or `renounceOwnership()` (100% Elysium-only — only after confirming your Elysium contract can dispatch `rotateAndSync` and `syncRotationToElysium` via `_sendToCoreAccount`).

---

## 7. Security Advisory: Deposit-Wallet Multi-Mapping & Fake-Ticker Risk

> **Critical for any integrator bridging ERC-20s to HyperCore via `HyperCoreDepositWallet` (e.g., `bridgeToCore` or `HyperCoreBridge.bridgeTokenToCore`).**

### Root Cause
HyperCore's `finalizeEvmContract` requires consent from the **linked `evmContract`**, not from the underlying ERC-20 when an intermediate deposit wallet sits in between. Because Kinetiq's `HyperCoreDepositFactory.createWallet(underlying, tickerIndex, hyperCoreDeployer)` is **permissionless** and salts by `(underlying, tickerIndex, hyperCoreDeployer)`, **multiple genuine deposit wallets can be deployed for the exact same HyperEVM ERC-20** under different `coreToken` indices.

### Attack Scenario (Token Theft via Arbitrary `coreToken`)
1. A protocol holds a real HyperEVM ERC-20 `T` (e.g., an unregistered or bridged ERC-20) and exposes a HyperEVM → HyperCore bridge/sweep accepting `(token, coreToken)` from an untrusted or semi-trusted caller.
2. An attacker deploys their own worthless HIP-1 spot token `X` on HyperCore, calls `HyperCoreDepositFactory.createWallet(T, X, attacker)`, and calls `finalizeEvmContract` to link HyperCore token `X` to that **genuine** Kinetiq deposit wallet.
3. The wallet passes **every onchain authenticity check**:
   - `L1Read.tokenEvmLink(X) == wallet`
   - `HyperCoreDepositFactory.walletFor(T, X, attacker) == wallet`
   - `wallet.underlying() == T` and `wallet.tickerIndex() == X`
4. If the protocol bridges `(T, X)` into `wallet`, its real `T` ERC-20 is escrowed in `wallet` in exchange for worthless Core token `X` — and the attacker (who owns/controls `X`'s supply on HyperCore) withdraws the protocol's real `T` back out of `wallet` on HyperEVM.

### Why `HyperCoreBridge` Alone Cannot Prevent This Onchain
- **Native HYPE (`address(0)`), Circle USDC (`coreToken == 0`), and Direct HIP-1 ERC-20s (`info.evmContract == token`) are NOT vulnerable:** HYPE and Circle USDC are hardcoded bijections, and direct HIP-1 links require deployer consent on the ERC-20 itself.
- **For `HyperCoreDepositWallet` tokens (`info.evmContract != token`):** HyperEVM onchain checks can prove a deposit wallet is **authentic Kinetiq bytecode**, but **cannot** prove that `coreToken` is the *canonical* HyperCore ticker for `token` (because there is no onchain injection between `underlying` and `coreToken`).

### Required Mitigations for Integrators
1. **Never accept untrusted caller-supplied `coreToken` IDs** when bridging deposit-wallet tokens (this is why `CoreAccount.bridgeToCore` blocks the deposit-wallet branch for non-custodial `owner`, restricting deposit-wallet bridging strictly to `onlyAuthorized`).
2. **Pin canonical `(erc20, coreToken)` pairs** — either via a curated/allowlisted mapping on HyperEVM, or by resolving `coreToken` on Elysium through the curator-verified [CoreTokenRegistry](./CORE_TOKEN_REGISTRY.md) before dispatching `bridgeToCore` via `ArbSys`.
3. **If you run a `CoreTokenRegistry` curator keeper**, never blindly register every `WalletDeployed` event from `HyperCoreDepositFactory`; verify canonicality/issuer consent before submitting (see [CORE_TOKEN_REGISTRY.md](./CORE_TOKEN_REGISTRY.md#1-deposit-wallet-tokens-curator-verified-event-indexing-on-hyperevm)).

