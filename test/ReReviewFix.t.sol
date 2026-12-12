// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Follow-up review of the M-1b fix: attempts to get Express / Double reinvest for a big
/// position below 2% / 3% of it. Each test is an attack attempt that must fail (or a quantified Info).
contract ReReviewFixTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal whale = makeAddr("whale");
    address internal lp = makeAddr("lp");
    address internal ref = makeAddr("ref");
    address internal team = makeAddr("team");
    uint256 internal t;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[3] memory users = [whale, lp, ref];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 100_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = block.timestamp;
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    function _paid(address u, function() external f) internal returns (uint256) {
        uint256 b = coin.balanceOf(u);
        vm.prank(u);
        f();
        return b - coin.balanceOf(u);
    }

    /// Big base -> exit -> dust cycle -> renew: time stretches (base x time conserved) but the
    /// stretched express covers only the dust base; a later big top-up gets ~0 share.
    function test_Fix_RenewOnDustAfterBigDoesNotCoverBigLater() public {
        vm.prank(lp);
        pool.deposit(2_000_000e18, address(0));
        vm.prank(whale);
        pool.deposit(100_000e18, address(0));
        _paid(whale, pool.buyExpress); // 2,000 for 100k x 30d
        vm.prank(whale);
        pool.exit();
        vm.prank(whale);
        pool.deposit(1e18, address(0));
        _paid(whale, pool.buyExpress); // 0.02: 30d x 100k converted onto base 1 -> ~8,200 years
        assertGt(pool.expressUntil(whale), t + 8_000 * 365 days);
        assertEq(pool.expressBase(whale), 1e18);
        vm.prank(whale);
        pool.deposit(100_000e18, address(0)); // same cycle, big again
        assertEq(pool.expressShareBps(whale), 0);
    }

    /// Base cannot be lowered below fresh + reinvested referral within a cycle: reinvest then a dust
    /// top-up trims principal, the base falls back to capital, never below it.
    function test_Fix_BaseNeverBelowCapitalWithinCycle() public {
        vm.prank(lp);
        pool.deposit(2_000_000e18, address(0));
        vm.prank(whale);
        pool.deposit(100_000e18, address(0));
        _paid(whale, pool.buyExpress);
        for (uint256 i; i < 10; ++i) {
            _warp(1 days);
            vm.prank(whale);
            try pool.reinvest() {} catch {}
        }
        assertGt(pool.perkBase(whale), 100_000e18); // principal above capital
        assertLt(pool.expressShareBps(whale), 10_000);
        _warp(60 days); // capped by now
        vm.prank(whale);
        pool.deposit(1e18, address(0)); // drops the exhausted principal
        assertEq(pool.perkBase(whale), 100_001e18);
        assertLt(pool.expressShareBps(whale), 10_000); // 100,000 paid < 100,001 base
    }

    /// Position funded by reinvested referral: base counts it, so the price is on the whole body.
    function test_Fix_ReferralFundedBaseIsPriced() public {
        vm.prank(ref);
        pool.deposit(50e18, address(0));
        vm.prank(lp);
        pool.deposit(200_000e18, ref);
        vm.prank(ref);
        pool.reinvestReferral();
        assertEq(pool.perkBase(ref), 12_050e18);
        assertEq(_paid(ref, pool.buyExpress), 241e18);
    }
}
