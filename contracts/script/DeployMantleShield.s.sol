// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {METHExchangeRateOracle} from "../src/METHExchangeRateOracle.sol";
import {EigenDAReceiptAnchor} from "../src/EigenDAReceiptAnchor.sol";
import {MantleShieldYieldGuard} from "../src/MantleShieldYieldGuard.sol";

/// @title DeployMantleShield
/// @notice Deterministic deployment script for MantleShield YieldGuard targeting
///         Mantle Mainnet (Chain ID 5000) and Mantle Sepolia Testnet (Chain ID 5003).
/// @dev NEVER commit private keys. Provide signing key via `--account` (Foundry keystore),
///      `--ledger`, or runtime `--private-key $DEPLOYER_PRIVATE_KEY` CLI flag.
contract DeployMantleShield is Script {
    /// @notice Official canonical Mantle Mainnet mETH ERC-20 address.
    address public constant MANTLE_MAINNET_METH = 0xcDA86A272531e8640cD7F1a92c01839911B90bb0;

    uint256 public constant MANTLE_MAINNET_CHAIN_ID = 5000;
    uint256 public constant MANTLE_SEPOLIA_CHAIN_ID = 5003;

    /// @notice Default initial mETH/ETH exchange rate (~1.0520 ETH per mETH) if not supplied via env.
    uint256 public constant DEFAULT_METH_RATE_WAD = 1_052_000_000_000_000_000;

    function run()
        external
        returns (
            METHExchangeRateOracle rateOracle,
            EigenDAReceiptAnchor eigenDAAnchor,
            MantleShieldYieldGuard vault
        )
    {
        uint256 chainId = block.chainid;
        address treasuryAsset = _resolveTreasuryAsset(chainId);
        uint8 assetDecimals = uint8(vm.envOr("ASSET_DECIMALS", uint256(18)));
        uint256 initialRateWad = vm.envOr("INITIAL_METH_RATE_WAD", DEFAULT_METH_RATE_WAD);
        bool monotonicOnly = vm.envOr("MONOTONIC_ORACLE", true);

        address guardian = vm.envOr("GUARDIAN_ADDRESS", msg.sender);
        address oracleFeeder = vm.envOr("ORACLE_FEEDER_ADDRESS", msg.sender);

        console2.log("=== Deploying MantleShield YieldGuard ===");
        console2.log("Chain ID:        ", chainId);
        console2.log("Treasury Asset:  ", treasuryAsset);
        console2.log("Guardian:        ", guardian);
        console2.log("Oracle Feeder:   ", oracleFeeder);
        console2.log("Initial Rate WAD:", initialRateWad);

        vm.startBroadcast();

        rateOracle = new METHExchangeRateOracle(initialRateWad, assetDecimals, monotonicOnly, oracleFeeder);
        eigenDAAnchor = new EigenDAReceiptAnchor();
        vault = new MantleShieldYieldGuard(
            treasuryAsset, address(rateOracle), address(eigenDAAnchor), guardian
        );

        vm.stopBroadcast();

        console2.log("METHExchangeRateOracle:", address(rateOracle));
        console2.log("EigenDAReceiptAnchor:  ", address(eigenDAAnchor));
        console2.log("MantleShieldYieldGuard:", address(vault));
    }

    function _resolveTreasuryAsset(uint256 chainId) internal view returns (address) {
        address envAsset = vm.envOr("TREASURY_ASSET_ADDRESS", address(0));
        if (envAsset != address(0)) {
            return envAsset;
        }
        if (chainId == MANTLE_MAINNET_CHAIN_ID) {
            return MANTLE_MAINNET_METH;
        }
        // On Mantle Sepolia (5003) or local Anvil, require explicit testnet mETH/cmETH/USDC address
        // unless overriding with TREASURY_ASSET_ADDRESS.
        revert(
            "Set TREASURY_ASSET_ADDRESS for Mantle Sepolia (5003) or deploy on Mantle Mainnet (5000) for canonical mETH"
        );
    }
}
