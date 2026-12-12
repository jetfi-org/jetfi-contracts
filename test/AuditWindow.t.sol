// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {JetFiPool} from "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

contract AuditWindowTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal partner = makeAddr("partner");
    uint256 internal openedAt;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), makeAddr("team"), 25e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        coin.mint(partner, 150e18);
        vm.startPrank(partner);
        coin.approve(address(pool), type(uint256).max);
        pool.buyPass(1);
        vm.stopPrank();

        address referral = makeAddr("referral");
        coin.mint(referral, 10_000e18);
        vm.startPrank(referral);
        coin.approve(address(pool), type(uint256).max);
        pool.deposit(10_000e18, partner);
        vm.stopPrank();

        uint256 bonus = pool.referralBalance(partner);
        assertGt(bonus, 0);
        assertFalse(pool.getPosition(partner).active);
        openedAt = block.timestamp + 1 days;
        vm.warp(openedAt);
        vm.prank(partner);
        pool.reinvestReferral();
        JetFiPool.Position memory p = pool.getPosition(partner);
        assertTrue(p.active);
        assertEq(p.openedAt, openedAt);
        assertEq(p.refReinvested, bonus);
        assertEq(p.freshDeposited, 0);
    }

    function test_ReferralReinvestAloneIsNotRefundable() public {
        vm.expectRevert(JetFiPool.NothingToExit.selector);
        vm.prank(partner);
        pool.exit();
    }

    function _topUp() internal {
        vm.warp(openedAt + 6 days);
        vm.prank(partner);
        pool.deposit(100e18, address(0));
        assertEq(pool.getPosition(partner).openedAt, openedAt);
    }

    function test_ExitAtSevenDaysRefundsOnlyFreshDeposit() public {
        _topUp();
        vm.warp(openedAt + 7 days);
        uint256 beforeExit = coin.balanceOf(partner);
        vm.prank(partner);
        pool.exit();
        assertEq(coin.balanceOf(partner) - beforeExit, 70e18);
        assertFalse(pool.getPosition(partner).active);
    }

    function test_TopUpDoesNotReopenWindowOneSecondPastDeadline() public {
        _topUp();
        vm.warp(openedAt + 7 days + 1);
        vm.expectRevert(JetFiPool.ExitWindowClosed.selector);
        vm.prank(partner);
        pool.exit();
    }
}
