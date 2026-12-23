// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Minimal} from "./interfaces/IERC20Minimal.sol";
import {IMETHRateOracle} from "./interfaces/IMETHRateOracle.sol";
import {IEigenDAReceiptAnchor} from "./interfaces/IEigenDAReceiptAnchor.sol";
import {MerkleProofLib} from "./libraries/MerkleProofLib.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";

/// @title MantleShieldYieldGuard
/// @notice Mantle-native mETH Yield-Bearing AI Agent Treasury & Scoped Spend-Policy Firewall.
/// @dev Holds Mantle mETH (or cmETH / USDC) accruing native liquid staking yield via `mETHToETH`
///      exchange-rate growth while delegating bounded session keys to autonomous AI agents:
///      - Yield-Only Mode: mathematically locks principal (`principalFloorEth`) so compromised AI agents
///        can ONLY spend accrued yield (principal invasion reverts atomically with `PrincipalProtectedError`).
///      - Per-tx cap & rolling 24h cap with automatic window reset.
///      - `(target, selector)` Merkle allowlist verification.
///      - Monotonic per-agent replay nonce + EIP-712 session-key signature support.
///      - Mantle EigenDA commitment proof anchor (`eigenDABatchId` + `blobIndex` + `promptTraceHash`).
///      - Guardian instant freeze (zero timelock) & owner cold withdrawal (never blocked by freeze).
contract MantleShieldYieldGuard {
    using SafeTransferLib for IERC20Minimal;

    /*//////////////////////////////////////////////////////////////
                                 TYPES
    //////////////////////////////////////////////////////////////*/

    enum SpendMode {
        YIELD_ONLY,
        YIELD_FIRST_CAPPED,
        STANDARD_BOUNDED
    }

    struct AgentPolicy {
        bool active;
        SpendMode spendMode;
        bool requireEigenDAAnchor;
        uint16 maxPrincipalDrawdownBps; // Only used in YIELD_FIRST_CAPPED (0..5000 bps)
        uint64 expiresAt;
        uint64 windowDuration; // Default 86400s (24h)
        uint64 windowStart;
        uint128 perTxCapEth; // Max ETH-equivalent value per tx
        uint128 rolling24hCapEth; // Max ETH-equivalent value per rolling window
        uint128 windowSpentEth; // ETH-equivalent value spent in current window
        bytes32 allowlistRoot; // Merkle root of keccak256(abi.encodePacked(target, selector))
    }

    struct PolicyConfig {
        SpendMode spendMode;
        bool requireEigenDAAnchor;
        uint16 maxPrincipalDrawdownBps;
        uint64 expiresAt;
        uint64 windowDuration;
        uint128 perTxCapEth;
        uint128 rolling24hCapEth;
        bytes32 allowlistRoot;
    }

    struct ExecuteParams {
        address target;
        uint256 amountMETH;
        bytes callData;
        uint64 nonce;
        uint64 deadline;
        bytes32[] merkleProof;
        bytes32 eigenDABatchId;
        uint32 blobIndex;
        bytes32 promptTraceHash;
    }

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    error Unauthorized();
    error ZeroAddress();
    error ZeroAmount();
    error InvalidPolicyConfig();
    error VaultFrozen();
    error AgentFrozen(address agent);
    error PolicyNotActive(address agent);
    error SessionExpired(uint64 expiresAt, uint256 currentTime);
    error SignatureDeadlineExpired(uint64 deadline, uint256 currentTime);
    error InvalidSignature();
    error InvalidNonce(uint64 expected, uint64 provided);
    error StaleOracleRate(uint64 lastUpdatedAt, uint64 maxOracleAge, uint256 currentTime);
    error MissingEigenDACommitment();
    error InvalidCallData();
    error ForbiddenTarget(address target);
    error TargetSelectorNotAllowed(address target, bytes4 selector);
    error InsufficientTreasuryBalance(uint256 requested, uint256 available);
    error PerTxCapExceeded(uint256 requestedEth, uint256 perTxCapEth);
    error Rolling24hCapExceeded(uint256 projectedSpentEth, uint256 rolling24hCapEth);
    error PrincipalProtectedError(
        uint256 requestedEthValue, uint256 availableYieldEth, uint256 protectedPrincipalFloorEth
    );
    error UnexpectedSpendOverflow(uint256 actualSpentMETH, uint256 approvedMETH);
    error TargetCallFailed(address target, bytes4 selector, bytes revertData);
    error ReentrancyDetected();

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    event PrincipalDeposited(
        address indexed depositor, uint256 mETHAmount, uint256 ethPrincipalAdded, uint256 newPrincipalFloorEth
    );
    event YieldBufferToppedUp(address indexed donor, uint256 mETHAmount, uint256 ethValueAdded);
    event ColdWithdrawalExecuted(
        address indexed to, uint256 mETHAmount, uint256 ethValue, bool principalReduced, uint256 newPrincipalFloorEth
    );
    event AgentPolicyConfigured(
        address indexed agent,
        SpendMode spendMode,
        uint128 perTxCapEth,
        uint128 rolling24hCapEth,
        uint64 expiresAt,
        bytes32 allowlistRoot,
        bool requireEigenDAAnchor
    );
    event AgentPolicyRevoked(address indexed agent);
    event AgentPaymentExecuted(
        address indexed agent,
        uint64 indexed nonce,
        address indexed target,
        bytes4 selector,
        uint256 mETHSpent,
        uint256 ethValueSpent,
        uint256 yieldRemainingEth,
        bytes32 eigenDABatchId,
        uint32 blobIndex,
        bytes32 receiptId
    );
    event VaultFreezeUpdated(bool frozen, address indexed actor, string reason);
    event AgentFreezeUpdated(address indexed agent, bool frozen, address indexed actor, string reason);
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);
    event RateOracleUpdated(address indexed oldOracle, address indexed newOracle);
    event MaxOracleAgeUpdated(uint64 oldMaxAge, uint64 newMaxAge);
    event OwnershipTransferStarted(address indexed currentOwner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    uint16 public constant BPS_DENOMINATOR = 10_000;
    uint16 public constant MAX_DRAWDOWN_CAP_BPS = 5_000; // Even in YIELD_FIRST_CAPPED, >=50% principal always protected
    uint64 public constant DEFAULT_WINDOW_DURATION = 86_400; // 24 hours
    uint64 public constant DEFAULT_MAX_ORACLE_AGE = 86_400; // 24 hours

    bytes32 public constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 public constant AGENT_EXECUTION_TYPEHASH = keccak256(
        "AgentExecution(address agent,address target,uint256 amountMETH,bytes32 callDataHash,uint64 nonce,uint64 deadline,bytes32 eigenDABatchId,uint32 blobIndex,bytes32 promptTraceHash)"
    );
    bytes32 private constant NAME_HASH = keccak256("MantleShieldYieldGuard");
    bytes32 private constant VERSION_HASH = keccak256("1");

    /*//////////////////////////////////////////////////////////////
                                STORAGE
    //////////////////////////////////////////////////////////////*/

    IERC20Minimal public immutable treasuryAsset;
    IEigenDAReceiptAnchor public immutable eigenDAAnchor;

    IMETHRateOracle public rateOracle;
    address public owner;
    address public pendingOwner;
    address public guardian;

    uint64 public maxOracleAge;
    bool public vaultFrozen;

    uint256 public principalFloorEth;
    uint256 public totalYieldSpentEth;
    uint256 public totalPrincipalDepositedMETH;

    uint256 private _reentrancyLock;

    mapping(address => AgentPolicy) public agentPolicies;
    mapping(address => uint64) public nonces;
    mapping(address => bool) public agentFrozen;

    /*//////////////////////////////////////////////////////////////
                               MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyGuardianOrOwner() {
        if (msg.sender != guardian && msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier nonReentrant() {
        if (_reentrancyLock == 2) revert ReentrancyDetected();
        _reentrancyLock = 2;
        _;
        _reentrancyLock = 1;
    }

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(
        address _treasuryAsset,
        address _rateOracle,
        address _eigenDAAnchor,
        address _guardian
    ) {
        if (
            _treasuryAsset == address(0) || _rateOracle == address(0) || _eigenDAAnchor == address(0)
                || _guardian == address(0)
        ) {
            revert ZeroAddress();
        }

        treasuryAsset = IERC20Minimal(_treasuryAsset);
        rateOracle = IMETHRateOracle(_rateOracle);
        eigenDAAnchor = IEigenDAReceiptAnchor(_eigenDAAnchor);

        owner = msg.sender;
        guardian = _guardian;
        maxOracleAge = DEFAULT_MAX_ORACLE_AGE;
        _reentrancyLock = 1;
    }

    /*//////////////////////////////////////////////////////////////
                          TREASURY ACCOUNTING
    //////////////////////////////////////////////////////////////*/

    /// @notice Owner deposits mETH (or cmETH / USDC) principal into the yield-bearing treasury.
    /// @dev Anchors the deposited underlying ETH value into `principalFloorEth`.
    function depositPrincipal(uint256 mETHAmount) external onlyOwner nonReentrant {
        if (mETHAmount == 0) revert ZeroAmount();
        _requireFreshOracle();

        uint256 balBefore = treasuryAsset.balanceOf(address(this));
        treasuryAsset.safeTransferFrom(msg.sender, address(this), mETHAmount);
        uint256 received = treasuryAsset.balanceOf(address(this)) - balBefore;
        if (received == 0) revert ZeroAmount();

        uint256 addedEth = rateOracle.mETHToETH(received);
        principalFloorEth += addedEth;
        totalPrincipalDepositedMETH += received;

        emit PrincipalDeposited(msg.sender, received, addedEth, principalFloorEth);
    }

    /// @notice Adds extra yield buffer without increasing `principalFloorEth` (e.g. ecosystem MNT->mETH reward rebate).
    function topUpYieldBuffer(uint256 mETHAmount) external nonReentrant {
        if (mETHAmount == 0) revert ZeroAmount();
        _requireFreshOracle();

        uint256 balBefore = treasuryAsset.balanceOf(address(this));
        treasuryAsset.safeTransferFrom(msg.sender, address(this), mETHAmount);
        uint256 received = treasuryAsset.balanceOf(address(this)) - balBefore;
        if (received == 0) revert ZeroAmount();

        uint256 addedEth = rateOracle.mETHToETH(received);
        emit YieldBufferToppedUp(msg.sender, received, addedEth);
    }

    /// @notice Owner cold withdrawal — ALWAYS available even while vault is frozen by guardian!
    /// @param to Cold wallet destination address.
    /// @param mETHAmount Amount of treasury token to withdraw.
    /// @param reducePrincipalFloor If true, reduces `principalFloorEth` by withdrawn ETH value;
    ///        if false, acts as yield-only harvest and enforces remaining ETH value >= `principalFloorEth`.
    function coldWithdraw(address to, uint256 mETHAmount, bool reducePrincipalFloor) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (mETHAmount == 0) revert ZeroAmount();

        uint256 balanceBefore = treasuryAsset.balanceOf(address(this));
        if (mETHAmount > balanceBefore) {
            revert InsufficientTreasuryBalance(mETHAmount, balanceBefore);
        }

        uint256 ethValue = rateOracle.mETHToETH(mETHAmount);
        treasuryAsset.safeTransfer(to, mETHAmount);
        uint256 balanceAfter = treasuryAsset.balanceOf(address(this));
        uint256 postEthValue = rateOracle.mETHToETH(balanceAfter);

        if (reducePrincipalFloor) {
            principalFloorEth = ethValue >= principalFloorEth ? 0 : principalFloorEth - ethValue;
        } else {
            if (postEthValue < principalFloorEth) {
                uint256 availYield = rateOracle.mETHToETH(balanceBefore) > principalFloorEth
                    ? rateOracle.mETHToETH(balanceBefore) - principalFloorEth
                    : 0;
                revert PrincipalProtectedError(ethValue, availYield, principalFloorEth);
            }
        }

        emit ColdWithdrawalExecuted(to, mETHAmount, ethValue, reducePrincipalFloor, principalFloorEth);
    }

    /// @notice Emergency 1-call owner evacuation of 100% of treasury balance (works even when frozen or oracle stale).
    function coldExitAll(address to) external onlyOwner nonReentrant returns (uint256 sweptMETH) {
        if (to == address(0)) revert ZeroAddress();
        sweptMETH = treasuryAsset.balanceOf(address(this));
        if (sweptMETH == 0) revert ZeroAmount();

        uint256 ethValue = rateOracle.mETHToETH(sweptMETH);
        principalFloorEth = 0;
        treasuryAsset.safeTransfer(to, sweptMETH);

        emit ColdWithdrawalExecuted(to, sweptMETH, ethValue, true, 0);
    }

    /*//////////////////////////////////////////////////////////////
                          POLICY MANAGEMENT
    //////////////////////////////////////////////////////////////*/

    /// @notice Configures or updates a bounded session-key spend policy for an AI agent.
    function setAgentPolicy(address agent, PolicyConfig calldata cfg) external onlyOwner {
        if (agent == address(0)) revert ZeroAddress();
        if (cfg.perTxCapEth == 0 || cfg.rolling24hCapEth == 0 || cfg.perTxCapEth > cfg.rolling24hCapEth) {
            revert InvalidPolicyConfig();
        }
        if (cfg.expiresAt <= block.timestamp) revert InvalidPolicyConfig();
        if (cfg.allowlistRoot == bytes32(0)) revert InvalidPolicyConfig();
        if (cfg.spendMode == SpendMode.YIELD_ONLY && cfg.maxPrincipalDrawdownBps != 0) {
            revert InvalidPolicyConfig();
        }
        if (cfg.spendMode == SpendMode.YIELD_FIRST_CAPPED && cfg.maxPrincipalDrawdownBps > MAX_DRAWDOWN_CAP_BPS) {
            revert InvalidPolicyConfig();
        }

        uint64 duration = cfg.windowDuration == 0 ? DEFAULT_WINDOW_DURATION : cfg.windowDuration;

        AgentPolicy storage p = agentPolicies[agent];
        p.active = true;
        p.spendMode = cfg.spendMode;
        p.requireEigenDAAnchor = cfg.requireEigenDAAnchor;
        p.maxPrincipalDrawdownBps = cfg.maxPrincipalDrawdownBps;
        p.expiresAt = cfg.expiresAt;
        p.windowDuration = duration;
        if (p.windowStart == 0) {
            p.windowStart = uint64(block.timestamp);
        }
        p.perTxCapEth = cfg.perTxCapEth;
        p.rolling24hCapEth = cfg.rolling24hCapEth;
        p.allowlistRoot = cfg.allowlistRoot;

        emit AgentPolicyConfigured(
            agent,
            cfg.spendMode,
            cfg.perTxCapEth,
            cfg.rolling24hCapEth,
            cfg.expiresAt,
            cfg.allowlistRoot,
            cfg.requireEigenDAAnchor
        );
    }

    /// @notice Revokes an AI agent session key immediately.
    function revokeAgentPolicy(address agent) external onlyOwner {
        agentPolicies[agent].active = false;
        emit AgentPolicyRevoked(agent);
    }

    /*//////////////////////////////////////////////////////////////
                        GUARDIAN & GOVERNANCE
    //////////////////////////////////////////////////////////////*/

    /// @notice Instant zero-timelock freeze of all autonomous agent executions (never blocks coldWithdraw).
    function freezeVault(string calldata reason) external onlyGuardianOrOwner {
        vaultFrozen = true;
        emit VaultFreezeUpdated(true, msg.sender, reason);
    }

    /// @notice Only owner may unfreeze the vault after incident triage.
    function unfreezeVault(string calldata reason) external onlyOwner {
        vaultFrozen = false;
        emit VaultFreezeUpdated(false, msg.sender, reason);
    }

    /// @notice Instant freeze of a single misbehaving AI agent without disrupting other agents.
    function freezeAgent(address agent, string calldata reason) external onlyGuardianOrOwner {
        agentFrozen[agent] = true;
        emit AgentFreezeUpdated(agent, true, msg.sender, reason);
    }

    function unfreezeAgent(address agent, string calldata reason) external onlyOwner {
        agentFrozen[agent] = false;
        emit AgentFreezeUpdated(agent, false, msg.sender, reason);
    }

    function setGuardian(address newGuardian) external onlyOwner {
        if (newGuardian == address(0)) revert ZeroAddress();
        address old = guardian;
        guardian = newGuardian;
        emit GuardianUpdated(old, newGuardian);
    }

    function setRateOracle(address newOracle) external onlyOwner {
        if (newOracle == address(0)) revert ZeroAddress();
        address old = address(rateOracle);
        rateOracle = IMETHRateOracle(newOracle);
        emit RateOracleUpdated(old, newOracle);
    }

    function setMaxOracleAge(uint64 newMaxAge) external onlyOwner {
        if (newMaxAge == 0) revert InvalidPolicyConfig();
        uint64 old = maxOracleAge;
        maxOracleAge = newMaxAge;
        emit MaxOracleAgeUpdated(old, newMaxAge);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        address prev = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnershipTransferred(prev, owner);
    }

    /*//////////////////////////////////////////////////////////////
                         AGENT EXECUTION PATHS
    //////////////////////////////////////////////////////////////*/

    /// @notice Direct execution by a delegated AI agent session key (`msg.sender == agent`).
    function executeAsAgent(ExecuteParams calldata params)
        external
        nonReentrant
        returns (bytes32 receiptId, bytes memory callReturnData)
    {
        return _execute(msg.sender, params);
    }

    /// @notice Relayed / gasless EIP-712 execution signed by a delegated AI agent session key.
    function executeWithSessionSig(address agent, ExecuteParams calldata params, bytes calldata signature)
        external
        nonReentrant
        returns (bytes32 receiptId, bytes memory callReturnData)
    {
        if (block.timestamp > params.deadline) {
            revert SignatureDeadlineExpired(params.deadline, block.timestamp);
        }
        bytes32 digest = hashAgentExecution(agent, params);
        address recovered = _recoverSigner(digest, signature);
        if (recovered == address(0) || recovered != agent) {
            revert InvalidSignature();
        }
        return _execute(agent, params);
    }

    /*//////////////////////////////////////////////////////////////
                             VIEW HELPERS
    //////////////////////////////////////////////////////////////*/

    function domainSeparator() public view returns (bytes32) {
        return keccak256(
            abi.encode(EIP712_DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this))
        );
    }

    function hashAgentExecution(address agent, ExecuteParams calldata params) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                AGENT_EXECUTION_TYPEHASH,
                agent,
                params.target,
                params.amountMETH,
                keccak256(params.callData),
                params.nonce,
                params.deadline,
                params.eigenDABatchId,
                params.blobIndex,
                params.promptTraceHash
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
    }

    /// @notice Current total ETH-equivalent value of all mETH held by the treasury.
    function totalTreasuryEthValue() public view returns (uint256) {
        return rateOracle.mETHToETH(treasuryAsset.balanceOf(address(this)));
    }

    /// @notice Current accrued ETH yield above `principalFloorEth`.
    function accruedYieldEth() public view returns (uint256) {
        uint256 totalEth = totalTreasuryEthValue();
        return totalEth > principalFloorEth ? totalEth - principalFloorEth : 0;
    }

    /// @notice Exact maximum mETH tokens spendable in YIELD_ONLY mode without reducing remaining ETH value
    ///         below `principalFloorEth` by even 1 wei.
    function spendableYieldMETH() public view returns (uint256) {
        uint256 bal = treasuryAsset.balanceOf(address(this));
        uint256 minPrincipalMETH = rateOracle.ethToMETHCeil(principalFloorEth);
        return bal > minPrincipalMETH ? bal - minPrincipalMETH : 0;
    }

    /// @notice Remaining ETH budget for `agent` in the current 24h rolling window (accounting for window reset).
    function remainingWindowBudgetEth(address agent) external view returns (uint256) {
        AgentPolicy storage p = agentPolicies[agent];
        if (!p.active) return 0;
        if (block.timestamp >= uint256(p.windowStart) + uint256(p.windowDuration)) {
            return p.rolling24hCapEth;
        }
        return p.rolling24hCapEth > p.windowSpentEth ? p.rolling24hCapEth - p.windowSpentEth : 0;
    }

    /*//////////////////////////////////////////////////////////////
                           INTERNAL EXECUTION
    //////////////////////////////////////////////////////////////*/

    function _execute(address agent, ExecuteParams calldata params)
        internal
        returns (bytes32 receiptId, bytes memory callReturnData)
    {
        // 1. Freeze & policy validity checks
        if (vaultFrozen) revert VaultFrozen();
        if (agentFrozen[agent]) revert AgentFrozen(agent);

        AgentPolicy storage policy = agentPolicies[agent];
        if (!policy.active) revert PolicyNotActive(agent);
        if (block.timestamp > policy.expiresAt) revert SessionExpired(policy.expiresAt, block.timestamp);

        // 2. Monotonic replay nonce
        uint64 expectedNonce = nonces[agent];
        if (params.nonce != expectedNonce) revert InvalidNonce(expectedNonce, params.nonce);
        unchecked {
            nonces[agent] = expectedNonce + 1;
        }

        // 3. Oracle freshness & EigenDA commitment presence
        _requireFreshOracle();
        if (policy.requireEigenDAAnchor && params.eigenDABatchId == bytes32(0)) {
            revert MissingEigenDACommitment();
        }

        // 4. Target & selector Merkle allowlist verification
        if (params.target == address(0) || params.target == address(this) || params.target == address(treasuryAsset)) {
            revert ForbiddenTarget(params.target);
        }

        bytes4 selector;
        if (params.callData.length == 0) {
            selector = bytes4(0);
        } else if (params.callData.length >= 4) {
            selector = bytes4(params.callData[:4]);
        } else {
            revert InvalidCallData();
        }

        bytes32 leaf = MerkleProofLib.computeLeaf(params.target, selector);
        if (!MerkleProofLib.verify(params.merkleProof, policy.allowlistRoot, leaf)) {
            revert TargetSelectorNotAllowed(params.target, selector);
        }

        // 5. Amount, per-tx cap, and rolling 24h window budget
        if (params.amountMETH == 0) revert ZeroAmount();
        uint256 balanceBefore = treasuryAsset.balanceOf(address(this));
        if (params.amountMETH > balanceBefore) {
            revert InsufficientTreasuryBalance(params.amountMETH, balanceBefore);
        }

        uint256 requestedEth = rateOracle.mETHToETH(params.amountMETH);
        if (requestedEth > policy.perTxCapEth) {
            revert PerTxCapExceeded(requestedEth, policy.perTxCapEth);
        }

        if (block.timestamp >= uint256(policy.windowStart) + uint256(policy.windowDuration)) {
            policy.windowStart = uint64(block.timestamp);
            policy.windowSpentEth = 0;
        }
        uint256 projectedWindowEth = uint256(policy.windowSpentEth) + requestedEth;
        if (projectedWindowEth > policy.rolling24hCapEth) {
            revert Rolling24hCapExceeded(projectedWindowEth, policy.rolling24hCapEth);
        }

        // 6. Pre-execution Yield-Only / Yield-First principal protection
        uint256 preTotalEth = rateOracle.mETHToETH(balanceBefore);
        uint256 availYieldEth = preTotalEth > principalFloorEth ? preTotalEth - principalFloorEth : 0;
        uint256 protectedFloorEth = _protectedFloorEth(policy);

        if (policy.spendMode != SpendMode.STANDARD_BOUNDED) {
            uint256 minRequiredMETH = rateOracle.ethToMETHCeil(protectedFloorEth);
            uint256 maxSpendableMETH = balanceBefore > minRequiredMETH ? balanceBefore - minRequiredMETH : 0;
            if (params.amountMETH > maxSpendableMETH) {
                uint256 availAboveFloorEth =
                    preTotalEth > protectedFloorEth ? preTotalEth - protectedFloorEth : 0;
                revert PrincipalProtectedError(requestedEth, availAboveFloorEth, protectedFloorEth);
            }
        }

        // 7. Scoped execution (direct transfer or exact-allowance contract call with immediate reset)
        if (params.callData.length == 0) {
            treasuryAsset.safeTransfer(params.target, params.amountMETH);
        } else {
            treasuryAsset.safeApprove(params.target, 0);
            treasuryAsset.safeApprove(params.target, params.amountMETH);

            bool ok;
            (ok, callReturnData) = params.target.call(params.callData);

            // Always reset residual allowance to zero immediately
            treasuryAsset.safeApprove(params.target, 0);
            if (!ok) {
                revert TargetCallFailed(params.target, selector, callReturnData);
            }
        }

        // 8. Post-execution balance delta & mathematical principal floor invariant
        uint256 balanceAfter = treasuryAsset.balanceOf(address(this));
        uint256 actualSpentMETH = balanceBefore > balanceAfter ? balanceBefore - balanceAfter : 0;
        if (actualSpentMETH > params.amountMETH) {
            revert UnexpectedSpendOverflow(actualSpentMETH, params.amountMETH);
        }

        uint256 actualEthSpent = rateOracle.mETHToETH(actualSpentMETH);
        uint256 postTotalEth = rateOracle.mETHToETH(balanceAfter);

        if (policy.spendMode != SpendMode.STANDARD_BOUNDED && postTotalEth < protectedFloorEth) {
            revert PrincipalProtectedError(actualEthSpent, availYieldEth, protectedFloorEth);
        }

        // Update rolling window budget and cumulative yield spent metrics
        policy.windowSpentEth += uint128(actualEthSpent);
        uint256 yieldPortion = actualEthSpent <= availYieldEth ? actualEthSpent : availYieldEth;
        totalYieldSpentEth += yieldPortion;

        uint256 yieldRemainingEth = postTotalEth > principalFloorEth ? postTotalEth - principalFloorEth : 0;

        // 9. Anchor EigenDA commitment proof receipt on-chain
        if (params.eigenDABatchId != bytes32(0)) {
            receiptId = eigenDAAnchor.anchorReceipt(
                IEigenDAReceiptAnchor.AnchorParams({
                    agent: agent,
                    nonce: params.nonce,
                    target: params.target,
                    selector: selector,
                    mETHSpent: uint128(actualSpentMETH),
                    ethValueSpent: uint128(actualEthSpent),
                    principalFloorEth: uint128(principalFloorEth),
                    yieldRemainingEth: uint128(yieldRemainingEth),
                    eigenDABatchId: params.eigenDABatchId,
                    blobIndex: params.blobIndex,
                    promptTraceHash: params.promptTraceHash
                })
            );
        }

        emit AgentPaymentExecuted(
            agent,
            params.nonce,
            params.target,
            selector,
            actualSpentMETH,
            actualEthSpent,
            yieldRemainingEth,
            params.eigenDABatchId,
            params.blobIndex,
            receiptId
        );
    }

    function _protectedFloorEth(AgentPolicy storage policy) internal view returns (uint256) {
        if (policy.spendMode == SpendMode.YIELD_ONLY) {
            return principalFloorEth;
        }
        if (policy.spendMode == SpendMode.YIELD_FIRST_CAPPED) {
            return (principalFloorEth * (BPS_DENOMINATOR - policy.maxPrincipalDrawdownBps)) / BPS_DENOMINATOR;
        }
        return 0;
    }

    function _requireFreshOracle() internal view {
        uint64 updatedAt = rateOracle.lastUpdatedAt();
        if (block.timestamp > updatedAt && block.timestamp - updatedAt > maxOracleAge) {
            revert StaleOracleRate(updatedAt, maxOracleAge, block.timestamp);
        }
    }

    function _recoverSigner(bytes32 digest, bytes calldata signature) internal pure returns (address) {
        if (signature.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        // Reject malleable upper-half s values per EIP-2
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
            return address(0);
        }
        return ecrecover(digest, v, r, s);
    }
}
