// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IEigenDAReceiptAnchor} from "./interfaces/IEigenDAReceiptAnchor.sol";

/// @title EigenDAReceiptAnchor
/// @notice Mantle-native EigenDA commitment proof registry.
///         AI agents store bulky LLM reasoning traces, x402 invoices, and policy verification logs
///         in Mantle's ultra-low-cost EigenDA layer and anchor the compact commitment
///         (`eigenDABatchId` + `blobIndex` + `promptTraceHash`) atomically on-chain per payment.
contract EigenDAReceiptAnchor is IEigenDAReceiptAnchor {
    error ZeroEigenDABatchId();
    error ReceiptAlreadyAnchored(bytes32 receiptId);
    error AgentNonceAlreadyAnchored(address vault, address agent, uint64 nonce);

    uint256 private _totalReceipts;
    mapping(bytes32 => EigenDAAuditReceipt) private _receipts;
    mapping(bytes32 => bytes32) private _receiptIdByAgentNonce;

    /// @inheritdoc IEigenDAReceiptAnchor
    function anchorReceipt(AnchorParams calldata params) external override returns (bytes32 receiptId) {
        if (params.eigenDABatchId == bytes32(0)) revert ZeroEigenDABatchId();

        address vault = msg.sender;
        bytes32 agentNonceKey = keccak256(abi.encode(vault, params.agent, params.nonce));
        if (_receiptIdByAgentNonce[agentNonceKey] != bytes32(0)) {
            revert AgentNonceAlreadyAnchored(vault, params.agent, params.nonce);
        }

        receiptId = keccak256(
            abi.encode(
                block.chainid,
                vault,
                params.agent,
                params.nonce,
                params.target,
                params.selector,
                params.mETHSpent,
                params.ethValueSpent,
                params.eigenDABatchId,
                params.blobIndex,
                params.promptTraceHash
            )
        );

        if (_receipts[receiptId].anchoredAt != 0) {
            revert ReceiptAlreadyAnchored(receiptId);
        }

        uint64 ts = uint64(block.timestamp);
        _receipts[receiptId] = EigenDAAuditReceipt({
            receiptId: receiptId,
            vault: vault,
            agent: params.agent,
            nonce: params.nonce,
            target: params.target,
            selector: params.selector,
            mETHSpent: params.mETHSpent,
            ethValueSpent: params.ethValueSpent,
            principalFloorEth: params.principalFloorEth,
            yieldRemainingEth: params.yieldRemainingEth,
            eigenDABatchId: params.eigenDABatchId,
            blobIndex: params.blobIndex,
            promptTraceHash: params.promptTraceHash,
            anchoredAt: ts
        });

        _receiptIdByAgentNonce[agentNonceKey] = receiptId;
        unchecked {
            ++_totalReceipts;
        }

        emit EigenDAAuditReceiptAnchored(
            receiptId,
            vault,
            params.agent,
            params.nonce,
            params.target,
            params.selector,
            params.mETHSpent,
            params.ethValueSpent,
            params.eigenDABatchId,
            params.blobIndex,
            params.promptTraceHash
        );
    }

    /// @inheritdoc IEigenDAReceiptAnchor
    function getReceipt(bytes32 receiptId) external view override returns (EigenDAAuditReceipt memory) {
        return _receipts[receiptId];
    }

    /// @inheritdoc IEigenDAReceiptAnchor
    function getReceiptByAgentNonce(address vault, address agent, uint64 nonce)
        external
        view
        override
        returns (EigenDAAuditReceipt memory)
    {
        bytes32 receiptId = _receiptIdByAgentNonce[keccak256(abi.encode(vault, agent, nonce))];
        return _receipts[receiptId];
    }

    /// @inheritdoc IEigenDAReceiptAnchor
    function totalReceipts() external view override returns (uint256) {
        return _totalReceipts;
    }
}
