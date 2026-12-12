// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {JetFiPool} from "../contracts/JetFiPool.sol";

/// @notice Local execution only, on a pinned BSC block. No broadcast and no keys.
contract CheckTokenFork is Test {
    IERC20 constant USD = IERC20(0x55d398326f99059fF775485246999027B3197955);
    JetFiPool pool;

    function _check(address wallet, uint256 beforeWallet, uint256 beforePool, uint256 amount, bool incoming) internal view {
        uint256 afterWallet = USD.balanceOf(wallet);
        uint256 afterPool = USD.balanceOf(address(pool));
        assertGt(amount, 0);
        assertEq(incoming ? beforeWallet - afterWallet : afterWallet - beforeWallet, amount);
        assertEq(incoming ? afterPool - beforePool : beforePool - afterPool, amount);
        assertEq(afterPool, pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
        console2.log("Exact pool and wallet deltas (wei)", amount);
    }

    function _deposit(address user, uint256 amount, address ref) internal {
        deal(address(USD), user, amount);
        uint256 balance = USD.balanceOf(address(pool));
        vm.startPrank(user);
        require(USD.approve(address(pool), amount));
        pool.deposit(amount, ref);
        vm.stopPrank();
        _check(user, amount, balance, amount, true);
    }

    function run() external {
        require(block.chainid == 56 && address(USD).code.length > 0);
        console2.log("BSC fork block", block.number);
        address team = makeAddr("team");
        address ref = makeAddr("ref");
        address user = makeAddr("user");
        pool = new JetFiPool(address(USD), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 25e18, 150e18, 1_500e18);
        console2.log("Deposits");
        _deposit(ref, 30_000e18, address(0));
        _deposit(user, 1_000e18, ref);
        console2.log("Referral");
        uint256 balance = USD.balanceOf(address(pool));
        uint256 wallet = USD.balanceOf(ref);
        uint256 gross = pool.referralBalance(ref);
        vm.prank(ref);
        pool.withdrawReferral();
        _check(ref, wallet, balance, gross - gross / 10, false);
        vm.warp(block.timestamp + 31 days);
        console2.log("Claim");
        balance = USD.balanceOf(address(pool));
        wallet = USD.balanceOf(user);
        gross = pool.pendingEarnings(user);
        vm.prank(user);
        pool.claim();
        _check(user, wallet, balance, gross - 2 * (gross / 20), false);
        console2.log("Principal");
        balance = USD.balanceOf(address(pool));
        wallet = USD.balanceOf(user);
        vm.prank(user);
        pool.withdrawPrincipalChecked(850e18, block.timestamp, 1_000e18, false);
        _check(user, wallet, balance, 850e18, false);
        console2.log("Fees");
        balance = USD.balanceOf(address(pool));
        wallet = USD.balanceOf(team);
        uint256 fees = pool.pendingFees();
        pool.withdrawFees();
        _check(team, wallet, balance, fees, false);
    }
}
