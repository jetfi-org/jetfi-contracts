// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// v3 (AUDIT.md, "Mechanics"): the body is locked for 30 days, then withdrawPrincipal()
/// pays it out with a 15% fee (5% team, 10% pool; v3.1), at most 5% of free liquidity per call and one
/// call per day, all bodies together within a daily budget of 5% of free liquidity (v3.1). v3.2: a
/// top-up relocks only itself and the still-locked body; the first call after maturity queues the
/// whole matured body and shrinks the position pro rata (V32.t.sol). ROI caps 150/120/90% by epoch,
/// full rate while free liquidity covers >= 50% of earning principal.
contract PrincipalLockTest is Test {
    using stdStorage for StdStorage;

    TestToken internal coin;
    JetFiPool internal pool;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal lp = makeAddr("lp");
    address internal team = makeAddr("team");
    uint256 internal t;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[3] memory users = [alice, bob, lp];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 10_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = 20_000 days + 1 hours;
        vm.warp(t);
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    function _user(string memory name) internal returns (address u) {
        u = makeAddr(name);
        coin.mint(u, 10_000_000e18);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
    }

    function _deposit(address u, uint256 amount, address upline) internal {
        vm.prank(u);
        pool.deposit(amount, upline);
    }

    function _withdraw(address u) internal {
        vm.prank(u);
        pool.withdrawPrincipal();
    }

    function test_V3Constants() public view {
        assertEq(pool.PRINCIPAL_LOCK(), 30 days);
        assertEq(pool.PRINCIPAL_FEE_TEAM_BPS(), 500);
        assertEq(pool.PRINCIPAL_FEE_POOL_BPS(), 1000);
        assertEq(pool.BODY_DAILY_BPS(), 500);
        assertEq(pool.MAX_PRINCIPAL_SHARE_BPS(), 500);
        assertEq(pool.PRINCIPAL_WITHDRAW_COOLDOWN(), 1 days);
        assertEq(pool.FULL_RATE_COVERAGE_BPS(), 5000);
        assertEq(pool.capBps(0), 15_000);
        assertEq(pool.capBps(1), 12_000);
        assertEq(pool.capBps(2), 9_000);
    }

    function test_DepositLocksBodyFor30Days() public {
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PrincipalLocked(alice, 1_000e18, uint64(t + 30 days));
        _deposit(alice, 1_000e18, address(0));
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertEq(p.unlockAt, t + 30 days);
        assertEq(p.lockedBody, 1_000e18);
        assertEq(p.bodyQueued, 0);
        assertEq(p.lastWithdrawAt, 0);
        assertEq(p.principalWithdrawn, 0);
        assertEq(pool.principalOf(alice), 1_000e18);
        assertEq(pool.maxPayout(alice), 1_500e18); // ROI only: 150% in epoch 0
        (uint256 body, uint256 gross, uint256 net, uint256 availableAt) = pool.principalQuote(alice);
        assertEq(body, 1_000e18);
        assertEq(gross + net, 0); // all of it locked
        assertEq(availableAt, t + 30 days);

        _warp(30 days - 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.StillLocked.selector);
        pool.withdrawPrincipal();
        _warp(1);
        (, gross, net, availableAt) = pool.principalQuote(alice);
        assertEq(gross, 47.5e18); // 5% of the 950 free
        assertEq(net, 40.375e18); // 85%
        assertEq(availableAt, 0); // now
        _withdraw(alice);
        p = pool.getPosition(alice);
        assertEq(p.bodyQueued, 1_000e18 - 47.5e18);
        assertEq(p.principal, 0); // the whole body was matured: nothing earns any more
    }

    /// Deep pool: the whole body leaves in one call, 85% to the user, 5% reserved for the team, 10%
    /// stays free. Earnings stop for good, the accrued part stays claimable, and the claim that
    /// empties it closes the cycle.
    function test_WithdrawPaysEightyFivePercentStopsEarningsAndClosesAfterClaim() public {
        _deposit(lp, 200_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _warp(30 days);
        assertEq(pool.pendingEarnings(alice), 750e18); // 30 days x 2.5% (coverage 95% >= 50%)
        uint256 free0 = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 bal0 = coin.balanceOf(alice);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.BodyQueued(alice, 1_000e18, 0);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PrincipalWithdrawn(alice, 1_000e18, 850e18, 50e18, 0);
        _withdraw(alice);
        assertEq(coin.balanceOf(alice) - bal0, 850e18);
        assertEq(pool.pendingFees() - fees0, 50e18);
        assertEq(free0 - pool.freeBalance(), 900e18); // 100 stays in the pool
        assertEq(pool.totalActivePrincipal(), 200_000e18);
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertTrue(p.active && p.capped);
        assertEq(p.principal, 0);
        assertEq(p.principalWithdrawn, 1_000e18);
        assertEq(p.lastWithdrawAt, t);
        assertEq(pool.principalOf(alice), 0);

        _warp(10 days);
        assertEq(pool.pendingEarnings(alice), 750e18); // frozen
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NothingToWithdraw.selector);
        pool.withdrawPrincipal();
        (uint256 body,,, uint256 at) = pool.principalQuote(alice);
        assertEq(body + at, 0);

        bal0 = coin.balanceOf(alice);
        vm.expectEmit(true, false, false, false, address(pool));
        emit JetFiPool.PositionCompleted(alice);
        vm.prank(alice);
        pool.claim();
        assertEq(coin.balanceOf(alice) - bal0, 675e18);
        assertFalse(pool.getPosition(alice).active);
        assertEq(pool.pendingEarnings(alice), 0);

        // a new cycle starts from scratch
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.CycleOpened(alice, 100e18, 0);
        _deposit(alice, 100e18, address(0));
        p = pool.getPosition(alice);
        assertEq(p.bodyQueued, 0);
        assertEq(p.lockedBody, 100e18);
        assertEq(p.principalWithdrawn, 0);
        assertEq(p.unlockAt, t + 30 days);
        assertEq(pool.principalOf(alice), 100e18);
    }

    /// A body larger than 5% of free liquidity leaves over several days, once per 24h.
    function test_PartialWithdrawalsOncePerDay() public {
        _deposit(alice, 1_000e18, address(0)); // alone: free 950
        _warp(30 days);
        (, uint256 qGross, uint256 qNet,) = pool.principalQuote(alice);
        uint256 bal0 = coin.balanceOf(alice);
        _withdraw(alice);
        assertEq(qGross, 47.5e18);
        assertEq(coin.balanceOf(alice) - bal0, qNet);
        assertEq(qNet, 40.375e18);
        assertEq(pool.principalOf(alice), 952.5e18);
        assertEq(pool.freeBalance(), 950e18 - 42.75e18);
        assertEq(pool.bodyBudgetToday(), 0); // alone: the per-wallet 5% used the whole daily budget
        (,,, uint256 at) = pool.principalQuote(alice);
        assertEq(at, t + 1 days);

        _warp(1 days - 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.WithdrawCooldown.selector);
        pool.withdrawPrincipal();
        _warp(1);
        uint256 free = pool.freeBalance();
        _withdraw(alice);
        assertEq(pool.principalOf(alice), 952.5e18 - free * 500 / 10_000);
        assertTrue(pool.getPosition(alice).active); // body left: the cycle stays open
    }

    /// Claims and body withdrawals have separate cooldowns and separate 5% limits; express speeds up
    /// claims only.
    function test_ClaimAndBodySameDaySeparateLimits() public {
        _deposit(alice, 1_000e18, address(0));
        vm.prank(alice);
        pool.buyExpress();
        _warp(30 days);
        uint256 free = pool.freeBalance();
        _withdraw(alice);
        assertEq(pool.getPosition(alice).principalWithdrawn, free * 500 / 10_000); // 5%, express or not
        vm.prank(alice);
        pool.claim(); // same second: separate cooldown
        assertGt(pool.getPosition(alice).paid, 0);
    }

    /// Top-ups while the first deposit is still locked: the locked bucket grows and its lock restarts
    /// (a matured body is not relocked: V32.t.sol).
    function test_TopUpAndReferralReinvestRestartLockOfLockedBucket() public {
        _deposit(lp, 200_000e18, address(0));
        uint256 t0 = t;
        _deposit(alice, 1_000e18, address(0));
        _deposit(bob, 10_000e18, alice); // 600 L1 credit for alice
        _warp(29 days);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PrincipalLocked(alice, 1_100e18, uint64(t + 30 days));
        _deposit(alice, 100e18, address(0));
        assertEq(pool.getPosition(alice).unlockAt, t0 + 59 days);
        _warp(1 days); // the first deposit's 30 days are over, the body is still locked
        vm.prank(alice);
        vm.expectRevert(JetFiPool.StillLocked.selector);
        pool.withdrawPrincipal();

        _warp(29 days - 1); // one second before the unlock: a referral reinvest restarts it again
        vm.prank(alice);
        pool.reinvestReferral();
        assertEq(pool.getPosition(alice).unlockAt, t + 30 days);
        assertEq(pool.principalOf(alice), 1_700e18); // reinvested referral is body
        _warp(30 days);
        uint256 bal0 = coin.balanceOf(alice);
        _withdraw(alice);
        assertEq(coin.balanceOf(alice) - bal0, 1_445e18); // 85% of 1,700: dearer than withdrawReferral's 90%
    }

    /// v3.2: a fully withdrawn position (body out, ROI accrued) earns nothing, cannot reinvest (no
    /// body to back it), advance or exit, but takes new money again: the top-up earns on its own.
    function test_FullyWithdrawnPositionTakesNewMoney() public {
        _deposit(lp, 200_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _deposit(bob, 1_000e18, alice);
        _warp(30 days);
        _withdraw(alice);
        vm.startPrank(alice);
        vm.expectRevert(JetFiPool.NoRoomToReinvest.selector); // earning body 0: ceiling 0
        pool.reinvest();
        vm.expectRevert(JetFiPool.NotEarning.selector); // principal 0: nothing to advance
        pool.buyAfterburner();
        vm.expectRevert(JetFiPool.ExitWindowClosed.selector); // 30 days > 7-day window, always
        pool.exit();
        pool.buyExpress(); // still allowed: claims the accrued backlog faster
        vm.stopPrank();
        (uint256 price, uint256 advance) = pool.afterburnerQuote(alice);
        assertEq(price + advance, 0);
        pool.poke(alice); // harmless
        address[] memory list = new address[](1);
        list[0] = alice;
        assertEq(pool.pokeMany(list), 0);
        uint256 tap0 = pool.totalActivePrincipal();
        _deposit(alice, 100e18, address(0));
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertFalse(p.capped);
        assertEq(p.principal, 100e18);
        assertEq(pool.totalActivePrincipal() - tap0, 100e18);
        assertEq(p.lockedBody, 100e18);
        assertEq(p.accrued, 750e18); // the old ROI is still there
        vm.prank(alice);
        pool.reinvestReferral();
        assertEq(pool.principalOf(alice), 160e18);
    }

    function test_WithdrawingPositionLosesReferralRightsPassKeepsThem() public {
        _deposit(lp, 200_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _warp(30 days);
        assertTrue(pool.isQualifiedReferrer(alice));
        _withdraw(alice);
        assertFalse(pool.isQualifiedReferrer(alice));
        assertTrue(pool.canBeUpline(alice)); // the link still works (active position)
        address d = _user("d");
        _deposit(d, 1_000e18, alice);
        assertEq(pool.referralBalance(alice), 0);
        vm.prank(alice);
        pool.buyPass(1);
        assertTrue(pool.isQualifiedReferrer(alice));
        address e = _user("e");
        _deposit(e, 1_000e18, alice);
        assertEq(pool.referralBalance(alice), 60e18);
    }

    /// Epochs and ranks follow fresh deposits net of early exits only: a body withdrawal is a
    /// finished stay, not an undone deposit.
    function test_BodyWithdrawalKeepsEpochAndFirstLineVolume() public {
        _deposit(bob, 1_000e18, address(0));
        _deposit(lp, 248_000e18, address(0));
        _deposit(alice, 1_000e18, bob);
        assertEq(pool.epoch(), 1);
        assertEq(pool.firstLineVolume(bob), 1_000e18);
        _warp(30 days);
        _withdraw(alice);
        assertEq(pool.principalOf(alice), 0);
        assertEq(pool.lifetimeDeposits(), 250_000e18);
        assertEq(pool.epoch(), 1);
        assertEq(pool.firstLineVolume(bob), 1_000e18);
    }

    /// ROI cap reached: the position is capped (out of the denominator) but stays active with its
    /// body; claiming the whole ROI does not close it, the body withdrawal does.
    function test_CappedPositionKeepsBodyUntilWithdrawn() public {
        _deposit(lp, 200_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _warp(60 days);
        pool.poke(alice);
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertTrue(p.capped);
        assertEq(pool.totalActivePrincipal(), 200_000e18);
        vm.prank(alice);
        pool.claim(); // the whole 1,500 ROI cap (5% of free is ~9.5k)
        p = pool.getPosition(alice);
        assertEq(p.paid, 1_500e18);
        assertTrue(p.active); // v3: reaching the cap no longer closes the cycle
        assertFalse(pool.isQualifiedReferrer(alice));
        _warp(1 days);
        uint256 bal0 = coin.balanceOf(alice);
        vm.expectEmit(true, false, false, false, address(pool));
        emit JetFiPool.PositionCompleted(alice);
        _withdraw(alice);
        assertEq(coin.balanceOf(alice) - bal0, 850e18);
        assertEq(pool.totalActivePrincipal(), 200_000e18); // capped principal is not subtracted twice
        assertFalse(pool.getPosition(alice).active);
    }

    /// A top-up on a capped position keeps the old body (withdrawable: it matured) but only the new
    /// tranche earns, and only the top-up is locked.
    function test_TopUpOnCappedPositionOnlyNewTrancheEarns() public {
        _deposit(lp, 200_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _warp(60 days);
        _deposit(alice, 500e18, address(0));
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertFalse(p.capped);
        assertEq(p.principal, 500e18);
        assertEq(pool.principalOf(alice), 1_500e18);
        assertEq(p.baseCap, 2_250e18);
        assertEq(p.unlockAt, t + 30 days);
        assertEq(p.lockedBody, 500e18);
        (uint256 locked, uint256 matured, uint256 queued,) = pool.bodyBuckets(alice);
        assertEq(locked, 500e18);
        assertEq(matured, 1_000e18);
        assertEq(queued, 0);
        assertEq(pool.totalActivePrincipal(), 200_500e18);
    }

    /// Reinvested earnings earn (their own tranche) but are not body and do not touch the lock.
    function test_ReinvestIsNotBody() public {
        _deposit(lp, 200_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _warp(10 days);
        vm.prank(alice);
        pool.reinvest(); // 250 accrued: 225 net
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertEq(p.reinvested, 250e18);
        assertEq(p.principal, 1_225e18);
        assertEq(pool.principalOf(alice), 1_000e18);
        assertEq(p.lockedBody, 1_000e18);
        assertEq(p.unlockAt, t - 10 days + 30 days); // reinvest does not touch the lock
    }

    /// The early exit is unchanged and the only way out before the lock; it refunds fresh money only.
    function test_EarlyExitStillWorksInsideWindow() public {
        _deposit(lp, 200_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _warp(7 days);
        uint256 bal0 = coin.balanceOf(alice);
        vm.prank(alice);
        pool.exit();
        assertEq(coin.balanceOf(alice) - bal0, 700e18);
        assertEq(pool.principalOf(alice), 0);
        assertEq(pool.lifetimeDeposits(), 200_000e18); // exit steps the epoch counter back, as before
    }

    /// 5% of free rounds to zero: the first call still queues the matured body (pays nothing), the
    /// next one reverts NoLiquidity.
    function test_NoLiquidityWhenFreeIsDust() public {
        _deposit(alice, 1_000e18, address(0));
        _warp(30 days);
        // the pool holds only its reserves (+19 wei): 5% of free rounds to zero
        uint256 reserved = pool.pendingFees() + pool.pendingReferrals();
        stdstore.target(address(coin)).sig("balanceOf(address)").with_key(address(pool)).checked_write(reserved + 19);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.BodyQueued(alice, 1_000e18, 0);
        vm.prank(alice);
        pool.withdrawPrincipalChecked(0, t, 1_000e18, true);
        assertEq(pool.getPosition(alice).lastWithdrawAt, 0);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NoLiquidity.selector);
        pool.withdrawPrincipal();
    }

    function test_QuoteWithoutPosition() public view {
        (uint256 body, uint256 gross, uint256 net, uint256 at) = pool.principalQuote(alice);
        assertEq(body + gross + net + at, 0);
        assertEq(pool.principalOf(alice), 0);
    }

    function test_InactiveCannotWithdraw() public {
        vm.prank(alice);
        vm.expectRevert(JetFiPool.Inactive.selector);
        pool.withdrawPrincipal();
    }

    // ─────────── v3.1: shared daily body budget ───────────

    /// All bodies share 5% of free liquidity per UTC day, fixed at the day's first body withdrawal:
    /// the first wallet takes its whole body, the next gets what is left (partial), the third only
    /// queues (v3.2: its body stops earning, nothing paid), its next call reverts BodyBudgetExhausted
    /// and its quote points at the next UTC midnight. A deposit later that
    /// day does not raise the budget; the next day opens a fresh one.
    function test_BodyBudgetSharedAcrossWallets() public {
        address carol = _user("carol");
        _deposit(lp, 100_000e18, address(0));
        _deposit(alice, 3_000e18, address(0));
        _deposit(bob, 3_000e18, address(0));
        _deposit(carol, 3_000e18, address(0));
        _warp(30 days);
        uint256 free = pool.freeBalance();
        uint256 budget = free * 500 / 10_000;
        assertEq(pool.bodyBudgetToday(), budget);
        assertGt(budget, 3_000e18);
        assertLt(budget, 6_000e18);

        _withdraw(alice); // whole body
        assertEq(pool.principalOf(alice), 0);
        assertEq(pool.bodyBudgetToday(), budget - 3_000e18);
        assertEq(pool.bodyDay(), t / 1 days);

        (, uint256 qGross,, ) = pool.principalQuote(bob);
        assertEq(qGross, budget - 3_000e18);
        uint256 b0 = coin.balanceOf(bob);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PrincipalWithdrawn(bob, qGross, qGross - qGross * 500 / 10_000 - qGross * 1_000 / 10_000,
            qGross * 500 / 10_000, 3_000e18 - qGross);
        _withdraw(bob); // partial: what is left of the budget
        assertEq(pool.principalOf(bob), 3_000e18 - qGross);
        assertGt(coin.balanceOf(bob), b0);
        assertEq(pool.bodyBudgetToday(), 0);

        _deposit(lp, 50_000e18, address(0)); // a top-up does not raise today's budget
        assertEq(pool.bodyBudgetToday(), 0);
        (,uint256 g, uint256 n, uint256 at) = pool.principalQuote(carol);
        assertEq(g + n, 0);
        assertEq(at, (t / 1 days + 1) * 1 days);
        assertTrue(pool.isQualifiedReferrer(carol));
        uint256 c0 = coin.balanceOf(carol);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.BodyQueued(carol, 3_000e18, 0);
        vm.prank(carol);
        pool.withdrawPrincipalChecked(0, t, 3_000e18, true); // queued only
        assertEq(coin.balanceOf(carol), c0);
        assertEq(pool.getPosition(carol).bodyQueued, 3_000e18);
        assertEq(pool.getPosition(carol).principal, 0);
        assertFalse(pool.isQualifiedReferrer(carol)); // its body no longer earns
        vm.prank(carol);
        vm.expectRevert(JetFiPool.BodyBudgetExhausted.selector);
        pool.withdrawPrincipal();

        vm.warp(at); t = at; // next UTC day: fresh budget from the current free balance
        assertEq(pool.bodyBudgetToday(), pool.freeBalance() * 500 / 10_000);
        _withdraw(carol);
        assertEq(pool.principalOf(carol), 0);
        vm.prank(bob);
        vm.expectRevert(JetFiPool.WithdrawCooldown.selector); // bob's 24h are per wallet
        pool.withdrawPrincipal();
    }

    /// Owner requirement: ROI payouts never depend on the body budget. With today's budget used up,
    /// claims pay exactly what they would pay in an identical pool where nobody touched the budget
    /// (same free balance), and the cooldown/5% rules of claims are unchanged.
    function test_ClaimsIgnoreBodyBudget() public {
        _deposit(lp, 100_000e18, address(0));
        _deposit(alice, 100_000e18, address(0));
        _deposit(bob, 2_000e18, address(0));
        _warp(30 days);
        _withdraw(alice); // takes the whole day's budget
        assertEq(pool.bodyBudgetToday(), 0);
        uint256 free = pool.freeBalance();
        uint256 owed = pool.pendingEarnings(bob);
        uint256 limit = free * 500 / 10_000;
        uint256 gross = owed < limit ? owed : limit;
        uint256 b0 = coin.balanceOf(bob);
        vm.prank(bob);
        pool.claim();
        assertEq(coin.balanceOf(bob) - b0, gross - gross * 1_000 / 10_000); // claim fee 10%, nothing else
        vm.prank(alice);
        pool.claim(); // alice's frozen ROI is a claim too: not blocked by the budget she used up
        assertEq(pool.bodyBudgetToday(), 0); // and claims do not consume it
    }

    /// principalQuote predicts every call while the budget is shared: the first wallet's full body and
    /// the second wallet's partial remainder add up to exactly the day's budget.
    function test_BodyBudgetQuoteMatchesCall() public {
        _deposit(lp, 20_000e18, address(0));
        _deposit(alice, 400e18, address(0));
        _deposit(bob, 600e18, address(0));
        _warp(30 days);
        uint256 budget = pool.bodyBudgetToday();
        (, uint256 qa, uint256 na,) = pool.principalQuote(alice);
        uint256 a0 = coin.balanceOf(alice);
        _withdraw(alice);
        assertEq(coin.balanceOf(alice) - a0, na);
        assertEq(qa, 400e18);
        (, uint256 qb, uint256 nb,) = pool.principalQuote(bob);
        uint256 b0 = coin.balanceOf(bob);
        _withdraw(bob);
        assertEq(coin.balanceOf(bob) - b0, nb);
        assertEq(qb, 600e18 - pool.principalOf(bob));
        assertLt(qb, 600e18);
        assertEq(qa + qb, budget);
    }

    /// Rate threshold 50%: full 2.5% while free >= 50% of earning principal, linear below, floor
    /// 0.25%. A solo depositor claiming daily drains the pool through the threshold.
    function test_RateThresholdIsFiftyPercentCoverage() public {
        _deposit(alice, 1_000e18, address(0));
        assertEq(pool.dailyRateBps(), 250); // coverage 95%
        bool sawLinear;
        for (uint256 i; i < 90; ++i) {
            _warp(1 days);
            vm.prank(alice);
            try pool.claim() {} catch {}
            uint256 free = pool.freeBalance();
            uint256 tap = pool.totalActivePrincipal();
            if (tap == 0) break;
            uint256 linear = 250 * free * 10_000 / (tap * 5_000);
            uint256 expect = linear > 250 ? 250 : linear < 25 ? 25 : linear;
            assertEq(pool.dailyRateBps(), expect);
            if (free * 2 >= tap) assertEq(pool.dailyRateBps(), 250);
            if (free * 2 < tap && free * 10 >= tap) {
                sawLinear = true; // between 10% and 50%: v2 paid the full rate here, v3 tapers
                assertLt(pool.dailyRateBps(), 250);
            }
        }
        assertTrue(sawLinear);
    }

    /// Own 5-wallet chain (Pilots + a Commander at L1): deposit through it, wait out the lock without
    /// claiming, withdraw the body and cash every referral credit after the 10% withdraw tax. v3.1 body
    /// fee 15%: 85% + 14.4% = 99.4% of the deposit before the passes, so the round trip is strictly
    /// loss-making even before pass costs (it was 104.4% at the 10% fee). ROI accrued meanwhile is
    /// left out: an honest depositor earns it too. The instant round trip through exit() stays a loss
    /// as well (JetFiPool.t.sol).
    function test_SelfChain30DayRoundTripBound() public {
        (address[5] memory u, uint256 passCost) = _ownChain();
        (uint256 bodyCash, uint256 refCash) = _roundTrip(u, 100_000e18);
        assertEq(bodyCash, 85_000e18);
        assertEq(refCash, 14_400e18);
        assertEq(bodyCash + refCash, 99_400e18);  // < deposit before pass costs
        assertEq(100_000e18 - bodyCash - refCash, 600e18); // loses 600, plus the 1,200 of passes
        assertEq(passCost, 1_200e18); // 4 Pilots x 50 + a Commander 1,000
        assertGt(pool.pendingEarnings(_d()), 0); // ROI is the only gain, as for any depositor
    }

    /// Fuzz over deposit sizes (minDeposit .. 2M, body paid over as many days as the budget needs):
    /// body cash + net referral credits < deposit, and with the passes the loss is >= 0.6% + passes.
    function testFuzz_SelfChainRoundTripLoses(uint96 amount) public {
        uint256 a = bound(amount, 50e18, 2_000_000e18);
        (address[5] memory u, uint256 passCost) = _ownChain();
        (uint256 bodyCash, uint256 refCash) = _roundTrip(u, a);
        assertLt(bodyCash + refCash, a);
        assertLe(bodyCash + refCash, a * 9_940 / 10_000 + 100); // rounding: a few wei per call and credit
        assertLt(bodyCash + refCash, a + passCost);
    }

    function _d() internal returns (address) { return makeAddr("d"); }

    function _ownChain() internal returns (address[5] memory u, uint256 passCost) {
        for (uint256 i; i < 5; ++i) {
            u[i] = _user(string(abi.encodePacked("u", vm.toString(i))));
            uint256 b0 = coin.balanceOf(u[i]);
            vm.prank(u[i]);
            pool.buyPass(i == 4 ? 3 : 1);
            passCost += b0 - coin.balanceOf(u[i]);
            _deposit(u[i], 50e18, i == 0 ? address(0) : u[i - 1]);
        }
    }

    /// Deposit `a` through the chain into a deep pool, wait 30 days, pull the whole body (daily calls),
    /// return the body cash and the chain's referral credits from it net of the 10% withdraw tax.
    function _roundTrip(address[5] memory u, uint256 a) internal returns (uint256 bodyCash, uint256 refCash) {
        address d = _user("d");
        coin.mint(d, a);
        uint256 start = coin.balanceOf(d);
        uint256[5] memory r0;
        for (uint256 i; i < 5; ++i) r0[i] = pool.referralBalance(u[i]);
        _deposit(d, a, u[4]);
        _deposit(lp, 2_200_000e18, address(0)); // deep pool
        _warp(30 days);
        for (uint256 k; pool.principalOf(d) > 0; ++k) {
            _withdraw(d);
            _warp(1 days);
            assertLt(k, 60);
        }
        for (uint256 i; i < 5; ++i) {
            uint256 fromD = pool.referralBalance(u[i]) - r0[i];
            refCash += fromD - fromD * 1_000 / 10_000;
        }
        bodyCash = coin.balanceOf(d) + a - start;
    }

    /// Fuzz: every successful call pays exactly min(body, 5% of free), 85% net, 5% reserved, 10% kept;
    /// the quote predicts it; nothing before unlockAt or within 24h of the previous call.
    function testFuzz_WithdrawPrincipalFollowsRule(uint96 amount, uint96 lpAmount, uint32 wait, uint8 calls) public {
        uint256 a = bound(amount, 1e18, 1_000_000e18);
        uint256 l = bound(lpAmount, 0, 5_000_000e18);
        if (l >= 1e18) _deposit(lp, l, address(0));
        _deposit(alice, a, address(0));
        uint256 unlockAt = t + 30 days;
        _warp(bound(wait, 0, 40 days));
        uint256 n = bound(calls, 1, 6);
        uint256 last;
        for (uint256 i; i < n; ++i) {
            if (!pool.getPosition(alice).active) break;
            uint256 body = pool.principalOf(alice);
            (, uint256 qGross, uint256 qNet, uint256 at) = pool.principalQuote(alice);
            uint256 free = pool.freeBalance();
            uint256 fees0 = pool.pendingFees();
            uint256 bal0 = coin.balanceOf(alice);
            vm.prank(alice);
            try pool.withdrawPrincipal() {
                assertGe(t, unlockAt);
                assertGe(t, at);
                if (last != 0) assertGe(t, last + 1 days);
                last = t;
                uint256 gross = body - pool.principalOf(alice);
                uint256 limit = free * 500 / 10_000; // per wallet and, alone, the whole day's budget
                assertEq(gross, body < limit ? body : limit);
                assertEq(gross, qGross);
                uint256 fee = gross * 500 / 10_000;
                uint256 kept = gross * 1_000 / 10_000;
                assertEq(coin.balanceOf(alice) - bal0, gross - fee - kept);
                assertEq(coin.balanceOf(alice) - bal0, qNet);
                assertEq(pool.pendingFees() - fees0, fee);
                assertEq(free - pool.freeBalance(), gross - kept);
            } catch (bytes memory err) {
                bytes4 sel = bytes4(err);
                if (sel == JetFiPool.StillLocked.selector) assertLt(t, unlockAt);
                else if (sel == JetFiPool.WithdrawCooldown.selector) assertLt(t, last + 1 days);
                else assertEq(sel, JetFiPool.NothingToWithdraw.selector);
            }
            _warp(i % 2 == 0 ? 1 days : 12 hours);
        }
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
    }
}
