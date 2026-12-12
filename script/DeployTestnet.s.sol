// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../contracts/JetFiPool.sol";
import "./MockUSDT.sol";

/// @notice BSC testnet demo: mock USDT with a public mint (acts as a faucet) + JetFiPool.
///         Production parameters except the token. Fee recipient = deployer.
contract DeployTestnet is Script {
    function run() external returns (MockUSDT token, JetFiPool pool) {
        require(block.chainid == 97, "DeployTestnet: BSC testnet only");
        // Reuse an existing demo token (JETFI_TOKEN) so testers keep their balances.
        address existing = vm.envOr("JETFI_TOKEN", address(0));
        vm.startBroadcast();
        token = existing == address(0) ? new MockUSDT() : MockUSDT(existing);
        pool = new JetFiPool(address(token), msg.sender, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 25e18, 150e18, 1_500e18);
        if (existing == address(0)) token.mint(msg.sender, 100_000e18);
        vm.stopBroadcast();
        console.log("TOKEN", address(token));
        console.log("POOL", address(pool));
    }
}
