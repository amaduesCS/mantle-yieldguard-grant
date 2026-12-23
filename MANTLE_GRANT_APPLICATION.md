# Mantle Network Public / Ecosystem Grant Application

## 1. Project Overview

| Field | Details |
| :--- | :--- |
| **Project Name** | **MantleShield YieldGuard** |
| **Category** | Ecosystem Infrastructure / AI Agent Treasury Security / mETH DeFi Composability / Public Good |
| **Grant Track** | Mantle Public / Ecosystem Grants (Rolling, Non-Dilutive) |
| **Requested Grant Amount** | **$20,000 USD equivalent in MNT** (milestone-based disbursement to self-custody Mantle wallet) |
| **Target Networks** | Mantle Mainnet (`5000`) & Mantle Sepolia Testnet (`5003`) |
| **Canonical Asset Integration** | Mantle `mETH` (`0xcDA86A272531e8640cD7F1a92c01839911B90bb0`), `cmETH`, and Mantle `USDC` |
| **Live Interactive Demo** | [https://shah-limon.github.io/devcrypto-hub/mantleshield/](https://shah-limon.github.io/devcrypto-hub/mantleshield/) |
| **Narrated 720p Demo Video** | `dist/mantleshield-demo.mp4` (`2m01s`, `1280×720` 30fps H.264/AAC MP4, `7.87 MB`, `0` black frames — studio walkthrough + live `forge test -vv` `18/18` & `2,560` fuzz runs proof) |
| **License** | MIT Open-Source Public Good (Zero protocol fee on core vault) |

---

## 2. Executive Summary & Mantle-Native Value Proposition

Autonomous AI agents—paying for x402 API endpoints, inference tokens, cloud GPUs, and DeFi execution—are rapidly becoming high-frequency on-chain actors. Yet today, every team deploying AI agents on EVM chains hits the exact same two-sided wall:

1. **Idle Capital Drag:** Funds parked in agent operating wallets earn `0%` APY while waiting for sporadic API or DeFi settlements.
2. **Unbounded Prompt-Injection Risk:** A single prompt injection, poisoned MCP tool response, or leaked hot key lets a compromised agent drain 100% of principal in one transaction.

**MantleShield YieldGuard** turns **Mantle Network** into the default home for AI agent treasuries by combining two Mantle-native advantages that no generic L2 can match simultaneously:

1. **`mETH` / `cmETH` Principal-Preserving Yield-Only Treasuries:**  
   Treasuries deposit canonical Mantle `mETH` (`0xcDA86A272531e8640cD7F1a92c01839911B90bb0`) or `cmETH` into `MantleShieldYieldGuard`. On deposit, the vault locks the ETH-equivalent principal floor (`principalFloorEth = mETHToETH(deposit)`). As Mantle staking yield appreciates the `mETHToETH` exchange rate, autonomous AI agents operate strictly on **accrued yield** via scoped session keys. If a prompt-injected agent attempts to spend even **1 wei** of principal, the vault reverts atomically with `PrincipalProtectedError`.
2. **Native Mantle EigenDA Audit Receipts (`EigenDAReceiptAnchor`):**  
   Enterprise and DAO AI treasuries require verifiable audit trails explaining *why* an agent spent funds (LLM prompt, tool call parameters, x402 invoice payload). Because Mantle natively uses **EigenDA**, agents can publish verbose decision traces to EigenDA at **~96% lower DA cost** than L1 calldata and anchor compact commitments (`bytes32 eigenDABatchId`, `uint32 blobIndex`, `bytes32 promptTraceHash`) atomically inside every `executeAsAgent` / `executeWithSessionSig` transaction.

### Direct Ecosystem Impact for Mantle Network
- **Sticky `mETH` & `cmETH` TVL:** Incentivizes every AI agent developer, DAO treasury, and x402 API consumer to hold long-term principal in Mantle `mETH` / `cmETH` rather than idle ETH/USDC on competing L2s.
- **High-Frequency Organic Mantle L2 & EigenDA Usage:** Every autonomous agent payment generates Mantle gas activity (`MNT`) plus verifiable EigenDA blob commitments.
- **Zero-Lock-In Public Good:** MIT-licensed, immutable non-upgradeable core contracts, zero protocol rent, compatible with Safe multisigs, EIP-712 paymasters, and MCP/x402 agent SDKs.

---

## 3. Working Prototype Already Built & Verified (Pre-Grant Delivery)

Unlike slideware proposals, **MantleShield YieldGuard** already ships a complete, tested Solidity + Foundry + Interactive Web Studio prototype prior to grant disbursement:

### A. Production Solidity Contracts (`solc 0.8.24`)
- **`contracts/src/MantleShieldYieldGuard.sol`**:
  - Supports `YIELD_ONLY` (100% principal mathematically locked), `YIELD_FIRST_CAPPED` (yield first + bounded max drawdown bps), and `STANDARD_BOUNDED` (for 6-decimal `USDC` operating budgets).
  - Pre- and post-execution principal floor invariant using exact ceiling division (`ethToMETHCeil`) + zero-residual allowance reset + reentrancy guard.
  - Sorted-pair Merkle allowlist over `(target, selector)` pairs + forbidden-target guard (`address(this)`, `treasuryAsset`).
  - Per-tx cap (`perTxCapEth`), rolling 24h cap (`rolling24hCapEth`) with automatic O(1) window reset, monotonic per-agent `nonces`, session expiry, and EIP-712 relayed execution (`executeWithSessionSig`).
  - Zero-timelock `guardian` instant freeze (vault-wide or per-agent isolation) that **never blocks** `owner.coldWithdraw()` or `owner.coldExitAll()`.
- **`contracts/src/EigenDAReceiptAnchor.sol`**:
  - Permissionless Mantle singleton registry anchoring `(eigenDABatchId, blobIndex, promptTraceHash)` per `(vault, agent, nonce)` with deterministic `receiptId` lookup and `EigenDAAuditReceiptAnchored` event emission.
- **`contracts/src/METHExchangeRateOracle.sol`**:
  - Implements Mantle Staking's `mETHToETH` / `ethToMETH` / `ethToMETHCeil` conversion with configurable decimals (`18` for `mETH`/`cmETH`, `6` for `USDC`), optional monotonic-only rate guard, and freshness heartbeat enforcement.
- **`contracts/script/DeployMantleShield.s.sol`**:
  - Deterministic deployment script targeting Mantle Mainnet (`5000`, resolving canonical `mETH` `0xcDA86A272531e8640cD7F1a92c01839911B90bb0`) and Mantle Sepolia (`5003`) with zero hardcoded keys.

### B. Foundry Verification Report (`forge test -vv`)
- **18 / 18 Tests Passing (`100% PASS`, `0` skipped)** on `Solc 0.8.24` (`optimizer = true`, `via_ir = true`).
- **2,560 Fuzz Executions Passing (`5` properties × `512` runs each):**
  - `testFuzz_YieldOnlyPrincipalInvariant` (512 runs)
  - `testFuzz_ExactYieldBoundarySingleWeiPrecision` (512 runs — verifies single-wei precision boundary)
  - `testFuzz_MultiStepAccrualAndSpendSequence` (512 runs — 4 chained rate accruals & spends)
  - `testFuzz_Rolling24hBudgetEnforcement` (512 runs)
  - `testFuzz_EigenDAReceiptAnchoring` (512 runs)
- **Deployment Script Simulation:** `forge script script/DeployMantleShield.s.sol --chain-id 5000` succeeds cleanly (`4,540,982` gas).

### C. Zero-CDN Live Studio (Playwright Verified)
- Deployed at [https://shah-limon.github.io/devcrypto-hub/mantleshield/](https://shah-limon.github.io/devcrypto-hub/mantleshield/)
- Verified via headless Playwright across Desktop (`1440×900`) and Mobile (`390×844`) with **0 console errors, 0 page errors, 0 failed network requests, and 0 layout overflow**.

---

## 4. Grant Milestones & Budget Allocation (`$20,000 MNT`)

| Milestone | Timeline | Deliverables & Verification Criteria | Grant Tranche |
| :--- | :--- | :--- | :---: |
| **M1: Mantle Sepolia Deployment & Live Oracle Adapter** | Weeks 1–3 | Deploy & verify `MantleShieldYieldGuard`, `EigenDAReceiptAnchor`, and live Mantle L2 `mETH`/`cmETH` rate oracle adapter on Mantle Sepolia (`5003`) via Mantlescan; publish ABI + TypeScript SDK (`@mantleshield/sdk`) with Merkle proof builder and EigenDA disperser client. | **$5,000 MNT** |
| **M2: MCP / x402 AI Agent Plugin & EigenDA Verifier CLI** | Weeks 4–6 | Release drop-in TypeScript MCP Server & x402 HTTP-402 payment middleware allowing Claude/OpenAI/LangGraph/ElizaOS agents to pay API invoices from Mantle `mETH` yield with automatic EigenDA trace upload + on-chain commitment verification CLI (`mantleshield verify <receiptId>`). | **$6,000 MNT** |
| **M3: Security Review, Invariant Fuzzing & Mainnet Launch** | Weeks 7–9 | Independent smart contract audit / peer security review + stateful Foundry invariant suite (`10,000+` call-sequence runs) + verified Mantle Mainnet (`5000`) canonical deployment integrated with `mETH` (`0xcDA86A272531e8640cD7F1a92c01839911B90bb0`) and Safe multisig module guide. | **$6,000 MNT** |
| **M4: Ecosystem Adoption & Live Production Dashboard** | Weeks 10–12 | Upgrade web studio to live Mantle Mainnet/Sepolia indexing (real `mETH` rate reads, real Mantlescan receipt explorer, 1-click vault factory deployment) + onboard first 5 Mantle AI agent / DeFi automation teams with open-source reference templates. | **$3,000 MNT** |
| **Total** | **12 Weeks** | **End-to-End Open-Source Mantle AI Treasury Standard** | **$20,000 MNT** |

---

## 5. Risk Mitigation & Sustainability

- **No Custody / No Upgradeable Backdoors:** Every vault instance is owned exclusively by the deploying user or Safe multisig; the `MantleShieldYieldGuard` core is non-upgradeable and exposes unconditional `coldExitAll()` evacuation even under guardian freeze or oracle downtime.
- **Oracle Safety:** Supports Chainlink/RedStone/Mantle canonical L2 `mETH/ETH` feeds with configurable staleness bounds (`maxOracleAge`) and monotonic lower-bound checks against downward manipulation.
- **Sustainability Post-Grant:** Core smart contracts, SDK, and verifier CLI remain permanently free MIT public goods. Long-term maintenance is funded via optional managed guardian anomaly-detection alerts and enterprise Safe/EigenDA compliance indexing for institutional DAO treasuries on Mantle.

---

## 6. Eligibility & Disbursement

- **Open-Source Commitment:** 100% MIT-licensed code, tests, scripts, and frontend studio.
- **Disbursement Preference:** Self-custody Mantle Mainnet address (`MNT` or `USDC` per Mantle Foundation milestone approval; CN-eligible independent builder team).
