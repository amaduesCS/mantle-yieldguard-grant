// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IMETHRateOracle
/// @notice Exchange-rate interface modeled after Mantle Staking's mETHToETH / ethToMETH semantics.
/// @dev Supports Mantle mETH, cmETH, or 1:1 fixed-unit stablecoin adapters (e.g. USDC).
interface IMETHRateOracle {
    /// @notice Converts an mETH token amount into its underlying ETH value (18-decimal WAD).
    function mETHToETH(uint256 mETHAmount) external view returns (uint256 ethAmount);

    /// @notice Converts an ETH value into the corresponding mETH amount (rounds down).
    function ethToMETH(uint256 ethAmount) external view returns (uint256 mETHAmount);

    /// @notice Converts an ETH value into the minimum mETH amount whose ETH value is >= ethAmount (rounds up).
    function ethToMETHCeil(uint256 ethAmount) external view returns (uint256 mETHAmount);

    /// @notice Returns the current ETH-per-mETH exchange rate scaled by 1e18.
    function exchangeRateWad() external view returns (uint256);

    /// @notice Timestamp of the most recent exchange-rate observation.
    function lastUpdatedAt() external view returns (uint64);
}
