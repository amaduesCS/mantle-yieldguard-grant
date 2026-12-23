// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {METHExchangeRateOracle} from "../src/METHExchangeRateOracle.sol";
import {EigenDAReceiptAnchor} from "../src/EigenDAReceiptAnchor.sol";
import {IEigenDAReceiptAnchor} from "../src/interfaces/IEigenDAReceiptAnchor.sol";
import {MantleShieldYieldGuard} from "../src/MantleShieldYieldGuard.sol";
import {MerkleProofLib} from "../src/libraries/MerkleProofLib.sol";
import {MockMETH} from "./mocks/MockMETH.sol";
import {MockDeFiRouter} from "./mocks/MockDeFiRouter.sol";

contract MantleShieldYieldGuardTest is Test {
    MockMETH internal mETH;
    METHExchangeRateOracle internal oracle;
    EigenDAReceiptAnchor internal anchor;
    MantleShieldYieldGuard internal vault;
    MockDeFiRouter internal router;

    address internal owner = address(this);
    address internal guardian = makeAddr("guardian");
    address internal coldWallet = makeAddr("coldWallet");
    address internal vendorRecipient = makeAddr("x402Vendor");
    address internal attacker = makeAddr("attacker");

    uint256 internal agentPk = 0xA11CE5E55104;
    address internal agent;
    address internal secondAgent = makeAddr("secondAgent");

    // Merkle allowlist: 4 leaves
    // 0: (router, settleApiInvoice)
    // 1: (router, swapPartial)
    // 2: (vendorRecipient, bytes4(0))  [direct mETH transfer]
    // 3: (router, attackReenter)       [for testing reentrancy defense even on allowlisted selector]
    bytes32 internal leaf0;
    bytes32 internal leaf1;
    bytes32 internal leaf2;
    bytes32 internal leaf3;
    bytes32 internal node01;
    bytes32 internal node23;
    bytes32 internal allowlistRoot;

    uint256 internal constant INIT_RATE = 1_050_000_000_000_000_000; // 1.0500 ETH / mETH
    uint256 internal constant INIT_DEPOSIT_METH = 100 ether; // 100 mETH -> 105.00 ETH principal floor
    uint128 internal constant PER_TX_CAP_ETH = 2 ether;
    uint128 internal constant ROLLING_24H_CAP_ETH = 5 ether;

    bytes32 internal constant SAMPLE_EIGENDA_BATCH =
        keccak256("mantle.eigenda.v2.batch.2026-04-20.0001");
    bytes32 internal constant SAMPLE_PROMPT_TRACE =
        keccak256("agent:openai-gpt5|invoice:x402-8812|policy:yield-only-verified");

    function setUp() public {
        vm.warp(1_750_000_000);
        agent = vm.addr(agentPk);

        mETH = new MockMETH("Mantle Staked Ether", "mETH", 18);
        oracle = new METHExchangeRateOracle(INIT_RATE, 18, true, owner);
        anchor = new EigenDAReceiptAnchor();
        vault = new MantleShieldYieldGuard(address(mETH), address(oracle), address(anchor), guardian);
        router = new MockDeFiRouter(address(mETH));

        // Build deterministic 4-leaf Merkle tree
        leaf0 = MerkleProofLib.computeLeaf(address(router), MockDeFiRouter.settleApiInvoice.selector);
        leaf1 = MerkleProofLib.computeLeaf(address(router), MockDeFiRouter.swapPartial.selector);
        leaf2 = MerkleProofLib.computeLeaf(vendorRecipient, bytes4(0));
        leaf3 = MerkleProofLib.computeLeaf(address(router), MockDeFiRouter.attackReenter.selector);
        node01 = MerkleProofLib.hashPair(leaf0, leaf1);
        node23 = MerkleProofLib.hashPair(leaf2, leaf3);
        allowlistRoot = MerkleProofLib.hashPair(node01, node23);

        // Mint & deposit 100 mETH principal (105.00 ETH floor at 1.0500 rate)
        mETH.mint(owner, 1_000 ether);
        mETH.approve(address(vault), type(uint256).max);
        vault.depositPrincipal(INIT_DEPOSIT_METH);

        // Configure flagship YIELD_ONLY policy for primary AI agent
        vault.setAgentPolicy(
            agent,
            MantleShieldYieldGuard.PolicyConfig({
                spendMode: MantleShieldYieldGuard.SpendMode.YIELD_ONLY,
                requireEigenDAAnchor: true,
                maxPrincipalDrawdownBps: 0,
                expiresAt: uint64(block.timestamp + 30 days),
                windowDuration: 24 hours,
                perTxCapEth: PER_TX_CAP_ETH,
                rolling24hCapEth: ROLLING_24H_CAP_ETH,
                allowlistRoot: allowlistRoot
            })
        );
    }

    /*//////////////////////////////////////////////////////////////
                            MERKLE HELPERS
    //////////////////////////////////////////////////////////////*/

    function _proofForLeaf0() internal view returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        proof[0] = leaf1;
        proof[1] = node23;
    }

    function _proofForLeaf1() internal view returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        proof[0] = leaf0;
        proof[1] = node23;
    }

    function _proofForLeaf2() internal view returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        proof[0] = leaf3;
        proof[1] = node01;
    }

    function _proofForLeaf3() internal view returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        proof[0] = leaf2;
        proof[1] = node01;
    }

    /*//////////////////////////////////////////////////////////////
                      1. DEPOSIT & YIELD ACCRUAL
    //////////////////////////////////////////////////////////////*/

    function test_InitialDepositSetsPrincipalFloorAndZeroYield() public view {
        assertEq(mETH.balanceOf(address(vault)), 100 ether);
        assertEq(vault.principalFloorEth(), 105 ether);
        assertEq(vault.totalTreasuryEthValue(), 105 ether);
        assertEq(vault.accruedYieldEth(), 0);
        assertEq(vault.spendableYieldMETH(), 0);
    }

    function test_METHExchangeRateAccrualUnlocksYieldOnlySpend() public {
        // Simulate 1 year of Mantle mETH staking yield (~3.8% APY): 1.0500 -> 1.0900 ETH/mETH
        // Total value becomes 109.00 ETH -> 4.00 ETH accrued yield!
        oracle.updateExchangeRate(1_090_000_000_000_000_000);

        assertEq(vault.totalTreasuryEthValue(), 109 ether);
        assertEq(vault.accruedYieldEth(), 4 ether);

        // Exact spendable mETH = 100 - ceil(105e18 * 1e18 / 1.09e18)
        uint256 expectedMinMETH = oracle.ethToMETHCeil(105 ether);
        uint256 expectedSpendable = 100 ether - expectedMinMETH;
        assertEq(vault.spendableYieldMETH(), expectedSpendable);
        assertGt(expectedSpendable, 3.66 ether);

        // Agent spends 1.00 mETH (~1.09 ETH, within 2 ETH per-tx cap and 4 ETH accrued yield)
        uint256 spendMETH = 1 ether;
        bytes memory callData =
            abi.encodeWithSelector(MockDeFiRouter.settleApiInvoice.selector, keccak256("inv-001"), spendMETH);

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: address(router),
            amountMETH: spendMETH,
            callData: callData,
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf0(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 7,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        (bytes32 receiptId,) = vault.executeAsAgent(params);

        // Principal preserved, yield debited, router paid, nonce incremented, residual allowance == 0
        assertGe(vault.totalTreasuryEthValue(), vault.principalFloorEth());
        assertEq(mETH.balanceOf(address(router)), spendMETH);
        assertEq(mETH.allowance(address(vault), address(router)), 0);
        assertEq(vault.nonces(agent), 1);
        assertEq(vault.totalYieldSpentEth(), 1.09 ether);

        // EigenDA receipt anchored and queryable
        IEigenDAReceiptAnchor.EigenDAAuditReceipt memory r = anchor.getReceipt(receiptId);
        assertEq(r.vault, address(vault));
        assertEq(r.agent, agent);
        assertEq(r.nonce, 0);
        assertEq(r.eigenDABatchId, SAMPLE_EIGENDA_BATCH);
        assertEq(r.blobIndex, 7);
        assertEq(r.promptTraceHash, SAMPLE_PROMPT_TRACE);
        assertEq(r.mETHSpent, spendMETH);
        assertEq(r.ethValueSpent, 1.09 ether);
        assertEq(r.principalFloorEth, 105 ether);
        assertEq(anchor.totalReceipts(), 1);

        IEigenDAReceiptAnchor.EigenDAAuditReceipt memory byNonce =
            anchor.getReceiptByAgentNonce(address(vault), agent, 0);
        assertEq(byNonce.receiptId, receiptId);
    }

    function test_PromptInjectPrincipalDrainBlockedAtomically() public {
        // Accrue small yield: 1.0500 -> 1.0550 (0.50 ETH accrued yield)
        oracle.updateExchangeRate(1_055_000_000_000_000_000);
        uint256 spendable = vault.spendableYieldMETH();
        uint256 maliciousSpend = spendable + 1; // Even 1 wei into principal MUST revert!

        bytes memory callData =
            abi.encodeWithSelector(MockDeFiRouter.settleApiInvoice.selector, keccak256("prompt-inject"), maliciousSpend);

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: address(router),
            amountMETH: maliciousSpend,
            callData: callData,
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf0(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 1,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        uint256 expectedReqEth = oracle.mETHToETH(maliciousSpend);
        vm.expectRevert(
            abi.encodeWithSelector(
                MantleShieldYieldGuard.PrincipalProtectedError.selector,
                expectedReqEth,
                0.5 ether,
                105 ether
            )
        );
        vm.prank(agent);
        vault.executeAsAgent(params);

        // Treasury completely intact
        assertEq(mETH.balanceOf(address(vault)), 100 ether);
        assertEq(vault.nonces(agent), 0);
    }

    function test_ZeroYieldBlocksAnyYieldOnlyAgentSpend() public {
        // Rate unchanged (0 accrued yield) -> even 0.01 mETH spend blocked
        bytes memory callData =
            abi.encodeWithSelector(MockDeFiRouter.settleApiInvoice.selector, keccak256("inv-zero"), 0.01 ether);

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: address(router),
            amountMETH: 0.01 ether,
            callData: callData,
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf0(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 0,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        uint256 expectedReqEth = oracle.mETHToETH(0.01 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                MantleShieldYieldGuard.PrincipalProtectedError.selector,
                expectedReqEth,
                0,
                105 ether
            )
        );
        vm.prank(agent);
        vault.executeAsAgent(params);
    }

    /*//////////////////////////////////////////////////////////////
                    2. EIGENDA COMMITMENT RECEIPTS
    //////////////////////////////////////////////////////////////*/

    function test_MissingEigenDACommitmentRevertsWhenRequired() public {
        oracle.updateExchangeRate(1_090_000_000_000_000_000);

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 0.5 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: bytes32(0), // Missing EigenDA commitment!
            blobIndex: 0,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(MantleShieldYieldGuard.MissingEigenDACommitment.selector);
        vault.executeAsAgent(params);
    }

    function test_EigenDAAuditReceiptEventEmittedWithExactFields() public {
        oracle.updateExchangeRate(1_090_000_000_000_000_000);
        uint256 spendMETH = 0.5 ether;

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: spendMETH,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 42,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.expectEmit(false, true, true, true, address(anchor));
        emit IEigenDAReceiptAnchor.EigenDAAuditReceiptAnchored(
            bytes32(0),
            address(vault),
            agent,
            0,
            vendorRecipient,
            bytes4(0),
            uint128(spendMETH),
            uint128(oracle.mETHToETH(spendMETH)),
            SAMPLE_EIGENDA_BATCH,
            42,
            SAMPLE_PROMPT_TRACE
        );

        vm.prank(agent);
        vault.executeAsAgent(params);
        assertEq(mETH.balanceOf(vendorRecipient), spendMETH);
    }

    /*//////////////////////////////////////////////////////////////
                      3. MERKLE ALLOWLIST DEFENSE
    //////////////////////////////////////////////////////////////*/

    function test_MerkleAllowlistRejectsUnlistedTargetAndUnlistedSelector() public {
        oracle.updateExchangeRate(1_090_000_000_000_000_000);

        // Case A: Allowlisted target, UNLISTED selector (unapprovedSweep)
        bytes memory badSelectorData = abi.encodeWithSelector(MockDeFiRouter.unapprovedSweep.selector, 0.5 ether);
        MantleShieldYieldGuard.ExecuteParams memory p1 = MantleShieldYieldGuard.ExecuteParams({
            target: address(router),
            amountMETH: 0.5 ether,
            callData: badSelectorData,
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf0(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 2,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                MantleShieldYieldGuard.TargetSelectorNotAllowed.selector,
                address(router),
                MockDeFiRouter.unapprovedSweep.selector
            )
        );
        vault.executeAsAgent(p1);

        // Case B: Unlisted attacker address with direct transfer
        MantleShieldYieldGuard.ExecuteParams memory p2 = MantleShieldYieldGuard.ExecuteParams({
            target: attacker,
            amountMETH: 0.5 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 3,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(MantleShieldYieldGuard.TargetSelectorNotAllowed.selector, attacker, bytes4(0))
        );
        vault.executeAsAgent(p2);

        // Case C: Trying to target treasuryAsset directly is forbidden
        MantleShieldYieldGuard.ExecuteParams memory p3 = MantleShieldYieldGuard.ExecuteParams({
            target: address(mETH),
            amountMETH: 0.5 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 4,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MantleShieldYieldGuard.ForbiddenTarget.selector, address(mETH)));
        vault.executeAsAgent(p3);
    }

    /*//////////////////////////////////////////////////////////////
               4. PER-TX CAP & ROLLING 24H BUDGET + RESET
    //////////////////////////////////////////////////////////////*/

    function test_PerTxCapAndRolling24hBudgetWithWindowReset() public {
        // Accrue 10 ETH yield (1.0500 -> 1.1500) so principal is not the bottleneck
        oracle.updateExchangeRate(1_150_000_000_000_000_000);

        // Attempt 1.8 mETH = 2.07 ETH > 2.00 ETH per-tx cap -> reverts
        MantleShieldYieldGuard.ExecuteParams memory overTx = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 1.8 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 10,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(MantleShieldYieldGuard.PerTxCapExceeded.selector, 2.07 ether, PER_TX_CAP_ETH)
        );
        vault.executeAsAgent(overTx);

        // Execute 2 valid spends of 1.7 mETH each (1.955 ETH each -> total 3.91 ETH <= 5.00 ETH 24h cap)
        for (uint64 i = 0; i < 2; i++) {
            MantleShieldYieldGuard.ExecuteParams memory okParams = MantleShieldYieldGuard.ExecuteParams({
                target: vendorRecipient,
                amountMETH: 1.7 ether,
                callData: "",
                nonce: i,
                deadline: uint64(block.timestamp + 1 hours),
                merkleProof: _proofForLeaf2(),
                eigenDABatchId: keccak256(abi.encode("batch", i)),
                blobIndex: uint32(i),
                promptTraceHash: SAMPLE_PROMPT_TRACE
            });
            vm.prank(agent);
            vault.executeAsAgent(okParams);
        }

        assertEq(vault.remainingWindowBudgetEth(agent), 5 ether - 3.91 ether);

        // 3rd spend of 1.0 mETH (1.15 ETH) -> projected 5.06 ETH > 5.00 ETH 24h cap -> reverts
        MantleShieldYieldGuard.ExecuteParams memory over24h = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 1 ether,
            callData: "",
            nonce: 2,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: keccak256("batch-over-24h"),
            blobIndex: 99,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                MantleShieldYieldGuard.Rolling24hCapExceeded.selector, 5.06 ether, ROLLING_24H_CAP_ETH
            )
        );
        vault.executeAsAgent(over24h);

        // Warp forward 24 hours + refresh oracle heartbeat -> 24h rolling window resets automatically!
        vm.warp(block.timestamp + 24 hours);
        oracle.refreshHeartbeat();
        assertEq(vault.remainingWindowBudgetEth(agent), ROLLING_24H_CAP_ETH);

        over24h.deadline = uint64(block.timestamp + 1 hours);
        vm.prank(agent);
        vault.executeAsAgent(over24h);
        assertEq(vault.nonces(agent), 3);
        assertEq(vault.remainingWindowBudgetEth(agent), 5 ether - 1.15 ether);
    }

    /*//////////////////////////////////////////////////////////////
              5. EIP-712 SESSION SIG & REPLAY PROTECTION
    //////////////////////////////////////////////////////////////*/

    function test_EIP712RelayedExecutionAndMonotonicReplayProtection() public {
        oracle.updateExchangeRate(1_090_000_000_000_000_000);

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 0.5 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 5,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        bytes32 digest = vault.hashAgentExecution(agent, params);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(agentPk, digest);
        bytes memory sig = abi.encodePacked(r, s, v);

        // Anyone (e.g. Mantle gasless paymaster relayer) can submit the valid signed intent
        address relayer = makeAddr("mantleRelayer");
        vm.prank(relayer);
        vault.executeWithSessionSig(agent, params, sig);
        assertEq(mETH.balanceOf(vendorRecipient), 0.5 ether);
        assertEq(vault.nonces(agent), 1);

        // Replaying the exact same signature fails with InvalidNonce(1, 0)
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(MantleShieldYieldGuard.InvalidNonce.selector, 1, 0));
        vault.executeWithSessionSig(agent, params, sig);
    }

    /*//////////////////////////////////////////////////////////////
             6. GUARDIAN INSTANT FREEZE & COLD WITHDRAWAL
    //////////////////////////////////////////////////////////////*/

    function test_GuardianInstantFreezeAndOwnerColdWithdrawal() public {
        oracle.updateExchangeRate(1_090_000_000_000_000_000);

        // Stranger cannot freeze
        vm.prank(attacker);
        vm.expectRevert(MantleShieldYieldGuard.Unauthorized.selector);
        vault.freezeVault("spoof");

        // Guardian freezes entire vault instantaneously (0 timelock)
        vm.prank(guardian);
        vault.freezeVault("Prompt injection anomaly detected by watchdog");
        assertTrue(vault.vaultFrozen());

        // Agent execution immediately reverts with VaultFrozen
        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 0.5 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 6,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(MantleShieldYieldGuard.VaultFrozen.selector);
        vault.executeAsAgent(params);

        // Owner can STILL harvest yield OR evacuate 100% principal + yield to cold wallet while frozen!
        vault.coldWithdraw(coldWallet, 2 ether, false); // Harvest 2 mETH from 3.66 mETH accrued yield
        assertEq(mETH.balanceOf(coldWallet), 2 ether);
        assertEq(vault.principalFloorEth(), 105 ether);

        // Full emergency evacuation works immediately while frozen
        uint256 swept = vault.coldExitAll(coldWallet);
        assertEq(swept, 98 ether);
        assertEq(mETH.balanceOf(coldWallet), 100 ether);
        assertEq(mETH.balanceOf(address(vault)), 0);
        assertEq(vault.principalFloorEth(), 0);
    }

    function test_GuardianPerAgentFreezeIsolatesCompromisedAgent() public {
        oracle.updateExchangeRate(1_090_000_000_000_000_000);

        // Configure secondAgent with same policy
        vault.setAgentPolicy(
            secondAgent,
            MantleShieldYieldGuard.PolicyConfig({
                spendMode: MantleShieldYieldGuard.SpendMode.YIELD_ONLY,
                requireEigenDAAnchor: true,
                maxPrincipalDrawdownBps: 0,
                expiresAt: uint64(block.timestamp + 30 days),
                windowDuration: 24 hours,
                perTxCapEth: PER_TX_CAP_ETH,
                rolling24hCapEth: ROLLING_24H_CAP_ETH,
                allowlistRoot: allowlistRoot
            })
        );

        // Freeze only compromised `agent`
        vm.prank(guardian);
        vault.freezeAgent(agent, "Compromised prompt");

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 0.5 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 8,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MantleShieldYieldGuard.AgentFrozen.selector, agent));
        vault.executeAsAgent(params);

        // Uncompromised `secondAgent` continues operating seamlessly
        vm.prank(secondAgent);
        vault.executeAsAgent(params);
        assertEq(mETH.balanceOf(vendorRecipient), 0.5 ether);
    }

    /*//////////////////////////////////////////////////////////////
              7. YIELD_FIRST_CAPPED & USDC STANDARD MODE
    //////////////////////////////////////////////////////////////*/

    function test_YieldFirstCappedAndUsdcStandardModes() public {
        // Test YIELD_FIRST_CAPPED (allows up to 5% principal drawdown -> 99.75 ETH floor on 105 ETH principal)
        vault.setAgentPolicy(
            secondAgent,
            MantleShieldYieldGuard.PolicyConfig({
                spendMode: MantleShieldYieldGuard.SpendMode.YIELD_FIRST_CAPPED,
                requireEigenDAAnchor: true,
                maxPrincipalDrawdownBps: 500, // 5%
                expiresAt: uint64(block.timestamp + 30 days),
                windowDuration: 24 hours,
                perTxCapEth: 6 ether,
                rolling24hCapEth: 10 ether,
                allowlistRoot: allowlistRoot
            })
        );

        // At 0 yield (105 ETH), 5% drawdown = 5.25 ETH = 5.00 mETH allowed
        MantleShieldYieldGuard.ExecuteParams memory okDrawdown = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 5 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 11,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(secondAgent);
        vault.executeAsAgent(okDrawdown);
        assertEq(vault.totalTreasuryEthValue(), 99.75 ether);

        // Even 1 more wei breaches 95% protected principal floor -> reverts
        okDrawdown.amountMETH = 1;
        okDrawdown.nonce = 1;
        okDrawdown.eigenDABatchId = keccak256("batch-12");
        vm.prank(secondAgent);
        vm.expectRevert();
        vault.executeAsAgent(okDrawdown);

        // Also verify 6-decimal USDC treasury with STANDARD_BOUNDED mode
        MockMETH usdc = new MockMETH("USD Coin", "USDC", 6);
        METHExchangeRateOracle usdcOracle = new METHExchangeRateOracle(1e18, 6, false, owner);
        MantleShieldYieldGuard usdcVault =
            new MantleShieldYieldGuard(address(usdc), address(usdcOracle), address(anchor), guardian);

        usdc.mint(owner, 10_000e6);
        usdc.approve(address(usdcVault), type(uint256).max);
        usdcVault.depositPrincipal(10_000e6);
        assertEq(usdcVault.principalFloorEth(), 10_000e18);

        usdcVault.setAgentPolicy(
            agent,
            MantleShieldYieldGuard.PolicyConfig({
                spendMode: MantleShieldYieldGuard.SpendMode.STANDARD_BOUNDED,
                requireEigenDAAnchor: true,
                maxPrincipalDrawdownBps: 0,
                expiresAt: uint64(block.timestamp + 7 days),
                windowDuration: 24 hours,
                perTxCapEth: 500e18, // $500 per tx
                rolling24hCapEth: 2_000e18, // $2,000 per 24h
                allowlistRoot: allowlistRoot
            })
        );

        MantleShieldYieldGuard.ExecuteParams memory usdcSpend = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 250e6, // $250 USDC
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: keccak256("eigenda-usdc-batch"),
            blobIndex: 0,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        usdcVault.executeAsAgent(usdcSpend);
        assertEq(usdc.balanceOf(vendorRecipient), 250e6);
    }

    /*//////////////////////////////////////////////////////////////
              8. REENTRANCY, ORACLE STALENESS & EXPIRY
    //////////////////////////////////////////////////////////////*/

    function test_ReentrancyAndStaleOracleAndExpiryBlocked() public {
        oracle.updateExchangeRate(1_090_000_000_000_000_000);

        // Reentrancy attempt via allowlisted selector fails cleanly
        MantleShieldYieldGuard.ExecuteParams memory inner = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 0.1 ether,
            callData: "",
            nonce: 1,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: keccak256("reenter-inner"),
            blobIndex: 1,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        bytes memory attackData = abi.encodeWithSelector(MockDeFiRouter.attackReenter.selector, vault, inner);
        MantleShieldYieldGuard.ExecuteParams memory outer = MantleShieldYieldGuard.ExecuteParams({
            target: address(router),
            amountMETH: 0.1 ether,
            callData: attackData,
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf3(),
            eigenDABatchId: keccak256("reenter-outer"),
            blobIndex: 0,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                MantleShieldYieldGuard.TargetCallFailed.selector,
                address(router),
                MockDeFiRouter.attackReenter.selector,
                abi.encodeWithSelector(MantleShieldYieldGuard.ReentrancyDetected.selector)
            )
        );
        vault.executeAsAgent(outer);

        // Stale oracle beyond maxOracleAge (24h) reverts
        vm.warp(block.timestamp + 25 hours);
        MantleShieldYieldGuard.ExecuteParams memory staleCall = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: 0.1 ether,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: SAMPLE_EIGENDA_BATCH,
            blobIndex: 1,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vm.expectRevert();
        vault.executeAsAgent(staleCall);

        // Expired session reverts even with fresh oracle
        vm.warp(block.timestamp + 31 days);
        oracle.refreshHeartbeat();
        vm.prank(agent);
        vm.expectRevert();
        vault.executeAsAgent(staleCall);
    }

    /*//////////////////////////////////////////////////////////////
                     9. FUZZ TESTS (512 RUNS EACH)
    //////////////////////////////////////////////////////////////*/

    /// @notice Fuzz invariant: Under YIELD_ONLY mode, for ANY deposit, ANY mETH exchange-rate growth,
    ///         and ANY spend attempt, principalFloorEth can NEVER be breached by even 1 wei!
    function testFuzz_YieldOnlyPrincipalInvariant(
        uint96 depositMETH,
        uint16 rateIncreaseBps,
        uint96 spendAttemptMETH
    ) public {
        depositMETH = uint96(bound(depositMETH, 1 ether, 1_000_000 ether));
        rateIncreaseBps = uint16(bound(rateIncreaseBps, 0, 5_000)); // 0% to +50% accrued yield

        // Fresh isolated vault per fuzz run
        MockMETH fuzzToken = new MockMETH("Mantle Staked Ether", "mETH", 18);
        METHExchangeRateOracle fuzzOracle = new METHExchangeRateOracle(INIT_RATE, 18, true, owner);
        EigenDAReceiptAnchor fuzzAnchor = new EigenDAReceiptAnchor();
        MantleShieldYieldGuard fuzzVault =
            new MantleShieldYieldGuard(address(fuzzToken), address(fuzzOracle), address(fuzzAnchor), guardian);

        fuzzToken.mint(owner, depositMETH);
        fuzzToken.approve(address(fuzzVault), depositMETH);
        fuzzVault.depositPrincipal(depositMETH);

        uint256 floorEth = fuzzVault.principalFloorEth();

        // Allow very large tx/24h caps so Yield-Only Principal Protection is the sole binding guard
        fuzzVault.setAgentPolicy(
            agent,
            MantleShieldYieldGuard.PolicyConfig({
                spendMode: MantleShieldYieldGuard.SpendMode.YIELD_ONLY,
                requireEigenDAAnchor: true,
                maxPrincipalDrawdownBps: 0,
                expiresAt: uint64(block.timestamp + 365 days),
                windowDuration: 24 hours,
                perTxCapEth: type(uint128).max,
                rolling24hCapEth: type(uint128).max,
                allowlistRoot: allowlistRoot
            })
        );

        // Grow mETH exchange rate by `rateIncreaseBps`
        uint256 newRate = (INIT_RATE * (10_000 + uint256(rateIncreaseBps))) / 10_000;
        fuzzOracle.updateExchangeRate(newRate);

        uint256 maxSpendable = fuzzVault.spendableYieldMETH();
        spendAttemptMETH = uint96(bound(spendAttemptMETH, 1, depositMETH));

        MantleShieldYieldGuard.ExecuteParams memory params = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: spendAttemptMETH,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: keccak256(abi.encode("fuzz-batch", depositMETH, rateIncreaseBps, spendAttemptMETH)),
            blobIndex: uint32(rateIncreaseBps),
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        if (spendAttemptMETH <= maxSpendable) {
            vm.prank(agent);
            fuzzVault.executeAsAgent(params);

            // HARD INVARIANT: Remaining underlying ETH value is ALWAYS >= principalFloorEth
            assertGe(fuzzVault.totalTreasuryEthValue(), floorEth);
            assertEq(fuzzVault.principalFloorEth(), floorEth);
        } else {
            vm.prank(agent);
            vm.expectRevert();
            fuzzVault.executeAsAgent(params);

            // Balance completely untouched on blocked principal drain
            assertEq(fuzzToken.balanceOf(address(fuzzVault)), depositMETH);
            assertGe(fuzzVault.totalTreasuryEthValue(), floorEth);
        }
    }

    /// @notice Fuzz exact boundary: `spendableYieldMETH()` always succeeds and preserves principal,
    ///         while `spendableYieldMETH() + 1` ALWAYS reverts with PrincipalProtectedError!
    function testFuzz_ExactYieldBoundarySingleWeiPrecision(uint88 depositMETH, uint16 rateIncreaseBps) public {
        depositMETH = uint88(bound(depositMETH, 1 ether, 100_000 ether));
        rateIncreaseBps = uint16(bound(rateIncreaseBps, 10, 2_500)); // +0.10% to +25%

        MockMETH fuzzToken = new MockMETH("Mantle Staked Ether", "mETH", 18);
        METHExchangeRateOracle fuzzOracle = new METHExchangeRateOracle(INIT_RATE, 18, true, owner);
        EigenDAReceiptAnchor fuzzAnchor = new EigenDAReceiptAnchor();
        MantleShieldYieldGuard fuzzVault =
            new MantleShieldYieldGuard(address(fuzzToken), address(fuzzOracle), address(fuzzAnchor), guardian);

        fuzzToken.mint(owner, depositMETH);
        fuzzToken.approve(address(fuzzVault), depositMETH);
        fuzzVault.depositPrincipal(depositMETH);

        fuzzVault.setAgentPolicy(
            agent,
            MantleShieldYieldGuard.PolicyConfig({
                spendMode: MantleShieldYieldGuard.SpendMode.YIELD_ONLY,
                requireEigenDAAnchor: true,
                maxPrincipalDrawdownBps: 0,
                expiresAt: uint64(block.timestamp + 365 days),
                windowDuration: 24 hours,
                perTxCapEth: type(uint128).max,
                rolling24hCapEth: type(uint128).max,
                allowlistRoot: allowlistRoot
            })
        );

        uint256 newRate = (INIT_RATE * (10_000 + uint256(rateIncreaseBps))) / 10_000;
        fuzzOracle.updateExchangeRate(newRate);

        uint256 exactYieldMETH = fuzzVault.spendableYieldMETH();
        vm.assume(exactYieldMETH > 0);

        // 1 wei over exact yield MUST revert with PrincipalProtectedError
        MantleShieldYieldGuard.ExecuteParams memory overByOne = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: exactYieldMETH + 1,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: keccak256(abi.encode("over", depositMETH, rateIncreaseBps)),
            blobIndex: 0,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        uint256 overReqEth = fuzzOracle.mETHToETH(exactYieldMETH + 1);
        uint256 availYieldEth = fuzzVault.accruedYieldEth();
        uint256 floorEth = fuzzVault.principalFloorEth();

        vm.expectRevert(
            abi.encodeWithSelector(
                MantleShieldYieldGuard.PrincipalProtectedError.selector,
                overReqEth,
                availYieldEth,
                floorEth
            )
        );
        vm.prank(agent);
        fuzzVault.executeAsAgent(overByOne);

        // Exact yield succeeds and leaves principal 100% intact
        overByOne.amountMETH = exactYieldMETH;
        vm.prank(agent);
        fuzzVault.executeAsAgent(overByOne);

        assertGe(fuzzVault.totalTreasuryEthValue(), fuzzVault.principalFloorEth());
        assertEq(fuzzVault.spendableYieldMETH(), 0);
    }

    /// @notice Fuzz multi-step lifecycle: 4 consecutive rate accruals + partial yield spends never breach principalFloorEth.
    function testFuzz_MultiStepAccrualAndSpendSequence(
        uint80 depositMETH,
        uint16[4] memory stepBps,
        uint16[4] memory spendFractionBps
    ) public {
        depositMETH = uint80(bound(depositMETH, 5 ether, 50_000 ether));

        MockMETH fuzzToken = new MockMETH("Mantle Staked Ether", "mETH", 18);
        METHExchangeRateOracle fuzzOracle = new METHExchangeRateOracle(INIT_RATE, 18, true, owner);
        EigenDAReceiptAnchor fuzzAnchor = new EigenDAReceiptAnchor();
        MantleShieldYieldGuard fuzzVault =
            new MantleShieldYieldGuard(address(fuzzToken), address(fuzzOracle), address(fuzzAnchor), guardian);

        fuzzToken.mint(owner, depositMETH);
        fuzzToken.approve(address(fuzzVault), depositMETH);
        fuzzVault.depositPrincipal(depositMETH);
        uint256 floorEth = fuzzVault.principalFloorEth();

        fuzzVault.setAgentPolicy(
            agent,
            MantleShieldYieldGuard.PolicyConfig({
                spendMode: MantleShieldYieldGuard.SpendMode.YIELD_ONLY,
                requireEigenDAAnchor: true,
                maxPrincipalDrawdownBps: 0,
                expiresAt: uint64(block.timestamp + 365 days),
                windowDuration: 24 hours,
                perTxCapEth: type(uint128).max,
                rolling24hCapEth: type(uint128).max,
                allowlistRoot: allowlistRoot
            })
        );

        uint256 rate = INIT_RATE;
        uint64 nonce = 0;

        for (uint256 i = 0; i < 4; i++) {
            uint256 deltaBps = bound(stepBps[i], 5, 400); // +0.05% to +4% per epoch
            rate = (rate * (10_000 + deltaBps)) / 10_000;
            vm.warp(vm.getBlockTimestamp() + 12 hours);
            fuzzOracle.updateExchangeRate(rate);

            uint256 spendable = fuzzVault.spendableYieldMETH();
            uint256 frac = bound(spendFractionBps[i], 1, 10_000);
            uint256 spendAmt = (spendable * frac) / 10_000;
            if (spendAmt == 0) continue;

            MantleShieldYieldGuard.ExecuteParams memory p = MantleShieldYieldGuard.ExecuteParams({
                target: vendorRecipient,
                amountMETH: spendAmt,
                callData: "",
                nonce: nonce,
                deadline: uint64(vm.getBlockTimestamp() + 1 hours),
                merkleProof: _proofForLeaf2(),
                eigenDABatchId: keccak256(abi.encode("seq", depositMETH, i, nonce)),
                blobIndex: uint32(i),
                promptTraceHash: SAMPLE_PROMPT_TRACE
            });

            vm.prank(agent);
            fuzzVault.executeAsAgent(p);
            nonce++;

            // Principal floor mathematically preserved after EVERY single step
            assertGe(fuzzVault.totalTreasuryEthValue(), floorEth);
            assertEq(fuzzVault.principalFloorEth(), floorEth);
        }
    }

    /// @notice Fuzz rolling 24h budget enforcement & automatic window reset across arbitrary caps & warps.
    function testFuzz_Rolling24hBudgetEnforcement(
        uint64 tx1METH,
        uint64 tx2METH,
        uint32 warpSeconds
    ) public {
        // Grow rate generously so yield > 10 ETH
        oracle.updateExchangeRate(1_200_000_000_000_000_000); // 1.20 ETH/mETH -> 15 ETH yield

        tx1METH = uint64(bound(tx1METH, 0.01 ether, 1.5 ether)); // 0.012 to 1.80 ETH (<= 2 ETH perTxCap)
        tx2METH = uint64(bound(tx2METH, 0.01 ether, 1.5 ether));
        warpSeconds = uint32(bound(warpSeconds, 1, 48 hours));

        // Execute tx1
        MantleShieldYieldGuard.ExecuteParams memory p1 = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: tx1METH,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 72 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: keccak256(abi.encode("w1", tx1METH)),
            blobIndex: 1,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vault.executeAsAgent(p1);

        // Warp and refresh oracle
        vm.warp(block.timestamp + warpSeconds);
        oracle.refreshHeartbeat();

        // Execute tx2 with tighter rolling cap check (configure rolling cap = 2.5 ETH on secondAgent or use agent's 5 ETH cap)
        uint256 eth1 = oracle.mETHToETH(tx1METH);
        uint256 eth2 = oracle.mETHToETH(tx2METH);

        MantleShieldYieldGuard.ExecuteParams memory p2 = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: tx2METH,
            callData: "",
            nonce: 1,
            deadline: uint64(block.timestamp + 72 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: keccak256(abi.encode("w2", tx2METH, warpSeconds)),
            blobIndex: 2,
            promptTraceHash: SAMPLE_PROMPT_TRACE
        });

        vm.prank(agent);
        vault.executeAsAgent(p2);

        if (warpSeconds >= 24 hours) {
            assertEq(vault.remainingWindowBudgetEth(agent), ROLLING_24H_CAP_ETH - eth2);
        } else {
            assertEq(vault.remainingWindowBudgetEth(agent), ROLLING_24H_CAP_ETH - (eth1 + eth2));
        }
        assertGe(vault.totalTreasuryEthValue(), vault.principalFloorEth());
    }

    /// @notice Fuzz EigenDA commitment proof anchoring uniqueness and query integrity.
    function testFuzz_EigenDAReceiptAnchoring(
        bytes32 batchId,
        uint32 blobIndex,
        bytes32 traceHash,
        uint64 spendMETH
    ) public {
        vm.assume(batchId != bytes32(0));
        oracle.updateExchangeRate(1_100_000_000_000_000_000); // 5 ETH yield
        spendMETH = uint64(bound(spendMETH, 1e12, 1.5 ether)); // <= 1.65 ETH

        MantleShieldYieldGuard.ExecuteParams memory p = MantleShieldYieldGuard.ExecuteParams({
            target: vendorRecipient,
            amountMETH: spendMETH,
            callData: "",
            nonce: 0,
            deadline: uint64(block.timestamp + 1 hours),
            merkleProof: _proofForLeaf2(),
            eigenDABatchId: batchId,
            blobIndex: blobIndex,
            promptTraceHash: traceHash
        });

        vm.prank(agent);
        (bytes32 receiptId,) = vault.executeAsAgent(p);

        IEigenDAReceiptAnchor.EigenDAAuditReceipt memory rec = anchor.getReceipt(receiptId);
        assertEq(rec.eigenDABatchId, batchId);
        assertEq(rec.blobIndex, blobIndex);
        assertEq(rec.promptTraceHash, traceHash);
        assertEq(rec.mETHSpent, spendMETH);
        assertEq(rec.ethValueSpent, oracle.mETHToETH(spendMETH));
        assertGe(vault.totalTreasuryEthValue(), vault.principalFloorEth());
    }
}
