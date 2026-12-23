// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Minimal} from "../../src/interfaces/IERC20Minimal.sol";
import {MantleShieldYieldGuard} from "../../src/MantleShieldYieldGuard.sol";

/// @title MockDeFiRouter
/// @notice Simulates allowlisted Mantle x402 API billing / Agni DEX targets, plus adversarial targets
///         (over-pull attempt & reentrancy attack) to verify vault post-conditions.
contract MockDeFiRouter {
    IERC20Minimal public immutable token;
    uint256 public invoicesSettled;
    uint256 public totalReceived;
    bytes32 public lastInvoiceId;

    constructor(address _token) {
        token = IERC20Minimal(_token);
    }

    /// @notice Honest x402 API invoice settlement pulling `amount` mETH from vault.
    function settleApiInvoice(bytes32 invoiceId, uint256 amount) external returns (bytes32) {
        require(token.transferFrom(msg.sender, address(this), amount), "PULL_FAILED");
        invoicesSettled += 1;
        totalReceived += amount;
        lastInvoiceId = invoiceId;
        return keccak256(abi.encode(invoiceId, amount, invoicesSettled));
    }

    /// @notice Honest DEX swap that uses only half of the approved amount (tests exact delta accounting).
    function swapPartial(uint256 pullAmount) external returns (uint256) {
        require(token.transferFrom(msg.sender, address(this), pullAmount), "PULL_FAILED");
        totalReceived += pullAmount;
        return pullAmount;
    }

    /// @notice Unlisted/forbidden selector on the same target address (e.g. arbitrary drain function).
    function unapprovedSweep(uint256 amount) external {
        require(token.transferFrom(msg.sender, address(this), amount), "PULL_FAILED");
    }

    /// @notice Malicious target attempting to pull more than approved (reverts inside ERC20 / vault).
    function greedyPull(uint256 extraAmount) external {
        require(token.transferFrom(msg.sender, address(this), extraAmount), "GREEDY_PULL_FAILED");
    }

    /// @notice Reentrant attacker attempting nested `executeAsAgent` during callback.
    function attackReenter(MantleShieldYieldGuard vault, MantleShieldYieldGuard.ExecuteParams calldata nested)
        external
    {
        vault.executeAsAgent(nested);
    }
}
