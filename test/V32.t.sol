// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// v3.2 (AUDIT.md, "Mechanics"): two body buckets (a top-up relocks only itself and
/// the still-locked body), withdrawing the matured body queues it and shrinks the position pro rata
/// (the rest keeps earning), reinvest() = new earning tranche with its own ROI cap, 10% fee (5% team +
/// up to 5% referral out of the fee), earning principal <= 3x earning body, top-up rescale counts the
/// used cap once (capLeft).
contract V32Test is Test {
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
            coin.mint(users[i], 100_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = 20_000 days + 1 hours;
        vm.warp(t);
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    function _user(string memory name) internal returns (address u) {
        u = makeAddr(name);
        coin.mint(u, 100_000_000e18);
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

    function _reinvest(address u) internal {
        vm.prank(u);
        pool.reinvest();
    }

    function _pos(address u) internal view returns (JetFiPool.Position memory) {
        return pool.getPosition(u);
    }

    /// Deep pool: coverage far above 50%, so the rate stays at 2.5% (lp's own principal counted);
    /// below the epoch-1 threshold (250k), so new tranches get the 150% cap.
    function _deep() internal { _deposit(lp, 200_000e18, address(0)); }

    function _buckets(address u) internal view returns (uint256 locked, uint256 matured, uint256 queued) {
        (locked, matured, queued,) = pool.bodyBuckets(u);
    }

    function _left(address u) internal view returns (uint256) {
        JetFiPool.Position memory p = _pos(u);
        return p.baseCap - p.paid - p.accrued;
    }

    function test_V32Constants() public view {
        assertEq(pool.REINVEST_FEE_BPS(), 1000);
        assertEq(pool.REINVEST_TEAM_BPS(), 500);
        assertEq(pool.REINVEST_REF_SCALE_BPS(), 3125);
        assertEq(pool.MAX_REINVEST_MULTIPLE(), 3);
        // max referral on a reinvest (Commander L1 10% + 3 + 1.5 + 1 + 0.5 = 16%) x scale = 5% < fee
        uint256 maxRef = (1000 + 300 + 150 + 100 + 50) * pool.REINVEST_REF_SCALE_BPS() / 10_000;
        assertEq(maxRef, 500);
        assertEq(maxRef + pool.REINVEST_TEAM_BPS(), pool.REINVEST_FEE_BPS());
    }

    // ─── Buckets ────────────────────────────────────────────────────────────────────────────

    function test_TopUpWhileLockedJoinsLockedBucket() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(10 days);
        _deposit(alice, 500e18, address(0));
        (uint256 locked, uint256 matured, uint256 queued, uint64 unlockAt) = pool.bodyBuckets(alice);
        assertEq(locked, 1_500e18);
        assertEq(matured, 0);
        assertEq(queued, 0);
        assertEq(unlockAt, t + 30 days);
        _warp(25 days); // 35 days after the first deposit: still locked with the top-up
        vm.expectRevert(JetFiPool.StillLocked.selector);
        _withdraw(alice);
        _warp(5 days);
        (locked, matured,,) = pool.bodyBuckets(alice);
        assertEq(locked, 0);
        assertEq(matured, 1_500e18);
    }

    function test_TopUpAfterMaturityDoesNotRelockMaturedBody() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(31 days);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PrincipalLocked(alice, 500e18, uint64(t + 30 days));
        _deposit(alice, 500e18, address(0));
        (uint256 locked, uint256 matured, uint256 queued) = _buckets(alice);
        assertEq(locked, 500e18);
        assertEq(matured, 1_000e18);
        assertEq(queued, 0);
        assertEq(locked + matured + queued, pool.principalOf(alice));
        // the matured 1,000 comes out now; the 500 keeps earning until it matures
        uint256 b0 = coin.balanceOf(alice);
        _withdraw(alice);
        assertEq(coin.balanceOf(alice) - b0, 850e18);
        (locked, matured, queued) = _buckets(alice);
        assertEq(locked, 500e18);
        assertEq(matured + queued, 0);
        assertGt(_pos(alice).principal, 0);
        _warp(1 days);
        assertGt(pool.pendingEarnings(alice), _pos(alice).accrued); // the locked bucket still earns
    }

    function test_ReferralReinvestJoinsLockedBucket() public {
        _deep();
        _deposit(bob, 1_000e18, address(0));
        _deposit(alice, 10_000e18, bob); // bob earns 600
        _warp(31 days);
        vm.prank(bob);
        pool.reinvestReferral();
        (uint256 locked, uint256 matured,) = _buckets(bob);
        assertEq(locked, 600e18);
        assertEq(matured, 1_000e18);
    }

    // ─── Pro-rata withdrawal ────────────────────────────────────────────────────────────────

    /// Deposit 1,000 (cap 1,500), 35 days later top up 1,000: the old principal is rescaled
    /// (625 left of 1,500 -> 416.67 kept), then withdrawing the matured 1,000 of 2,000 earning body
    /// halves principal, remaining cap and capLeft. The locked half keeps its speed.
    function test_WithdrawShrinksProRataRestKeepsEarning() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(35 days);
        _deposit(alice, 1_000e18, address(0));
        JetFiPool.Position memory p = _pos(alice);
        assertEq(p.paid + p.accrued, 875e18);
        assertApproxEqAbs(p.principal, 1_416_666_666_666_666_666_666, 1);
        assertEq(p.baseCap, 3_000e18);
        assertEq(p.capLeft, 2_125e18);
        uint256 tap0 = pool.totalActivePrincipal();

        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.BodyQueued(alice, 1_000e18, 1_000e18);
        _withdraw(alice);
        p = _pos(alice);
        assertApproxEqAbs(p.principal, 708_333_333_333_333_333_333, 1);
        assertEq(p.baseCap - p.paid - p.accrued, 1_062.5e18); // 2,125 left -> half
        assertEq(p.capLeft, 1_062.5e18);
        assertEq(p.paid + p.accrued, 875e18); // earned stays earned
        assertApproxEqAbs(tap0 - pool.totalActivePrincipal(), 708_333_333_333_333_333_333, 1);
        assertEq(p.bodyQueued, 0); // 1,000 <= 5% of free and of today's budget: paid at once
        assertEq(p.principalWithdrawn, 1_000e18);
        assertFalse(p.capped);

        uint256 acc0 = pool.pendingEarnings(alice);
        _warp(1 days);
        assertApproxEqAbs(pool.pendingEarnings(alice) - acc0, 17_708_333_333_333_333_333, 1e6); // 708.33 x 2.5%
        // the locked half matures 30 days after the top-up
        _warp(29 days);
        _withdraw(alice);
        p = _pos(alice);
        assertEq(p.principal, 0);
        assertTrue(p.capped);
        assertEq(p.baseCap, p.paid + p.accrued);
        assertEq(pool.principalOf(alice), 0);
        assertTrue(p.active); // accrued earnings left
        vm.prank(alice);
        pool.claim();
        assertFalse(_pos(alice).active);
    }

    function test_FullWithdrawalStopsEarningsKeepsAccrued() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(31 days);
        uint256 tap0 = pool.totalActivePrincipal();
        _withdraw(alice);
        JetFiPool.Position memory p = _pos(alice);
        assertEq(p.principal, 0);
        assertTrue(p.capped);
        assertEq(tap0 - pool.totalActivePrincipal(), 1_000e18);
        assertEq(p.accrued, 775e18);
        _warp(5 days);
        assertEq(pool.pendingEarnings(alice), 775e18);
        assertFalse(pool.isQualifiedReferrer(alice));
    }

    // JF-02: при изменении условий не затрагиваем ни начисления, ни очередь, ни бюджет.
    function test_CheckedWithdrawalBoundaries() public {
        _deposit(alice, 1_000e18, address(0));
        _warp(31 days);
        (, uint256 gross, uint256 net,) = pool.principalQuote(alice);
        assertGt(net, 0);
        assertLt(gross, 1_000e18);
        bytes32 original = keccak256(abi.encode(_pos(alice)));
        uint256 budget = pool.bodyBudgetToday();
        uint256 balance = coin.balanceOf(alice);
        vm.startPrank(alice);
        vm.expectRevert(JetFiPool.WithdrawalQuoteChanged.selector);
        pool.withdrawPrincipalChecked(net, t - 1, 1_000e18, false);
        vm.expectRevert(JetFiPool.WithdrawalQuoteChanged.selector);
        pool.withdrawPrincipalChecked(net, t, 999e18, false);
        vm.expectRevert(JetFiPool.WithdrawalQuoteChanged.selector);
        pool.withdrawPrincipalChecked(net + 1, t, 1_000e18, true);
        assertEq(keccak256(abi.encode(_pos(alice))), original);
        assertEq(pool.bodyBudgetToday(), budget);
        assertEq(coin.balanceOf(alice), balance);
        pool.withdrawPrincipalChecked(net, t, 1_000e18, false);
        assertEq(coin.balanceOf(alice) - balance, net);
        assertEq(_pos(alice).bodyQueued, 1_000e18 - gross);
        _warp(23 hours); // уже новые сутки UTC, но ещё не прошли 24 ч
        (,, uint256 quoted, uint256 availableAt) = pool.principalQuote(alice);
        assertGt(quoted, 0);
        assertGt(availableAt, t);
        vm.expectRevert(JetFiPool.WithdrawCooldown.selector);
        pool.withdrawPrincipalChecked(0, t, 0, true);
        vm.stopPrank();
    }

    /// Today's budget is gone: the call still queues the matured body (it stops earning), pays 0 and
    /// starts no cooldown; a second call the same day reverts BodyBudgetExhausted; tomorrow it pays.
    function test_QueueOnlyCallWhenBudgetUsedUp() public {
        _deposit(lp, 100_000e18, address(0));
        _deposit(bob, 100_000e18, address(0));
        _deposit(alice, 1_000e18, address(0));
        _warp(31 days);
        (,, uint256 oldNet,) = pool.principalQuote(alice);
        assertGt(oldNet, 0);
        _withdraw(bob); // 5% of free = the whole daily budget
        bytes32 original = keccak256(abi.encode(_pos(alice)));
        vm.startPrank(alice);
        vm.expectRevert(JetFiPool.WithdrawalQuoteChanged.selector);
        pool.withdrawPrincipal();
        vm.expectRevert(JetFiPool.WithdrawalQuoteChanged.selector);
        pool.withdrawPrincipalChecked(0, t, 1_000e18, false);
        vm.expectRevert(JetFiPool.WithdrawalQuoteChanged.selector);
        pool.withdrawPrincipalChecked(oldNet, t, 1_000e18, true);
        vm.stopPrank();
        assertEq(keccak256(abi.encode(_pos(alice))), original);
        assertEq(pool.bodyBudgetToday(), 0);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.BodyQueued(alice, 1_000e18, 0);
        vm.prank(alice);
        pool.withdrawPrincipalChecked(0, t, 1_000e18, true);
        JetFiPool.Position memory p = _pos(alice);
        assertEq(p.bodyQueued, 1_000e18);
        assertEq(p.principalWithdrawn, 0);
        assertEq(p.lastWithdrawAt, 0);
        assertEq(p.principal, 0);
        (uint256 locked, uint256 matured, uint256 queued) = _buckets(alice);
        assertEq(locked + matured, 0);
        assertEq(queued, 1_000e18);
        vm.expectRevert(JetFiPool.BodyBudgetExhausted.selector);
        _withdraw(alice);
        (, uint256 gross,, uint256 at_) = pool.principalQuote(alice);
        assertEq(gross, 0);
        assertEq(at_, (t / 1 days + 1) * 1 days);
        _warp(1 days);
        uint256 b0 = coin.balanceOf(alice);
        _withdraw(alice);
        assertEq(coin.balanceOf(alice) - b0, 850e18);
    }

    function test_StillLockedAndNothingToWithdraw() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        vm.expectRevert(JetFiPool.StillLocked.selector);
        _withdraw(alice);
        (uint256 body, uint256 gross,, uint256 at_) = pool.principalQuote(alice);
        assertEq(body, 1_000e18);
        assertEq(gross, 0);
        assertEq(at_, t + 30 days);
    }

    /// A top-up between partial payouts (queue still paying) is allowed and earns; the queue is not
    /// touched by it and the top-up gets its own lock.
    function test_TopUpWhileQueueIsPaidOut() public {
        _deposit(lp, 20_000e18, address(0));
        _deposit(alice, 10_000e18, address(0));
        _warp(31 days);
        _withdraw(alice); // pays 5% of free, the rest stays queued
        JetFiPool.Position memory p = _pos(alice);
        assertGt(p.bodyQueued, 0);
        assertEq(p.principal, 0);
        _deposit(alice, 1_000e18, address(0));
        p = _pos(alice);
        assertEq(p.principal, 1_000e18);
        (uint256 locked, uint256 matured, uint256 queued) = _buckets(alice);
        assertEq(locked, 1_000e18);
        assertEq(matured, 0);
        assertEq(queued, p.bodyQueued);
        assertTrue(pool.isQualifiedReferrer(alice));
    }

    /// Fuzz: a body withdrawal never raises the cap or the remaining cap per unit of principal,
    /// keeps accrued earnings, and keeps the bucket identity.
    function testFuzz_WithdrawNeverInflatesCap(uint96 a, uint96 b, uint32 w1, uint32 w2, bool reinvestFirst) public {
        uint256 x = bound(a, 50e18, 1_000_000e18);
        uint256 y = bound(b, 1e18, 1_000_000e18);
        _deep();
        _deposit(alice, x, address(0));
        _warp(bound(w1, 1 days, 80 days));
        if (reinvestFirst) { vm.prank(alice); try pool.reinvest() {} catch {} }
        _deposit(alice, y, address(0));
        _warp(bound(w2, 0, 70 days));
        vm.prank(alice);
        pool.poke(alice);
        JetFiPool.Position memory p0 = _pos(alice);
        uint256 left0 = p0.baseCap - p0.paid - p0.accrued;
        uint256 earning0 = pool.principalOf(alice) - p0.bodyQueued;
        vm.prank(alice);
        try pool.withdrawPrincipal() {} catch { return; }
        JetFiPool.Position memory p1 = _pos(alice);
        uint256 left1 = p1.baseCap - p1.paid - p1.accrued;
        uint256 earning1 = pool.principalOf(alice) - p1.bodyQueued;
        assertLe(p1.baseCap, p0.baseCap);
        assertEq(p1.paid + p1.accrued, p0.paid + p0.accrued);
        assertLe(left1, left0);
        assertLe(p1.principal, p0.principal);
        // left / principal and capLeft / principal never grow (rounding down both sides: 1 wei slack)
        assertLe(left1 * earning0, left0 * earning1 + earning0);
        assertLe(p1.principal * earning0, p0.principal * earning1 + earning0);
        assertLe(p1.principal, (pool.principalOf(alice) - p1.bodyQueued) * 3);
        assertLe(left1, p1.capLeft);
        (uint256 locked, uint256 matured, uint256 queued) = _buckets(alice);
        assertEq(locked + matured + queued, pool.principalOf(alice));
    }

    // ─── Reinvest ───────────────────────────────────────────────────────────────────────────

    function test_ReinvestAddsTrancheFeeReferralTurnover() public {
        _deep();
        _deposit(bob, 1_000e18, address(0));
        _deposit(alice, 1_000e18, bob);
        _warp(10 days);
        uint256 life0 = pool.lifetimeDeposits();
        uint256 vol0 = pool.firstLineVolume(bob);
        uint256 fees0 = pool.pendingFees();
        uint256 ref0 = pool.referralBalance(bob);
        uint256 free0 = pool.freeBalance();
        (uint256 qa, uint256 qn, uint256 qf,) = pool.reinvestQuote(alice);
        vm.expectEmit(true, true, false, true, address(pool));
        emit JetFiPool.ReferralCredited(bob, alice, 4.6875e18, 1); // 250 x 6% x 31.25%
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.Reinvested(alice, 250e18, 225e18, 12.5e18, 4.6875e18, 0);
        _reinvest(alice);
        assertEq(qa, 250e18);
        assertEq(qn, 225e18);
        assertEq(qf, 25e18);
        JetFiPool.Position memory p = _pos(alice);
        assertEq(p.principal, 1_225e18);
        assertEq(p.baseCap, 1_500e18 + 337.5e18);
        assertEq(p.paid, 250e18);
        assertEq(p.accrued, 0);
        assertEq(p.reinvested, 250e18);
        assertEq(p.capLeft, 1_500e18 + 337.5e18); // no rescale on reinvest
        assertEq(pool.principalOf(alice), 1_000e18); // not body
        assertEq(pool.lifetimeDeposits() - life0, 250e18);
        assertEq(pool.firstLineVolume(bob) - vol0, 250e18);
        assertEq(pool.pendingFees() - fees0, 12.5e18);
        assertEq(pool.referralBalance(bob) - ref0, 4.6875e18);
        assertEq(free0 - pool.freeBalance(), 12.5e18 + 4.6875e18); // the rest of the fee stays free
        assertEq(pool.cashPayoutCap(alice), 1_587.5e18); // 1,837.5 cap - 250 reinvested
    }

    function test_ReinvestIsNotBodyAndShrinksWithIt() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(10 days);
        _reinvest(alice);
        _warp(21 days);
        uint256 b0 = coin.balanceOf(alice);
        _withdraw(alice);
        assertEq(coin.balanceOf(alice) - b0, 850e18); // the body only
        JetFiPool.Position memory p = _pos(alice);
        assertEq(p.principal, 0); // the reinvested tranche went with the body
        assertTrue(p.capped);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NoRoomToReinvest.selector);
        pool.reinvest();
    }

    function test_ReinvestCeilingThreeTimesBody() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        bool hit;
        for (uint256 d; d < 120; ++d) {
            _warp(1 days);
            vm.prank(alice);
            try pool.reinvest() {} catch (bytes memory err) {
                assertEq(bytes4(err), JetFiPool.NoRoomToReinvest.selector);
                hit = true;
                break;
            }
            assertLe(_pos(alice).principal, 3_000e18);
        }
        assertTrue(hit);
        assertEq(_pos(alice).principal, 3_000e18);
        (uint256 amount,,, uint256 room) = pool.reinvestQuote(alice);
        assertEq(amount, 0);
        assertEq(room, 0);
        // claims still work, and a top-up raises the ceiling
        vm.prank(alice);
        pool.claim();
        _deposit(alice, 100e18, address(0));
        _warp(1 days);
        _reinvest(alice);
        assertLe(_pos(alice).principal, 3 * pool.principalOf(alice));
    }

    function test_ReinvestUncapsCappedPosition() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(70 days);
        vm.prank(alice);
        pool.poke(alice);
        JetFiPool.Position memory p = _pos(alice);
        assertTrue(p.capped);
        assertEq(p.accrued, 1_500e18);
        uint256 tap0 = pool.totalActivePrincipal();
        _reinvest(alice); // 1,500 > ceiling room 3,000? no: room 3,000 (exhausted principal dropped)
        p = _pos(alice);
        assertFalse(p.capped);
        assertEq(p.principal, 1_350e18);
        assertEq(pool.totalActivePrincipal() - tap0, 1_350e18);
        assertEq(p.baseCap - p.paid - p.accrued, 2_025e18);
        assertEq(p.capLeft, 2_025e18);
    }

    function test_ReinvestCountsTowardEpoch() public {
        _deposit(lp, 239_000e18, address(0));
        _deposit(alice, 10_000e18, address(0));
        assertEq(pool.epoch(), 0);
        _warp(10 days);
        _reinvest(alice); // 2,500 -> lifetime 251,500
        assertEq(pool.epoch(), 1);
        JetFiPool.Position memory p = _pos(alice);
        assertEq(p.baseCap, 15_000e18 + 2_250e18 * 12_000 / 10_000); // the tranche got the epoch-1 cap
    }

    /// Accrued earnings are not backed; the fee is reserved out of free balance, so a reinvest takes
    /// at most the free balance (here 950 free vs 1,500 accrued).
    function test_ReinvestLimitedByFreeBalance() public {
        _deposit(alice, 1_000e18, address(0));
        _warp(60 days);
        assertEq(pool.pendingEarnings(alice), 1_500e18);
        uint256 free = pool.freeBalance();
        assertEq(free, 950e18);
        (uint256 amount,,,) = pool.reinvestQuote(alice);
        assertEq(amount, free);
        _reinvest(alice);
        assertEq(_pos(alice).reinvested, 950e18);
        assertEq(_pos(alice).accrued, 550e18);
        assertEq(pool.freeBalance(), 950e18 - 47.5e18 - 0); // team 5%, no upline
    }

    /// Exit within the window refunds reinvested earnings on exit terms (70%, 80% cash cap of fresh)
    /// and rolls back lifetimeDeposits and the upline's volume by the refund basis.
    function test_ExitAfterReinvestRollsBackTurnover() public {
        _deep();
        _deposit(bob, 1_000e18, address(0));
        uint256 life0 = pool.lifetimeDeposits();
        uint256 vol0 = pool.firstLineVolume(bob);
        _deposit(alice, 1_000e18, bob);
        _warp(6 days);
        _reinvest(alice); // 150
        uint256 b0 = coin.balanceOf(alice);
        vm.prank(alice);
        pool.exit();
        assertEq(coin.balanceOf(alice) - b0, 800e18); // 0.7 x 1,150 = 805 -> 80% cash cap
        assertEq(pool.lifetimeDeposits(), life0);
        assertEq(pool.firstLineVolume(bob), vol0);
    }

    function _commanderChain() internal returns (address[5] memory u) {
        for (uint256 i; i < 5; ++i) {
            u[i] = _user(string(abi.encodePacked("c", vm.toString(i))));
            vm.prank(u[i]);
            pool.buyPass(3); // Commander everywhere: L1 10%, levels 3-5 open
            _deposit(u[i], 50e18, i == 0 ? address(0) : u[i - 1]);
        }
    }

    /// The best own chain (all Commanders, all qualified) gets back exactly 5% of a reinvest: half the
    /// fee. Reinvesting through an own chain always loses at least the 5% team part.
    function test_SelfChainReinvestGetsHalfTheFee() public {
        _deep();
        address[5] memory u = _commanderChain();
        address d = _user("d");
        _deposit(d, 100_000e18, u[4]);
        _warp(4 days);
        uint256[5] memory r0;
        for (uint256 i; i < 5; ++i) r0[i] = pool.referralBalance(u[i]);
        _reinvest(d); // 10,000
        uint256 refs;
        for (uint256 i; i < 5; ++i) refs += pool.referralBalance(u[i]) - r0[i];
        assertEq(refs, 500e18);
        assertEq(_pos(d).reinvested, 10_000e18);
    }

    /// Fuzz (owner's invariant): for any amount, passes and qualification of the chain, the referral
    /// credited on a reinvest is <= 5% and strictly below the 10% fee, so own-chain reinvest is net
    /// negative: the reinvestor loses fee - referral >= 5% of the amount.
    function testFuzz_SelfChainReinvestAlwaysNetNegative(uint96 dep, uint8 passes, uint32 wait, uint8 dropQual) public {
        _deep();
        address[5] memory u;
        for (uint256 i; i < 5; ++i) {
            u[i] = _user(string(abi.encodePacked("f", vm.toString(i))));
            uint8 tier = uint8((passes >> (i % 4) * 2) % 4);
            if (tier != 0) { vm.prank(u[i]); pool.buyPass(tier); }
            if ((dropQual >> i) & 1 == 0 || tier == 0) _deposit(u[i], 50e18, i == 0 ? address(0) : u[i - 1]);
            else if (i != 0 && pool.canBeUpline(u[i - 1])) _deposit(u[i], 1e18, u[i - 1]); // dust: unqualified
            else _deposit(u[i], 1e18, address(0));
        }
        address d = _user("d");
        uint256 a = bound(dep, 50e18, 5_000_000e18);
        address up = pool.canBeUpline(u[4]) ? u[4] : address(0);
        _deposit(d, a, up);
        _warp(bound(wait, 1 hours, 50 days));
        uint256 refs0;
        for (uint256 i; i < 5; ++i) refs0 += pool.referralBalance(u[i]);
        uint256 fees0 = pool.pendingFees();
        vm.prank(d);
        try pool.reinvest() {} catch { return; }
        uint256 amount = _pos(d).reinvested;
        uint256 refs;
        for (uint256 i; i < 5; ++i) refs += pool.referralBalance(u[i]);
        refs -= refs0;
        assertLe(refs, amount * 500 / 10_000);
        assertLt(refs, amount * 1_000 / 10_000);
        assertEq(pool.pendingFees() - fees0, amount * 500 / 10_000);
        // net for the owner of the whole chain: fee paid minus referral got back >= 5% of the amount
        assertGe(amount * 1_000 / 10_000 - refs, amount * 500 / 10_000);
    }

    // ─── Rescale fix ────────────────────────────────────────────────────────────────────────

    /// v3.1 recounted the used cap on every top-up. Two top-ups in a row now rescale the old
    /// principal once: the second one keeps it (nothing was used in between).
    function test_RepeatedTopUpsCountUsageOnce() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(20 days); // 500 of 1,500 used
        _deposit(alice, 1e18, address(0));
        uint256 p1 = _pos(alice).principal;
        assertApproxEqAbs(p1, 666_666_666_666_666_666_666 + 1e18, 1);
        _deposit(alice, 1e18, address(0));
        assertEq(_pos(alice).principal, p1 + 1e18); // v3.1: x 1,001.5 / 1,501.5 again
    }

    /// Reinvest right before a top-up gains nothing: reinvest -> top-up and top-up -> reinvest give the
    /// same principal, cap and capLeft (rounding aside).
    function test_ReinvestBeforeTopUpGainsNothing() public {
        _deep();
        address carol = _user("carol");
        _deposit(alice, 1_000e18, address(0));
        _deposit(carol, 1_000e18, address(0));
        _warp(20 days); // 500 accrued each
        _reinvest(alice);
        _deposit(alice, 1_000e18, address(0));
        _deposit(carol, 1_000e18, address(0));
        _reinvest(carol);
        JetFiPool.Position memory a = _pos(alice);
        JetFiPool.Position memory c = _pos(carol);
        assertApproxEqAbs(a.principal, c.principal, 2);
        assertEq(a.baseCap, c.baseCap);
        assertApproxEqAbs(a.capLeft, c.capLeft, 2);
        assertApproxEqAbs(a.principal, 2_116_666_666_666_666_666_666, 2); // 1,450 x 1,675 / 2,175 + 1,000
        assertEq(a.capLeft, 3_175e18);
    }

    /// A reinvest at epoch 1 must not make a same-block top-up consume the untouched new cap.
    function test_ReinvestAndTopUpOrderAfterEpochChange() public {
        _deep(); // 200k lifetime, epoch 0
        address carol = _user("carol_epoch");
        _deposit(alice, 1_000e18, address(0));
        _deposit(carol, 1_000e18, address(0));
        _warp(20 days); // both accrued 500 against an epoch-0 cap of 1,500
        _deposit(lp, 48_000e18, address(0)); // threshold 250k, now epoch 1
        assertEq(pool.epoch(), 1);
        _reinvest(alice); // 500 gross -> 450 principal, 540 cap at epoch 1
        _deposit(alice, 1_000e18, address(0));
        _deposit(carol, 1_000e18, address(0));
        _reinvest(carol);
        JetFiPool.Position memory a = _pos(alice);
        JetFiPool.Position memory c = _pos(carol);
        assertEq(a.baseCap, 3_240e18);
        assertEq(c.baseCap, a.baseCap);
        assertEq(c.capLeft, a.capLeft);
        assertApproxEqAbs(a.principal, c.principal, 2);
    }

    /// Fuzz: after one or two epoch changes, reinvest -> top-up and top-up -> reinvest give the same
    /// principal, cap, capLeft and the same later earnings; left <= capLeft holds throughout.
    function testFuzz_ReinvestTopUpCommuteAcrossEpochs(uint256 a, uint256 b, uint256 daysIn, uint8 cross) public {
        // the four operations themselves (<= 5a + 2b = 40k) must not cross a threshold: an epoch change
        // between them legitimately gives the later tranche the lower cap
        a = bound(a, 100e18, 5_000e18);
        b = bound(b, 50e18, 7_500e18);
        daysIn = bound(daysIn, 1, 40);
        cross = uint8(bound(cross, 0, 2));
        _deep();
        address carol = _user("carol_fuzz");
        _deposit(alice, a, address(0));
        _deposit(carol, a, address(0));
        _warp(daysIn * 1 days);
        if (cross == 1) _deposit(lp, 60_000e18, address(0)); // >= 250k: epoch 1
        if (cross == 2) _deposit(lp, 800_000e18, address(0)); // >= 1M: epoch 2
        _reinvest(alice);
        _deposit(alice, b, address(0));
        _deposit(carol, b, address(0));
        _reinvest(carol);
        JetFiPool.Position memory x = _pos(alice);
        JetFiPool.Position memory y = _pos(carol);
        assertEq(x.baseCap, y.baseCap);
        assertEq(x.paid, y.paid);
        assertApproxEqAbs(x.principal, y.principal, 4);
        assertApproxEqAbs(x.capLeft, y.capLeft, 4);
        assertLe(x.baseCap - x.paid - x.accrued, x.capLeft);
        assertLe(y.baseCap - y.paid - y.accrued, y.capLeft);
        _warp(7 days);
        vm.prank(alice);
        pool.claim();
        vm.prank(carol);
        pool.claim();
        assertApproxEqAbs(_pos(alice).paid, _pos(carol).paid, 1e6);
    }

    /// Daily claim + same-day redeposit of the net for 30 days, then plain claims: the position reaches
    /// its whole cap (in v3.1 the principal collapsed and it never finished).
    function test_ClaimAndRedepositDailyFinishes() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        for (uint256 d; d < 30; ++d) {
            _warp(1 days);
            uint256 b0 = coin.balanceOf(alice);
            vm.prank(alice);
            pool.claim();
            _deposit(alice, coin.balanceOf(alice) - b0, address(0));
        }
        uint256 days_;
        while (true) {
            _warp(1 days);
            ++days_;
            vm.prank(alice);
            pool.claim();
            if (_pos(alice).paid >= _pos(alice).baseCap) break;
            assertLt(days_, 120);
        }
        assertGe(_pos(alice).principal, 1_000e18 / 2);
    }

    function test_AllBodyWithdrawnClosesAfterLastClaim() public {
        _deep();
        _deposit(alice, 1_000e18, address(0));
        _warp(31 days);
        _withdraw(alice);
        assertTrue(_pos(alice).active);
        vm.prank(alice);
        pool.claim();
        assertFalse(_pos(alice).active);
        // a new cycle opens normally
        _deposit(alice, 100e18, address(0));
        JetFiPool.Position memory p = _pos(alice);
        assertEq(p.principal, 100e18);
        assertEq(p.lockedBody, 100e18);
        assertEq(p.capLeft, 150e18);
    }
}
