// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IEigenDAReceiptAnchor
/// @notice On-chain audit receipt registry anchoring Mantle EigenDA commitment proofs
///         (eigenDABatchId + blobIndex + promptTraceHash) to every autonomous AI agent payment.
interface IEigenDAReceiptAnchor {
    struct EigenDAAuditReceipt {
        bytes32 receiptId;
        address vault;
        address agent;
        uint64 nonce;
        address target;
        bytes4 selector;
        uint128 mETHSpent;
        uint128 ethValueSpent;
        uint128 principalFloorEth;
        uint128 yieldRemainingEth;
        bytes32 eigenDABatchId;
        uint32 blobIndex;
        bytes32 promptTraceHash;
        uint64 anchoredAt;
    }

    struct AnchorParams {
        address agent;
        uint64 nonce;
        address target;
        bytes4 selector;
        uint128 mETHSpent;
        uint128 ethValueSpent;
        uint128 principalFloorEth;
        uint128 yieldRemainingEth;
        bytes32 eigenDABatchId;
        uint32 blobIndex;
        bytes32 promptTraceHash;
    }

    event EigenDAAuditReceiptAnchored(
        bytes32 indexed receiptId,
        address indexed vault,
        address indexed agent,
        uint64 nonce,
        address target,
        bytes4 selector,
        uint128 mETHSpent,
        uint128 ethValueSpent,
        bytes32 eigenDABatchId,
        uint32 blobIndex,
        bytes32 promptTraceHash
    );

    function anchorReceipt(AnchorParams calldata params) external returns (bytes32 receiptId);

    function getReceipt(bytes32 receiptId) external view returns (EigenDAAuditReceipt memory);

    function getReceiptByAgentNonce(address vault, address agent, uint64 nonce)
        external
        view
        returns (EigenDAAuditReceipt memory);

    function totalReceipts() external view returns (uint256);
}
