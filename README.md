# MantleShield YieldGuard

**Mantle-native `mETH` Yield-Bearing AI Agent Treasury, Scoped Spend-Policy Firewall & EigenDA Commitment Audit Anchor.**

> **Live Interactive Studio:** [https://shah-limon.github.io/devcrypto-hub/mantleshield/](https://shah-limon.github.io/devcrypto-hub/mantleshield/)  
> **Target Network:** Mantle Mainnet (`5000`) & Mantle Sepolia Testnet (`5003`)  
> **Canonical Mantle `mETH`:** `0xcDA86A272531e8640cD7F1a92c01839911B90bb0`  
> **License:** MIT (Open-Source Mantle Public Good)

---

## Why MantleShield YieldGuard? (Mantle-Native Thesis)

Autonomous AI agents paying for LLM inference, x402 API calls, compute, and DeFi routing face two unsolved problems on generic L2s:

1. **Dead Capital (`0%` APY):** Agent treasuries sit idle in hot EOAs earning `0%` yield while waiting for policy-approved API or DeFi settlements.
2. **Catastrophic Prompt-Injection Drain Risk:** If an autonomous LLM agent is prompt-injected or its session key leaks, a standard wallet lets the attacker sweep 100% of the treasury principal in one block.

**MantleShield YieldGuard** solves both using two primitives unique to **Mantle Network**:

- **Mantle `mETH` / `cmETH` Native Staking Yield + Mathematical Principal Floor (`YIELD_ONLY` Mode):**  
  The treasury holds yield-bearing Mantle `mETH` (or `cmETH` / `USDC`). As Mantle's `mETHToETH` exchange rate appreciates from Ethereum staking yield, **`MantleShieldYieldGuard` lets delegated AI agents spend ONLY accrued yield above `principalFloorEth`**. Any payment that would reduce the vault's remaining underlying ETH value below `principalFloorEth`—by even **1 wei**—reverts atomically with `PrincipalProtectedError`.
- **Mantle Native EigenDA Commitment Proof Anchor (`EigenDAReceiptAnchor`):**  
  Storing verbose LLM prompts, tool-call rationales, and x402 invoices on L1 calldata is economically infeasible. Leveraging Mantle's native **EigenDA** data availability layer, every autonomous agent payment requires a compact on-chain commitment (`bytes32 eigenDABatchId`, `uint32 blobIndex`, `bytes32 promptTraceHash`), emitting an immutable `EigenDAAuditReceiptAnchored` audit record queryable by `(vault, agent, nonce)`.

---

## Mathematical Principal-Preservation Invariant

Let $B$ be the vault's current `mETH` balance, $R$ be `exchangeRateWad` (ETH per `mETH`, scaled by `1e18`), $S = 10^{\text{decimals}}$, and $P$ be `principalFloorEth` anchored at deposit time:

$$\text{mETHToETH}(B) = \left\lfloor \frac{B \cdot R}{S} \right\rfloor, \qquad B_{\min}(P) = \left\lceil \frac{P \cdot S}{R} \right\rceil$$

Because $B_{\min}(P)$ uses exact ceiling division:

$$B_{\text{after}} \ge B_{\min}(P) \iff B_{\text{after}} \cdot R \ge P \cdot S \iff \text{mETHToETH}(B_{\text{after}}) \ge P$$

`MantleShieldYieldGuard` enforces this invariant **both pre-execution** (`amountMETH <= spendableYieldMETH()`) **and post-execution** (`rateOracle.mETHToETH(balanceAfter) >= principalFloorEth`), while resetting residual ERC-20 allowances to `0` immediately after every scoped target call.

---

## Architecture

```text
mantle-yieldguard-grant/
├── contracts/
│   ├── foundry.toml                             # Solc 0.8.24, optimizer 800, via_ir, 512 fuzz runs
│   ├── src/
│   │   ├── MantleShieldYieldGuard.sol           # Core yield-bearing treasury & scoped policy firewall
│   │   ├── EigenDAReceiptAnchor.sol             # EigenDA (eigenDABatchId + blobIndex + promptTraceHash) registry
│   │   ├── METHExchangeRateOracle.sol           # mETHToETH / ethToMETHCeil oracle with monotonic & heartbeat checks
│   │   ├── interfaces/
│   │   │   ├── IERC20Minimal.sol
│   │   │   ├── IMETHRateOracle.sol
│   │   │   └── IEigenDAReceiptAnchor.sol
│   │   └── libraries/
│   │       ├── MerkleProofLib.sol               # Sorted-pair (target, selector) Merkle verification
│   │       └── SafeTransferLib.sol              # Safe ERC-20 transfer/approve helpers
│   ├── script/
│   │   └── DeployMantleShield.s.sol             # Mantle Mainnet (5000) & Sepolia (5003) script (no private keys)
│   └── test/
│       ├── MantleShieldYieldGuard.t.sol         # 18 tests (13 unit + 5 fuzz suites × 512 runs = 2,560 fuzz runs)
│       └── mocks/
│           ├── MockMETH.sol
│           └── MockDeFiRouter.sol
├── web/
│   └── index.html                               # Zero-CDN Mantle Obsidian/Emerald Interactive Live Studio
├── MANTLE_GRANT_APPLICATION.md                  # Mantle Public / Ecosystem Grant ($20,000 MNT) application packet
├── LICENSE                                      # MIT
└── README.md
```

### Security & Policy Controls

| Guardrail | Mechanism | Custom Revert Error |
| :--- | :--- | :--- |
| **Principal Floor Lock** | Pre- & post-call `mETHToETH(balAfter) >= principalFloorEth` in `YIELD_ONLY` (and configurable bps cap in `YIELD_FIRST_CAPPED`) | `PrincipalProtectedError` |
| **Target + Selector Allowlist** | Sorted-pair Merkle proof over `keccak256(abi.encodePacked(target, selector))`; forbids targeting vault or treasury token | `TargetSelectorNotAllowed`, `ForbiddenTarget` |
| **Per-Tx & Rolling 24h Caps** | ETH-equivalent caps immune to exchange-rate drift, with O(1) 24-hour rolling window reset | `PerTxCapExceeded`, `Rolling24hCapExceeded` |
| **Monotonic Nonce & EIP-712** | Sequential per-agent `nonces[agent]` + EIP-712 `executeWithSessionSig` for gasless paymaster relays | `InvalidNonce`, `InvalidSignature`, `SessionExpired` |
| **EigenDA Audit Commitment** | Mandatory `eigenDABatchId` + `blobIndex` + `promptTraceHash` anchored atomically in `EigenDAReceiptAnchor` | `MissingEigenDACommitment` |
| **Guardian Instant Freeze** | Zero-timelock `freezeVault` / `freezeAgent`; **never blocks `owner.coldWithdraw()` or `owner.coldExitAll()`** | `VaultFrozen`, `AgentFrozen` |
| **Oracle & Reentrancy Safety** | Staleness bound (`maxOracleAge`), monotonic `mETH` rate floor, reentrancy lock, exact allowance reset to `0` | `StaleOracleRate`, `ReentrancyDetected` |

---

## Verification & Test Results

Run the full Foundry unit + 512-run fuzz test suite locally:

```bash
cd contracts
forge test -vv
```

### Verified Output (`Solc 0.8.24`, 18/18 PASS — 2,560 Total Fuzz Runs)

- `testFuzz_YieldOnlyPrincipalInvariant` — **PASS (512 runs)**
- `testFuzz_ExactYieldBoundarySingleWeiPrecision` — **PASS (512 runs)** — proves `spendableYieldMETH()` succeeds while `spendableYieldMETH() + 1` always reverts with `PrincipalProtectedError`
- `testFuzz_MultiStepAccrualAndSpendSequence` — **PASS (512 runs)** — 4 sequential rate accruals & partial spends preserve `principalFloorEth` at every step
- `testFuzz_Rolling24hBudgetEnforcement` — **PASS (512 runs)**
- `testFuzz_EigenDAReceiptAnchoring` — **PASS (512 runs)**
- Plus 13 deterministic unit tests covering initial deposit accounting, `mETH` rate accrual, prompt-inject drain blocking, zero-yield blocking, EigenDA receipt emission & lookup, Merkle allowlist rejection, per-tx & 24h rolling window reset, EIP-712 relayed execution & replay defense, guardian instant freeze + per-agent isolation + owner cold withdrawal while frozen, `YIELD_FIRST_CAPPED` & 6-decimal `USDC` modes, and reentrancy/oracle-staleness/session-expiry blocks.

---

## Deploying to Mantle Mainnet (`5000`) & Mantle Sepolia (`5003`)

No private keys are ever committed to this repository. Use Foundry encrypted keystores (`cast wallet import`), hardware wallets (`--ledger`), or runtime environment variables:

```bash
cd contracts

# Mantle Mainnet (Chain ID 5000) — automatically resolves canonical mETH 0xcDA86A272531e8640cD7F1a92c01839911B90bb0
forge script script/DeployMantleShield.s.sol \
  --rpc-url "$MANTLE_MAINNET_RPC_URL" \
  --account mantle-deployer \
  --broadcast --verify

# Mantle Sepolia Testnet (Chain ID 5003)
TREASURY_ASSET_ADDRESS=<sepolia-mETH-or-USDC-address> \
forge script script/DeployMantleShield.s.sol \
  --rpc-url "$MANTLE_SEPOLIA_RPC_URL" \
  --account mantle-deployer \
  --broadcast --verify
```

Dry-run verification (`forge script script/DeployMantleShield.s.sol --chain-id 5000`): **PASSED** (`Gas used: 4,540,982`, resolving canonical Mantle `mETH` `0xcDA86A272531e8640cD7F1a92c01839911B90bb0`).

---

## Interactive Live Studio

Open `web/index.html` locally or visit the live deployment at [https://shah-limon.github.io/devcrypto-hub/mantleshield/](https://shah-limon.github.io/devcrypto-hub/mantleshield/).

- Zero external CDNs (`0` console, page, or network errors verified via headless Playwright at `1440×900` and `390×844`)
- Real-time `mETH` APY & Days Elapsed accrual sliders with inline SVG exchange-rate curve
- One-click **Safe Yield-Only Payment**, **Prompt-Inject Principal Drain (`PrincipalProtectedError`)**, **Unlisted Selector Spoof (`TargetSelectorNotAllowed`)**, **Unanchored Shadow Spend (`MissingEigenDACommitment`)**, **Guardian Instant Freeze**, and **Owner Cold Harvest**
- Live **EigenDA Commitment Receipt Log** & **Mantle Mainnet (`5000`) / Sepolia (`5003`)** EIP-1193 wallet panel
