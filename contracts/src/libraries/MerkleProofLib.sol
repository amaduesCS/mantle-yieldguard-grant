// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title MerkleProofLib
/// @notice Gas-efficient sorted-pair Merkle proof verification for (target, selector) allowlists.
library MerkleProofLib {
    /// @notice Computes the canonical leaf hash for an allowlisted (target, selector) pair.
    function computeLeaf(address target, bytes4 selector) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(target, selector));
    }

    /// @notice Computes the sorted-pair parent hash of two nodes.
    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a <= b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    /// @notice Verifies that `leaf` belongs to the Merkle tree committed by `root`.
    function verify(bytes32[] calldata proof, bytes32 root, bytes32 leaf) internal pure returns (bool) {
        bytes32 computedHash = leaf;
        uint256 len = proof.length;
        for (uint256 i = 0; i < len; ) {
            computedHash = hashPair(computedHash, proof[i]);
            unchecked {
                ++i;
            }
        }
        return computedHash == root;
    }
}
