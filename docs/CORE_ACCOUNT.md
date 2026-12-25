# `CoreAccount` Guide

`CoreAccount` ([src/contracts/hyperevm/CoreAccount.sol](../src/contracts/hyperevm/CoreAccount.sol)) is the canonical HyperEVM companion contract paired with an Elysium protocol contract using `EL1Write` ([ElysiumCoreLinked.sol](../src/contracts/ElysiumCoreLinked.sol)).

## How It Works

Your Elysium contract uses `EL1Write` to place orders and manage margin on HyperCore through an enclave-derived API agent, while its paired `CoreAccount` on HyperEVM handles the operations that only the HyperEVM account itself can perform:

- **Approving and rotating the enclave API agent** on HyperCore, then syncing the new agent back to Elysium via an Arbitrum retryable ticket.
- **Bridging funds** between Elysium, HyperEVM, and HyperCore (`bridgeToCore`, `bridgeFromCore`, `bridgeToElysium`).
- **Running master-only `CoreWriter` actions** (such as `spotSend`, `sendAsset`, `vaultTransfer`, `approveBuilderFee`) and arbitrary HyperEVM calls (`execute` / `executeBatch`).

Your Elysium contract is **always sovereign** over its `CoreAccount`: calls arriving through the Arbitrum Outbox from `linkedElysium` have unconditional authority and can never be locked out by an optional HyperEVM `owner`.

---

## 1. Architecture & Deployment Model

- **Two factories, one address (`F`):** Same-address deployments use a pair of factories deployed at the **exact same address `F`** on both chains, each running chain-specific code:
  - [ElysiumAccountFactory](../src/contracts/ElysiumAccountFactory.sol) (Elysium): `deployElysium(userSalt, creationCode)` deploys any Elysium contract and records it in `elysiumDeployment`.
  - [CoreAccountFactory](../src/contracts/hyperevm/CoreAccountFactory.sol) (HyperEVM): deploys immutable `CoreAccount` proxies only (`deployFromElysium`, `deployCoreAccount`, `deployDirectForExistingElysium`). Because it cannot deploy arbitrary bytecode, every address it creates runs the canonical `coreAccountImplementation`.
- **Immutable minimal proxy:** `CoreAccountFactory` deploys a 45-byte EIP-1167 minimal proxy via Solady `CREATE3` and calls `initialize` atomically in the same transaction. The implementation is hardcoded in the proxy bytecode and `CoreAccount` has **no upgrade path**, so the HyperEVM side stays permanently immutable even if your Elysium contract is upgradeable.
- **Same-address cross-chain identity:** `CREATE3` derives a contract address solely from `(F, deployer, userSalt)` — independent of `creationCode`. Deploying any Elysium contract (plain contract with `constructor` / `immutable`s, UUPS proxy, or Diamond) via `ElysiumAccountFactory.deployElysium` and its companion via `CoreAccountFactory.deployCoreAccount` (or `deployFromElysium`) places both contracts at the **same address `A`** on Elysium and HyperEVM.
- **Already-deployed Elysium contracts:** If your Elysium contract already exists outside `ElysiumAccountFactory`, deploy a separate-address `CoreAccount` via `CoreAccountFactory.deployDirectForExistingElysium` and link it with `_initCoreLink(epoch, coreAccount, address(0))`.

### 1.1 Address Derivation

Both factories compute the same `CREATE3` salt and predicted address `A` from `(F, deployer, userSalt)`:

```solidity
salt = keccak256(abi.encode(deployer, userSalt));                          // caller-bound: no front-running
stub = keccak256(0xff ++ F ++ salt ++ CREATE3.PROXY_INITCODE_HASH)[12:];   // CREATE2 of Solady's stub
A    = keccak256(0xd6 ++ 0x94 ++ stub ++ 0x01)[12:];                       // stub's CREATE at nonce 1
```

Separate-address deployments (`deployDirectForExistingElysium`) use a domain-separated salt so they can never collide with same-address pairs.

### 1.2 Deploying the Factory Pair (Protocol Maintainers)

Most developers simply use the canonical factory address `F` in [§6](#6-deploying-a-coreaccount). If you are deploying a private factory pair on a custom network:

Because the two factories have different bytecode, plain `CREATE2` cannot place them at the same address `F`. Deploy both through a **caller-bound `CREATE3` deployer** (such as CreateX with a permissioned salt whose chain-ID flag byte is `0x00`) using the same deployer key and salt on both chains:

1. **Use a caller-bound salt** so nobody else can claim `F` on the other chain before you deploy there.
2. **Deploy both chains together.** Once bytecode exists at `F` on both chains, the deployer key has no further power.
3. **Verify runtime code hashes** against the published hashes in [§1.3](#13-deployed-code-hashes) (the `CoreAccountFactory` hash commits to its `coreAccountImplementation` immutable).

### 1.3 Deployed Code Hashes

`keccak256` of the runtime bytecode at each address (`cast keccak $(cast code <address> --rpc-url <rpc>)`; Elysium also supports `cast codehash`). Mainnet: not yet deployed.

| Contract | Chain | Address | Runtime code hash |
|---|---|---|---|
| `ElysiumAccountFactory` | Elysium Testnet (`99801`) | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` | `0x135cadec4c4b203bc3c949317aefa536fb11cbe81495bc45a1102293628fa0fc` |
| `CoreAccountFactory` | HyperEVM Testnet (`998`) | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` | `0x1badc63d9140cb60fef7a286eddaccbc47cb02cb9f1415c95e291179fe9c8de0` |
| `CoreAccount` implementation | HyperEVM Testnet (`998`) | `0xE2D3138f9fe9Ac023F9037ec5BAf5476597a7F85` | `0x8fc58baba350c11d0fc4a0397d183b7719b2149182b94f0fda2e032670265dfc` |

Built from this repository at `0980338` with solc `0.8.28`, `evm_version = "cancun"`, optimizer `200` runs, and `bytecode_hash = "none"`. `CoreAccountFactory` was deployed with `coreAccountImplementation = 0xE2D3138f9fe9Ac023F9037ec5BAf5476597a7F85`.

---

## 2. Authorization Model & Operational Modes

`CoreAccount` has two callers:

1. **`linkedElysium` (via Arbitrum `Bridge` + `Outbox`):** Verified onchain via `IBridge.activeOutbox()` and `IOutbox.l2ToL1Sender() == elysiumAccount`. Always has unconditional authority over every function — including bridging, `CoreWriter`, `execute`, agent rotation, and overriding `owner`.
2. **`owner` (optional HyperEVM EOA / Safe, OpenZeppelin `Ownable2Step`):** Controlled by `(owner, ownerActionsEnabled)` across three progressive decentralization modes:

| Mode | Configuration | What `owner` Can Do | What `linkedElysium` Can Do |
|---|---|---|---|
| **Guarded Launch** | `owner != address(0)`, `ownerActionsEnabled == true` | Full access (all `CoreWriter` actions, all bridging including deposit wallets, `execute*`, `updateShardParent`, `setOwnerActionsEnabled`, `rotate*`, 2-step `transferOwnership`, `renounceOwnership`) | Everything, plus immediate 1-step `transferOwnership` / `renounceOwnership` |
| **Non-Custodial Ops** *(recommended steady state)* | `owner != address(0)`, `ownerActionsEnabled == false` | **Only** non-custodial ops: agent rotation (`rotate*`, `syncRotationToElysium`) and self-directed bridging (`bridgeToCore` for HYPE/USDC/direct HIP-1 only, `bridgeFromCore`, `bridgeToElysium`) — always paying retryable fees from `msg.value` and never touching Kinetiq deposit wallets — plus 2-step `transferOwnership` / `renounceOwnership`. Cannot send funds outside `{linkedElysium, address(this)}`, call `CoreWriter`, call `execute*`, change `parentX` (`updateShardParent`), or re-enable `ownerActionsEnabled`. | Everything, plus immediate 1-step `transferOwnership` / `renounceOwnership`. **Keep a migration path:** because `owner` cannot call `updateShardParent` in this mode, retain an Elysium-side governance/admin entrypoint dispatching `ICoreAccount.updateShardParent` via `_sendToCoreAccount` ([§4.1](#41-initialization--configuration)). |
| **100% Elysium-Only** | `owner == address(0)` | Nothing — no HyperEVM EOA/Safe can call any state-changing function. | Everything (including appointing a new `owner` later via `transferOwnership`, which starts in Non-Custodial Ops). **Required before `renounceOwnership()`:** ensure your Elysium contract exposes Outbox paths via `_sendToCoreAccount` for `rotateAndSync`, `syncRotationToElysium` ([§4.2](#42-enclave-agent-rotation--elysium-sync)), and `updateShardParent` ([§4.1](#41-initialization--configuration)). |

> **Outbox confirmation latency:** Calls from `linkedElysium` wait for Arbitrum L2→L1 Outbox confirmation (~10 HyperEVM blocks on testnet; ~1 day / `86,400` blocks on mainnet). Keeping a multisig in **Non-Custodial Ops** lets you rotate agents and sweep bridges immediately while keeping funds non-custodial.

### Ownership Rules

- **Zero owner always disables owner actions:** `owner() == address(0)` enforces `ownerActionsEnabled == false` everywhere. If `linkedElysium` later appoints a new `owner`, it always starts in **Non-Custodial Ops** until `linkedElysium` explicitly enables `ownerActionsEnabled`.
- **2-step for `owner`, immediate 1-step for `linkedElysium`:** `owner.transferOwnership(newOwner)` stages `pendingOwner` (`address(0)` cancels it). `linkedElysium.transferOwnership(newOwner)` takes effect immediately and clears any staged `pendingOwner`, allowing instant eviction of a compromised key. Either side can call `renounceOwnership()` to drop straight to `owner == address(0)` with `ownerActionsEnabled == false`.

---

## 3. Complete Function Permissions Matrix

| Function | `linkedElysium` (Outbox) | `owner` (`ownerActionsEnabled == true`) | `owner` (`ownerActionsEnabled == false`) | Stranger / `owner == 0` |
|---|:---:|:---:|:---:|:---:|
| `initialize` | One-time | One-time | One-time | One-time |
| `rotateAndSync` | Yes (balance or `msg.value`) | Yes (balance or `msg.value`) | Yes (`msg.value >= fee`) | Reverts |
| `syncRotationToElysium` | Yes (balance or `msg.value`) | Yes (balance or `msg.value`) | Yes (`msg.value >= fee`) | Reverts |
| `transferOwnership(newOwner)` | Immediate 1-step | 2-step (`pendingOwner`) | 2-step (`pendingOwner`) | Reverts |
| `acceptOwnership()` | — | — | — | Only `pendingOwner` |
| `renounceOwnership()` | Immediate revoke | Immediate revoke | Immediate revoke | Reverts |
| `updateShardParent` | Yes | Yes | Reverts | Reverts |
| `setOwnerActionsEnabled` | Yes | Yes (one-way to `false`) | Reverts | Reverts |
| `execute` / `executeBatch` | Yes | Yes | Reverts | Reverts |
| `bridgeToCore` | Yes (all 4 asset shapes; `uint256.max` sweeps) | Yes (all 4 asset shapes; `uint256.max` sweeps) | Yes (HYPE/USDC/direct HIP-1 only; blocks deposit wallets) | Reverts |
| `bridgeFromCore` | Yes (linked tokens only) | Yes (linked tokens only) | Yes (linked tokens only; credits `address(this)`) | Reverts |
| `bridgeToElysium` | Yes (HYPE or ERC-20; balance or `msg.value`; `uint256.max` sweeps) | Yes (HYPE or ERC-20; balance or `msg.value`; `uint256.max` sweeps) | Yes (`msg.value >= fee`; credits `linkedElysium`) | Reverts |

---

## 4. Functional Specifications

### 4.1 Initialization & Configuration

- **`initialize(address elysiumAccount_, InitConfig calldata cfg_)`** (payable): Reads network constants (`bridge`, `inbox`, `usdc`, etc.) from `HyperCoreBridge.configForChain()` for HyperEVM Mainnet (`999`) or Testnet (`998`). Rejects `elysiumAccount_ == address(0)` and validates that `(parentX, parentYOdd)` lies on secp256k1 by running `agentFor(1)`.
- **`updateShardParent(uint32 newEpoch, bytes32 newParentX, bool newParentYOdd)`** (`onlyAuthorized`): Used only during an enclave key-epoch migration (not routine). Requires `newEpoch > epoch`, validates the new key on secp256k1, and leaves `lastAgent` / `lastAgentEpoch` untouched so any in-flight retryable sync still ships the last actually-approved agent.
  - **Authorizing a migration once `ownerActionsEnabled == false`:** Enclave root-key migrations are rare, but once `ownerActionsEnabled` is disabled (or ownership is renounced), the HyperEVM `owner` can no longer call `updateShardParent` — **only `linkedElysium` via the Arbitrum Outbox can**. Before disabling `ownerActionsEnabled` on a non-upgradeable Elysium contract, expose a gated Elysium function that dispatches `ICoreAccount.updateShardParent` through `_sendToCoreAccount` (see [examples/CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol)):
    ```solidity
    function migrateShardParent(uint32 newEpoch, bytes32 newParentX, bool newParentYOdd) external onlyGovernance {
        _sendToCoreAccount(
            abi.encodeCall(ICoreAccount.updateShardParent, (newEpoch, newParentX, newParentYOdd)),
            0
        );
    }
    ```
    After the Outbox withdrawal executes on HyperEVM (~10 blocks on testnet; ~1 day on mainnet), call `CoreAccount.rotateAndSync(...)` (directly from the non-custodial `owner` on HyperEVM, or via a second `_sendToCoreAccount` dispatch in 100% Elysium-only mode) so HyperCore approves an agent derived under `newEpoch` and syncs `(newEpoch, newR, newAgent)` back to Elysium via `onAgentRotated`. (Note: `CoreAccount.executeBatch` cannot invoke `updateShardParent` on itself because self-calls are never authorized, so always dispatch `updateShardParent` directly to `CoreAccount`.)
- **`setOwnerActionsEnabled(bool enabled)`** (`onlyAuthorized`): Toggles custodial owner powers (forced `false` when `owner() == address(0)`). Once `owner` sets it to `false`, only `linkedElysium` can re-enable it.

### 4.2 Enclave Agent Rotation & Elysium Sync

- **Approve and sync in one call:** `rotateAndSync` approves a fresh enclave-derived agent on HyperCore and sends an Arbitrum retryable ticket calling `elysiumAccount.onAgentRotated(lastAgentEpoch, highestR, lastAgent)` on Elysium. `syncRotationToElysium` resends the latest approval if a retryable failed or expired. There is intentionally no approve-only function: with 3 HyperCore API-wallet slots, unsynced approvals would eventually evict the agent Elysium still thinks is active.
- **Onchain derivation & shard assignment:** Derives the agent address onchain via [AgentDerivation](../src/libraries/hyperevm/AgentDerivation.sol) (~3.8k gas) from `(parentX, parentYOdd, elysiumChainId, shard, elysiumAccount, address(this), r, model)`, where `shard = AgentDerivation.shardFor(address(this))` (`0..31`).
- **Pre-activation check:** Reverts `CoreAccountNotActivated()` if `L1Read.coreUserExists(address(this))` is `false` (HyperCore silently ignores `addApiWallet` for unactivated accounts). Because HyperCore roles are exclusive (`User | Agent | Vault | SubAccount | Missing`), activate the predicted address on HyperCore **before** deploying ([§6](#6-deploying-a-coreaccount)) and inspect `userRole(address(this))` offchain if this check reverts.
- **Agent expiry & mandatory periodic rotation:** HyperCore API-wallet approvals expire (up to ~180 days from approval; remaining validity observed as short as ~60 days) and are also dropped if the account's HyperCore balance reaches zero. Expiry is invisible from Elysium and cannot be queried via `L1Read` / `EL1Read` — the enclave keeps signing until HyperCore rejects every action. **Monitor `extraAgents` (`validUntil`) offchain and call `rotateAndSync` on a fixed schedule well ahead of expiry** (e.g., every 30 days). In 100% Elysium-only mode (`owner == address(0)`), your Elysium contract **must** keep a way to dispatch `rotateAndSync` and `syncRotationToElysium` through `_sendToCoreAccount`.
- **Anti-dusting jump & 3-slot ring:** Each rotation jumps `r` forward by a pseudo-random `1..65,536` offset derived from the previous blockhash, and reverts `CandidateDusted` if an attacker has pre-activated that candidate address as a HyperCore user (retrying in the next block picks a new candidate). Agents are registered round-robin under names `"cw-a"`, `"cw-b"`, `"cw-c"`, keeping the previous 2 agents alive so in-flight verdicts and fills finish cleanly.
- **Retryable fee rules:** Both `rotateAndSync` and `syncRotationToElysium` require `gasLimit > 0 && maxFeePerGas > 0` and use `Inbox.unsafeCreateRetryableTicket` (no L1→L2 address aliasing, essential for same-address contracts). Authorized callers (`linkedElysium` or custodial `owner`) may pay fees from contract HYPE balance or `msg.value`; non-custodial `owner` must attach `msg.value >= fee`.

### 4.3 HyperCore `CoreWriter` Actions

Master-only HyperCore actions go through `execute` ([§4.4](#44-arbitrary-evm-calls)) targeting HyperEVM's `CoreWriter` (`L1Write.CORE_WRITER` = `0x3333333333333333333333333333333333333333`):

```solidity
bytes memory data = abi.encodeCall(
    ICoreWriter.sendRawAction,
    (L1Write.encodeAction(L1Write.ACTION_SPOT_SEND, abi.encode(destination, token, coreWei)))
);
account.execute(L1Write.CORE_WRITER, 0, data);
// From Elysium: _sendToCoreAccount(abi.encodeCall(ICoreAccount.execute, (L1Write.CORE_WRITER, 0, data)), 0)
```

Use this for master-only actions (`spotSend`, `sendAsset`, `vaultTransfer`, `approveBuilderFee`, `finalizeEvmContract`) and manual API-wallet approvals (`addApiWallet` — avoid empty names or `"cw-a"`/`"cw-b"`/`"cw-c"` so you don't overwrite the default agent or rotation slots). For trading and margin management, use `EL1Write` on Elysium instead.

### 4.4 Arbitrary EVM Calls

`execute(target, value, data)` and `executeBatch(Call[] calldata calls)` are restricted to `onlyAuthorized` (`linkedElysium` or custodial `owner`), guarded by `nonReentrant`, and bubble target revert data wrapped in `CallFailed(index, reason)`. Self-calls cannot escalate privileges because `msg.sender == address(this)` is never authorized.

### 4.5 Bridging (`HyperCoreBridge`)

Backed by [HyperCoreBridge.sol](../src/libraries/hyperevm/HyperCoreBridge.sol). Every bridge entrypoint on `CoreAccount` is **strictly self-directed** — funds only ever move among `{linkedElysium, address(this) on HyperEVM, address(this) on HyperCore}` — and accepts `type(uint256).max` to sweep the full available balance:

- **HyperEVM → HyperCore (`bridgeToCore(token, coreToken, evmAmount, destinationDex)`):** Credits `address(this)` on HyperCore (flooring sub-Core-wei dust on `type(uint256).max` sweeps). Supports all 4 HyperCore asset shapes:
  1. **Native HYPE (`token == address(0)`, `coreToken == cfg.hypeCoreToken`):** Sends `1e10`-aligned HYPE to `0x2222222222222222222222222222222222222222` (`SPOT_DEX` only).
  2. **Circle USDC (`coreToken == 0`, `token == cfg.usdc`):** Enforces exact pairing and deposits through `circleDepositWallet` to `destinationDex`.
  3. **Direct HIP-1 ERC-20 (`L1Read.tokenEvmLink(coreToken).evmContract == token`):** Validates decimal alignment and `uint64` range, then transfers to `systemAddress(coreToken)` (`0x20` prefix + `uint152(coreToken)`), `SPOT_DEX` only.
  4. **Kinetiq `HyperCoreDepositWallet` (`evmContract != token`):** **Restricted to `onlyAuthorized`** (blocked for non-custodial `owner` to prevent fake-ticker token theft; see [§7](#7-security-advisory-deposit-wallet-multi-mapping--fake-ticker-risk)). Verifies factory address, `underlying()`, and `tickerIndex()` before calling `deposit`.
- **HyperCore → HyperEVM (`bridgeFromCore(coreToken, coreWei, sourceDex)`):** Checks that non-HYPE, non-USDC tokens have a linked `evmContract != address(0)` (so funds can never burn to an unlinked `0x2000000000000000000000000000000000000000`+ system address), then sends to `systemAddress` to credit `address(this)` on HyperEVM. *(Non-HYPE withdrawals require a small HYPE spot balance on HyperCore. Note: non-custodial `owner` cannot steal funds via `bridgeFromCore`, but pulling margin from a perp DEX can affect leveraged positions — renounce ownership if you don't want an EOA touching margin.)*
- **HyperEVM → Elysium (`bridgeToElysium(token, refundTo, amount, maxSubmissionCost, gasLimit, maxFeePerGas)`):** Always credits `linkedElysium` and requires `gasLimit > 0 && maxFeePerGas > 0`. Pass `token == address(0)` for native HYPE (`refundTo == address(0)`) or an ERC-20 address (`refundTo` must be an EOA). Passing `type(uint256).max` sweeps all ERC-20 balance or all HYPE minus the retryable fee. Native HYPE uses `Inbox.unsafeCreateRetryableTicket` (no address aliasing); ERC-20s use `L1GatewayRouter.outboundTransferCustomRefund`.
- **Fee funding:** `rotateAndSync`, `syncRotationToElysium`, and `bridgeToElysium` accept `msg.value` for retryable fees. Authorized callers may also draw from the contract's HYPE balance; non-custodial `owner` must cover fees via `msg.value` so `refundTo` can never drain contract HYPE. Sweeping native HYPE with `type(uint256).max` takes the entire balance, so keep HYPE topped up or attach `msg.value` to later fee-paying calls.

### 4.6 Views

- `elysiumAccount()` — returns the linked Elysium contract address (the HyperCore account is `address(this)`).
- `accountState()` — returns `(elysiumAccount, ownerActionsEnabled, epoch, shard, parentX, parentYOdd, model, highestR, rotationCount, lastAgent, lastAgentEpoch)`. For HyperCore balances and positions, query `L1Read` or HyperCore RPC.
- `agentFor(uint32 r)` — returns the derived enclave agent address for rotation index `r` under the current shard parent key.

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

| Network | Elysium Chain ID | HyperEVM Chain ID | Factory Pair (`F`) | `CoreAccount` Implementation (HyperEVM) | Enclave Shard Pubkeys |
|---|---|---|---|---|---|
| **Testnet** | `99801` | `998` | `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7` | `0xE2D3138f9fe9Ac023F9037ec5BAf5476597a7F85` | [config/shards/testnet-99801.json](../config/shards/testnet-99801.json) (`epoch = 0`, `model = 0`, 32 shards) |
| **Mainnet** | `99901` | `999` | Pending | Pending | Pending |

A complete compiling example and Foundry deployment script live in:
- [examples/CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol) — minimal `ElysiumCoreLinked` + `IEL1WriteVerdictReceiver` protocol supporting both deployment paths.
- [examples/DeployCoreAccount.s.sol](../examples/DeployCoreAccount.s.sol) — `forge script` entrypoints for both paths (defaults `FACTORY` to testnet `0x4D23afe08Dcc5C482e128918Fc9d88f91AcfD8D7`).

### Environment Setup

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

> **Why `--skip-simulation` on Elysium:** Elysium's `EL1WriteRegistry` precompile (`0x0000000000000000000000000000000000003335`) stores `0xfe` sentinel bytecode onchain, so Foundry's local REVM fork cannot simulate `setLink`. `DeployCoreAccount.s.sol` mocks `0x3335` during local script collection, and `--skip-simulation --broadcast` lets the live Elysium node estimate and execute it natively. HyperEVM scripts simulate normally.

> **Shard parent key (`SHARD_PARENT_X`, `SHARD_PARENT_Y_ODD`):** `CoreAccount` derives agents from the enclave shard deterministically assigned to its HyperEVM address (`shard = AgentDerivation.shardFor(coreAccount)` in `0..31`). Run Step 1 first to print your shard index, then load that shard's `parentX` and `parentYOdd` from [config/shards/testnet-99801.json](../config/shards/testnet-99801.json):
> ```bash
> SHARD=4   # replace with the shard index printed in Step 1
> export SHARD_PARENT_X=$(jq -r ".shards[$SHARD].parentX" config/shards/testnet-99801.json)
> export SHARD_PARENT_Y_ODD=$(jq -r ".shards[$SHARD].parentYOdd" config/shards/testnet-99801.json)
> ```
> You only pass this once at deploy time (and only update it via `updateShardParent` if the network ever rotates enclave root keys for a new `epoch`).

---

### Path 1 — Same-Address Deployment (`A` on Elysium == `A` on HyperEVM)

Use this path for **new** Elysium contracts. Deploying with the same `deployer` key and `USER_SALT` lands both contracts at the exact same address `A`.

> **Constructor gotcha (`CREATE3`):** Inside a constructor run by `ElysiumAccountFactory.deployElysium`, `msg.sender` is Solady's `CREATE3` stub — **not** your deployer EOA. Always pass `owner` / `admin` explicitly as constructor arguments (see [CoreLinkedProtocol.sol](../examples/CoreLinkedProtocol.sol)).

1. **Predict `A` and its enclave shard** (identical on both chains):
   ```bash
   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "predictSameAddress()" \
     --rpc-url "$ELYSIUM_RPC"
   ```
   Look up `parentX` and `parentYOdd` for the printed shard (`0..31`) in [config/shards/testnet-99801.json](../config/shards/testnet-99801.json).

2. **Activate `A` on HyperCore BEFORE deploying (mandatory anti-squat step):**
   - HyperCore gives every address one exclusive role (`User | Agent | Vault | SubAccount | Missing`), and `approveAgent` needs only the master's signature. If `A` is broadcast onchain while still `Missing`, an outsider can approve `A` as an API wallet of their own HyperCore account — permanently blocking `A` from becoming a HyperCore `User` and bricking the fixed-address pair.
   - Before broadcasting any deployment transaction that reveals `A`, send any small amount (e.g., 0.1 USDC) from an already activated HyperCore account to `A` on HyperCore, and verify `userRole(A) == "user"` (an activated `User` can never be approved as an agent). The first transfer to a new account costs the **sender** a one-time fee of 1 quote token (e.g., 1 USDC) on top of the amount sent; `A` receives the full amount (see [Hyperliquid: activation gas fee](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/activation-gas-fee)).
   - Do not rely on bridging HYPE from HyperEVM (`bridgeToCore`) to activate a new account. The fee is then taken from the bridged HYPE, and if the amount doesn't cover it, the HyperEVM transaction still succeeds but the account stays `missing` and its HYPE balance doesn't appear until a later deposit covers the fee.
   - If an already-published `A` was squatted as someone else's agent, do not fund it — pick a fresh `USER_SALT`, predict the new `A`, and activate it before deploying.

3. **Deploy your Elysium contract at `A`** via `ElysiumAccountFactory.deployElysium(userSalt, creationCode)`:
   - Inside its `constructor` (or proxy `initData`), call `_initCoreLink(epoch, address(this), F)`, which verifies `ElysiumAccountFactory(F).elysiumDeployment(address(this))` and links on `EL1WriteRegistry`.
   ```bash
   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "deploySameAddressElysium()" \
     --rpc-url "$ELYSIUM_RPC" --skip-simulation --broadcast
   ```

4. **Deploy the companion `CoreAccount` at `A` on HyperEVM:**
   - **Direct path (immediate, recommended):** call `CoreAccountFactory(F).deployCoreAccount(userSalt, cfg)` from the same `deployer` EOA:
     ```bash
     SHARD=4   # printed in Step 1
     export SHARD_PARENT_X=$(jq -r ".shards[$SHARD].parentX" config/shards/testnet-99801.json)
     export SHARD_PARENT_Y_ODD=$(jq -r ".shards[$SHARD].parentYOdd" config/shards/testnet-99801.json)

     forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
       --sig "deploySameAddressHyperEvm()" \
       --rpc-url "$HYPEREVM_RPC" --broadcast
     ```
   - **Outbox-authenticated alternative (no HyperEVM deployer key needed):** call `_deployCoreAccountAtSameAddress(F, cfg, initialHype)` on Elysium to dispatch `CoreAccountFactory.deployFromElysium` via `ArbSys.sendTxToL1`. Once the Arbitrum Outbox finalizes on HyperEVM, anyone can execute the withdrawal to deploy `CoreAccount` at `A`.

---

### Path 2 — Separate-Address Deployment (Existing Elysium Contract)

Use this path when your Elysium contract (`ELYSIUM_ACCOUNT`) is **already deployed** outside `ElysiumAccountFactory`.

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
   Look up `parentX` and `parentYOdd` for the printed shard (`0..31`) in [config/shards/testnet-99801.json](../config/shards/testnet-99801.json).

3. **Activate the predicted `CoreAccount` address on HyperCore BEFORE deploying:**
   Send any small amount (e.g., 0.1 USDC) from an activated HyperCore account to the predicted `CoreAccount` address (the sender also pays the one-time 1 USDC activation fee on top) and confirm `userRole == "user"` before broadcasting Step 4 (same anti-squat rule as Path 1 Step 2).

4. **Deploy the `CoreAccount` on HyperEVM:**
   ```bash
   SHARD=4   # printed in Step 2
   export SHARD_PARENT_X=$(jq -r ".shards[$SHARD].parentX" config/shards/testnet-99801.json)
   export SHARD_PARENT_Y_ODD=$(jq -r ".shards[$SHARD].parentYOdd" config/shards/testnet-99801.json)

   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "deployForExistingHyperEvm()" \
     --rpc-url "$HYPEREVM_RPC" --broadcast
   ```

5. **Link your Elysium contract to the deployed `CoreAccount`** (passes `address(0)` as `accountFactory` to skip the factory check):
   ```bash
   export CORE_ACCOUNT=0x...   # printed in Step 4

   forge script examples/DeployCoreAccount.s.sol:DeployCoreAccount \
     --sig "linkExistingElysium()" \
     --rpc-url "$ELYSIUM_RPC" --skip-simulation --broadcast
   ```

---

### Post-Deployment Checklist (Both Paths)

1. **Verify both sides onchain:**
   - HyperEVM: `cast code "$CORE_ACCOUNT" --rpc-url "$HYPEREVM_RPC"` returns 45 bytes (`0x363d3d373d3d3d363d73<impl>5af43d82803e903d91602b57fd5bf3`), and `CoreAccount.elysiumAccount()` matches your Elysium contract.
   - Elysium: `EL1Write.linkOf(elysiumAccount)` returns `(epoch, 0, coreAccount)`.
2. **Confirm HyperCore activation (`userRole == "user"`):** Verify `L1Read.coreUserExists(CORE_ACCOUNT)` is `true` and `userRole(CORE_ACCOUNT) == "user"`. Do not bridge funds to `CORE_ACCOUNT` if its role is `Agent`.
3. **Approve and sync the first agent:** Call `rotateAndSync{value: retryableFee}(maxSubmissionCost, gasLimit, maxFeePerGas)` on HyperEVM. `CoreWriter` approves agent `a1` (`"cw-a"`) on HyperCore (~350 ms), and the retryable delivers `onAgentRotated(epoch, r1, a1)` to your Elysium contract (~1–2 min), recording `a1` in `knownAgents` and advancing `EL1Write`.
4. **Rotate periodically and lock down:** Watch `extraAgents.validUntil` offchain and schedule recurring `rotateAndSync` calls well ahead of expiry (e.g., every 30 days). Before calling `setOwnerActionsEnabled(false)` (Non-Custodial Ops), confirm your Elysium contract retains an Outbox path to dispatch `ICoreAccount.updateShardParent` via `_sendToCoreAccount` so a future enclave key-epoch migration cannot lock you out. Before calling `renounceOwnership()` (100% Elysium-only), also confirm it can dispatch `rotateAndSync` and `syncRotationToElysium` via `_sendToCoreAccount`.

---

## 7. Security Advisory: Deposit-Wallet Multi-Mapping & Fake-Ticker Risk

> **Critical for any integrator bridging ERC-20s to HyperCore through `HyperCoreDepositWallet` (via `bridgeToCore` or `HyperCoreBridge.bridgeTokenToCore`).**

### Root Cause
HyperCore's `finalizeEvmContract` requires consent from the **linked `evmContract`**, not from the underlying ERC-20 when an intermediate deposit wallet sits in between. Because Kinetiq's `HyperCoreDepositFactory.createWallet(underlying, tickerIndex, hyperCoreDeployer)` is **permissionless** and salts by `(underlying, tickerIndex, hyperCoreDeployer)`, **multiple genuine deposit wallets can exist for the exact same HyperEVM ERC-20** under different `coreToken` indices.

### Attack Scenario
1. A protocol holds a real HyperEVM ERC-20 `T` and exposes a HyperEVM → HyperCore bridge taking `(token, coreToken)` from an untrusted or semi-trusted caller.
2. An attacker deploys a worthless HIP-1 spot token `X` on HyperCore, calls `HyperCoreDepositFactory.createWallet(T, X, attacker)`, and calls `finalizeEvmContract` to link HyperCore token `X` to that genuine Kinetiq deposit wallet.
3. The wallet passes **every onchain authenticity check**:
   - `L1Read.tokenEvmLink(X) == wallet`
   - `HyperCoreDepositFactory.walletFor(T, X, attacker) == wallet`
   - `wallet.underlying() == T` and `wallet.tickerIndex() == X`
4. If the protocol bridges `(T, X)` into `wallet`, its real `T` ERC-20 is escrowed in `wallet` in exchange for worthless Core token `X` — and the attacker withdraws the protocol's real `T` back out of `wallet` on HyperEVM.

### Scope
- **Not affected:** Native HYPE (`address(0)`), Circle USDC (`coreToken == 0`), and Direct HIP-1 ERC-20s (`info.evmContract == token`). HYPE and USDC are hardcoded bijections, and direct HIP-1 links require deployer consent on the ERC-20 itself.
- **Affected:** `HyperCoreDepositWallet` tokens (`info.evmContract != token`). Onchain checks prove authentic Kinetiq wallet bytecode, but cannot prove that `coreToken` is the *canonical* HyperCore ticker for `token`.

### Required Mitigations
1. **Never accept untrusted caller-supplied `coreToken` IDs** for deposit-wallet bridging (`CoreAccount.bridgeToCore` enforces this automatically by blocking deposit-wallet bridging for non-custodial `owner`).
2. **Pin canonical `(erc20, coreToken)` pairs** — via an allowlist on HyperEVM, or by resolving `coreToken` on Elysium through the curator-verified [CoreTokenRegistry](CORE_TOKEN_REGISTRY.md) before dispatching `bridgeToCore` over the Outbox.
3. **If you run a `CoreTokenRegistry` curator keeper**, never auto-register `WalletDeployed` events without verifying issuer/canonicality offchain (see [CORE_TOKEN_REGISTRY.md](CORE_TOKEN_REGISTRY.md#1-deposit-wallet-tokens-curator-verified-event-indexing-on-hyperevm)).
