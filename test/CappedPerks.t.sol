// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Perks on a capped position (pins the NatSpec of NotEarning, buyExpress).
/// Afterburner needs an earning position and reverts NotEarning once capped. Express does not
/// settle and does not need an earning position, so a capped position can buy it, by design: it
/// only speeds up claiming the accrued balance (within the shared 20% daily express budget).
/// v3.2: the double reinvest perk is gone; reinvest() uncaps a capped position and only the
/// reinvested amount earns again, bounded by its own cap.
contract CappedPerksTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal alice = makeAddr("alice");
    address internal lp = makeAddr("lp");
    address internal team = makeAddr("team");
    uint256 internal t;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[2] memory users = [alice, lp];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 10_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = 20_000 days + 1 hours; // 01:00 UTC: claims below stay on one UTC day
        vm.warp(t);
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    function _pos(address u) internal view returns (JetFiPool.Position memory) {
        return pool.getPosition(u);
    }

    /// A capped position cannot buy an afterburner (nothing left to advance): NotEarning.
    function _assertAfterburnerClosed(address u) internal {
        (uint256 abPrice, uint256 abAdvance) = pool.afterburnerQuote(u);
        assertEq(abPrice, 0);
        assertEq(abAdvance, 0);
        vm.prank(u);
        vm.expectRevert(JetFiPool.NotEarning.selector);
        pool.buyAfterburner();
    }

    /// Express on a capped position: purchasable, adds no earnings and does not uncap; it raises the
    /// claim share from 5% to 10% of free balance (the extra 5% from the daily express budget) and
    /// shortens the cooldown to 12h, so the accrued balance is claimed faster.
    function test_ExpressOnCappedPositionSpeedsUpClaimingAccrued() public {
        vm.prank(lp);
        pool.deposit(10_000e18, address(0));
        vm.prank(alice);
        pool.deposit(50_000e18, address(0)); // cap 75,000; free 57,000 covers > 50%: full 2.5%/day
        _warp(61 days);
        pool.poke(alice);
        JetFiPool.Position memory p0 = _pos(alice);
        assertTrue(p0.active);
        assertTrue(p0.capped);
        assertEq(p0.accrued, 75_000e18); // whole cap accrued, nothing claimed
        _assertAfterburnerClosed(alice);

        (uint256 price, uint256 until) = pool.expressQuote(alice);
        assertEq(price, 1_000e18); // 2% of the perk base (50,000): non-zero although capped
        assertEq(until, t + 30 days);
        uint256 tap0 = pool.totalActivePrincipal();
        uint256 free0 = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        vm.prank(alice);
        pool.buyExpress();
        assertEq(pool.freeBalance() - free0, 500e18); // 50% to the pool
        assertEq(pool.pendingFees() - fees0, 500e18); // 50% to the team
        assertEq(pool.expressShareBps(alice), 10_000);
        JetFiPool.Position memory p1 = _pos(alice);
        assertTrue(p1.capped); // not uncapped, not settled differently
        assertEq(p1.principal, p0.principal);
        assertEq(p1.accrued, p0.accrued);
        assertEq(pool.pendingEarnings(alice), 75_000e18); // no new earnings
        assertEq(pool.maxPayout(alice), 75_000e18); // cap unchanged
        assertEq(pool.totalActivePrincipal(), tap0); // stays out of the rate denominator

        // First claim: 10% of free instead of 5%; the part above 5% is taken from the 20% budget.
        uint256 free = pool.freeBalance();
        vm.prank(alice);
        pool.claim();
        uint256 gross = free * 1_000 / 10_000;
        assertEq(_pos(alice).claimed, gross);
        assertEq(pool.expressUsedToday(), gross - free * 500 / 10_000);
        assertLe(pool.expressUsedToday(), free * 2_000 / 10_000);

        // 12h later (same UTC day) a second boosted claim; without express it would be ClaimCooldown.
        _warp(12 hours - 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        _warp(1);
        uint256 claimed = _pos(alice).claimed;
        uint256 used = pool.expressUsedToday();
        free = pool.freeBalance();
        vm.prank(alice);
        pool.claim();
        uint256 gross2 = free * 1_000 / 10_000;
        assertEq(_pos(alice).claimed - claimed, gross2);
        assertEq(pool.expressUsedToday() - used, gross2 - free * 500 / 10_000);
        assertLe(pool.expressUsedToday(), (free + used) * 2_000 / 10_000);

        // Claiming only moves accrued to paid: the total stays at the cap, the position stays capped.
        JetFiPool.Position memory p2 = _pos(alice);
        assertTrue(p2.capped);
        assertEq(p2.paid + p2.accrued, 75_000e18);
        assertEq(pool.totalActivePrincipal(), tap0);
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.freeBalance());
    }

    /// v3.2 reinvest on a capped position (replaces the double reinvest perk): it uncaps, the exhausted
    /// principal is dropped and only the reinvested net earns, up to the new tranche's own cap.
    function test_ReinvestOnCappedPositionUncapsOnlyNewTranche() public {
        vm.prank(lp);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0)); // ROI cap 1,500
        _warp(70 days);
        pool.poke(alice);
        JetFiPool.Position memory p0 = _pos(alice);
        assertTrue(p0.capped);
        assertEq(p0.paid + p0.accrued, 1_500e18);
        _assertAfterburnerClosed(alice);
        uint256 tap0 = pool.totalActivePrincipal();

        vm.expectEmit(true, false, false, false, address(pool));
        emit JetFiPool.PositionUncapped(alice);
        vm.prank(alice);
        pool.reinvest(); // all 1,500 accrued: 1,350 net with a 2,025 cap
        JetFiPool.Position memory p2 = _pos(alice);
        assertFalse(p2.capped);
        assertEq(p2.principal, 1_350e18); // exhausted principal dropped: only the reinvested 1,350 earns
        assertEq(p2.reinvested, 1_500e18);
        assertEq(p2.accrued, 0);
        assertEq(pool.totalActivePrincipal(), tap0 + 1_350e18);
        assertEq(pool.maxPayout(alice), 3_525e18);
        assertEq(pool.cashPayoutCap(alice), 2_025e18); // the reinvested 1,500 was consumed, not paid

        // Earns again: 1,350 x the cached daily rate per day.
        uint256 rate = pool.cachedDailyRateBps();
        assertGt(rate, 0);
        uint256 pending0 = pool.pendingEarnings(alice);
        _warp(1 days);
        assertApproxEqAbs(pool.pendingEarnings(alice) - pending0, 1_350e18 * rate / 10_000, 1e6);

        // ...but never past the new cap: paid + accrued stops at 3,525 and it is capped again.
        _warp(1_000 days);
        assertEq(p2.paid + pool.pendingEarnings(alice), 3_525e18);
        pool.poke(alice);
        assertTrue(_pos(alice).capped);
        assertEq(pool.totalActivePrincipal(), tap0);
    }
}
