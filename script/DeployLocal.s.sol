// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../contracts/JetFiPool.sol";
import "./MockUSDT.sol";

/// @notice Local anvil only: mock USDT + JetFiPool, test USDT for the first anvil accounts.
/// Run: forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
///        --private-key <anvil account 0 key>
contract DeployLocal is Script {
    // Anvil account 9 (default mnemonic): receives team fees.
    address internal constant FEE_RECIPIENT = 0xa0Ee7A142d267C1f36714E4a8F75612F20a79720;
    uint256 internal constant MINT_PER_ACCOUNT = 100_000e18;

    function run() external returns (MockUSDT token, JetFiPool pool) {
        require(block.chainid == 31337, "DeployLocal: anvil only");
        address[5] memory accounts = [
            0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266,
            0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC,
            0x90F79bf6EB2c4f870365E785982E1f101E93b906,
            0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65
        ];

        vm.startBroadcast();
        token = new MockUSDT();
        pool = new JetFiPool(address(token), FEE_RECIPIENT, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        for (uint256 i; i < accounts.length; ++i) token.mint(accounts[i], MINT_PER_ACCOUNT);
        vm.stopBroadcast();

        console.log("TOKEN", address(token));
        console.log("POOL", address(pool));
    }
}
