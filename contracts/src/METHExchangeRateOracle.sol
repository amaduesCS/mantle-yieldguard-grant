// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IMETHRateOracle} from "./interfaces/IMETHRateOracle.sol";

/// @title METHExchangeRateOracle
/// @notice Mantle mETH / cmETH / USDC exchange-rate oracle exposing Mantle Staking's
///         `mETHToETH` and `ethToMETH` conversion semantics with ceiling-rounding principal protection,
///         optional monotonic rate enforcement, and feeder governance.
/// @dev For Mantle Mainnet mETH (0xcDA86A272531e8640cD7F1a92c01839911B90bb0), `assetDecimals = 18`
///      and `exchangeRateWad` tracks ETH-per-mETH (e.g. 1.048e18). For 1:1 USDC vaults, set
///      `assetDecimals = 6` and `exchangeRateWad = 1e18` (with 18-dec USD value units).
contract METHExchangeRateOracle is IMETHRateOracle {
    error Unauthorized();
    error InvalidRate();
    error RateCannotDecrease(uint256 currentRate, uint256 proposedRate);
    error InvalidDecimals();

    event ExchangeRateUpdated(uint256 oldRateWad, uint256 newRateWad, uint64 updatedAt);
    event FeederUpdated(address indexed oldFeeder, address indexed newFeeder);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);

    uint256 public constant MIN_RATE_WAD = 1e15; // 0.001 lower sanity bound
    uint256 public constant MAX_RATE_WAD = 100e18; // 100.0 upper sanity bound

    address public owner;
    address public feeder;
    uint8 public immutable assetDecimals;
    uint256 public immutable assetScale;
    bool public immutable monotonicOnly;

    uint256 private _exchangeRateWad;
    uint64 private _lastUpdatedAt;

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyAuthorizedFeeder() {
        if (msg.sender != owner && msg.sender != feeder) revert Unauthorized();
        _;
    }

    constructor(
        uint256 initialRateWad,
        uint8 _assetDecimals,
        bool _monotonicOnly,
        address _feeder
    ) {
        if (initialRateWad < MIN_RATE_WAD || initialRateWad > MAX_RATE_WAD) revert InvalidRate();
        if (_assetDecimals == 0 || _assetDecimals > 18) revert InvalidDecimals();

        owner = msg.sender;
        feeder = _feeder == address(0) ? msg.sender : _feeder;
        assetDecimals = _assetDecimals;
        assetScale = 10 ** _assetDecimals;
        monotonicOnly = _monotonicOnly;
        _exchangeRateWad = initialRateWad;
        _lastUpdatedAt = uint64(block.timestamp);

        emit ExchangeRateUpdated(0, initialRateWad, _lastUpdatedAt);
    }

    /// @notice Updates the mETH/ETH exchange rate from Mantle L2 oracle relay or keeper.
    function updateExchangeRate(uint256 newRateWad) external onlyAuthorizedFeeder {
        if (newRateWad < MIN_RATE_WAD || newRateWad > MAX_RATE_WAD) revert InvalidRate();
        uint256 oldRate = _exchangeRateWad;
        if (monotonicOnly && newRateWad < oldRate) {
            revert RateCannotDecrease(oldRate, newRateWad);
        }
        _exchangeRateWad = newRateWad;
        _lastUpdatedAt = uint64(block.timestamp);
        emit ExchangeRateUpdated(oldRate, newRateWad, _lastUpdatedAt);
    }

    /// @notice Refreshes heartbeat timestamp without changing rate (e.g. for 1:1 stablecoin or flat period).
    function refreshHeartbeat() external onlyAuthorizedFeeder {
        _lastUpdatedAt = uint64(block.timestamp);
        emit ExchangeRateUpdated(_exchangeRateWad, _exchangeRateWad, _lastUpdatedAt);
    }

    function setFeeder(address newFeeder) external onlyOwner {
        address old = feeder;
        feeder = newFeeder;
        emit FeederUpdated(old, newFeeder);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert Unauthorized();
        address old = owner;
        owner = newOwner;
        emit OwnerTransferred(old, newOwner);
    }

    /// @inheritdoc IMETHRateOracle
    function mETHToETH(uint256 mETHAmount) external view override returns (uint256 ethAmount) {
        return (mETHAmount * _exchangeRateWad) / assetScale;
    }

    /// @inheritdoc IMETHRateOracle
    function ethToMETH(uint256 ethAmount) external view override returns (uint256 mETHAmount) {
        return (ethAmount * assetScale) / _exchangeRateWad;
    }

    /// @inheritdoc IMETHRateOracle
    /// @dev Exact ceiling division guaranteeing `mETHToETH(ethToMETHCeil(ethAmount)) >= ethAmount`.
    function ethToMETHCeil(uint256 ethAmount) external view override returns (uint256 mETHAmount) {
        if (ethAmount == 0) return 0;
        uint256 rate = _exchangeRateWad;
        return ((ethAmount * assetScale) + rate - 1) / rate;
    }

    /// @inheritdoc IMETHRateOracle
    function exchangeRateWad() external view override returns (uint256) {
        return _exchangeRateWad;
    }

    /// @inheritdoc IMETHRateOracle
    function lastUpdatedAt() external view override returns (uint64) {
        return _lastUpdatedAt;
    }
}
