// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";

contract TestToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }
    function transfer(address to, uint256 amount) external virtual returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
    function transferFrom(address from, address to, uint256 amount) external virtual returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract TaxToken is TestToken {
    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount * 99 / 100;
        return true;
    }
}

contract JetFiPoolTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal team = makeAddr("team");

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 25e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[3] memory users = [alice, bob, carol];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 2_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
    }

    function test_DepositIsIrredeemableAndFeeIsExplicit() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        assertEq(pool.pendingFees(), 50e18);
        assertEq(coin.balanceOf(team), 0);
        assertEq(pool.freeBalance(), 950e18);
        assertEq(pool.maxPayout(alice), 1_500e18); // v3: ROI cap only, the body is outside it
        assertEq(pool.lifetimeDeposits(), 1_000e18);
        assertEq(pool.cachedDailyRateBps(), 250); // coverage 95% >= 50%: full rate
        assertTrue(pool.isQualifiedReferrer(alice));
        // v3: the body is not redeemable on demand, only after the 30-day lock.
        vm.prank(alice);
        vm.expectRevert(JetFiPool.StillLocked.selector);
        pool.withdrawPrincipal();
    }

    function test_TimeWeightedRateCannotRiseForPastPeriod() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        // Daily claims drain the pool until coverage falls below 50% and the rate drops.
        // Explicit clock: under via-IR, repeated block.timestamp reads in one test may be cached.
        uint256 t = block.timestamp;
        for (uint256 i; i < 60; ++i) {
            t += 1 days;
            vm.warp(t);
            vm.prank(alice);
            pool.claim();
        }
        uint256 lowRate = pool.cachedDailyRateBps();
        assertGt(lowRate, pool.MIN_DAILY_RATE_BPS());
        assertLt(lowRate, 250);
        uint256 accruedAtLowRate = pool.pendingEarnings(alice);
        t += 5 days;
        vm.warp(t); // 5 days accrue at the low rate
        uint256 beforeDeposit = pool.pendingEarnings(alice);
        assertEq(beforeDeposit, accruedAtLowRate + 1_000e18 * lowRate * 5 / 10_000);
        vm.prank(carol);
        pool.deposit(10_000e18, address(0));
        assertEq(pool.cachedDailyRateBps(), 250);
        // New liquidity raises the FUTURE rate only.
        assertEq(pool.pendingEarnings(alice), beforeDeposit);
    }

    function test_WhaleCannotDrainFreeBalanceSmallClaimsPaidInFull() public {
        vm.prank(alice); // whale: 50k body, earnings far above the free balance
        pool.deposit(50_000e18, address(0));
        vm.warp(block.timestamp + 60 days); // 75k accrued (the whole 75k cap) vs 47.5k free
        vm.prank(bob);
        pool.deposit(100e18, address(0));
        vm.warp(block.timestamp + 1 days);

        uint256 whaleGross = pool.freeBalance() * 500 / 10_000; // 5% of free liquidity
        uint256 whaleBefore = coin.balanceOf(alice);
        vm.prank(alice);
        pool.claim();
        assertEq(coin.balanceOf(alice) - whaleBefore, whaleGross - 2 * (whaleGross * 500 / 10_000));
        assertGt(pool.pendingEarnings(alice), 50_000e18); // the rest waits; it is not lost

        uint256 bobPending = pool.pendingEarnings(bob);
        assertEq(bobPending, 2.5e18);
        uint256 bobBefore = coin.balanceOf(bob);
        vm.prank(bob);
        pool.claim();
        assertEq(pool.pendingEarnings(bob), 0); // the small claim is paid in full
        assertEq(coin.balanceOf(bob) - bobBefore, bobPending - 2 * (bobPending * 500 / 10_000));

        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim(); // one claim per wallet per day
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.freeBalance());
    }

    function test_FeesArePullBasedAndDoNotChangeFreeBalance() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        uint256 freeBefore = pool.freeBalance();
        vm.prank(carol); // anyone can push fees to the immutable recipient
        pool.withdrawFees();
        assertEq(coin.balanceOf(team), 50e18);
        assertEq(pool.pendingFees(), 0);
        assertEq(pool.freeBalance(), freeBefore);
        vm.expectRevert(JetFiPool.NoFees.selector);
        pool.withdrawFees();
    }

    function test_FloorRateSpendsWholePoolThenAccruesUnpaidPromises() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.prank(bob);
        pool.deposit(1_000e18, address(0));
        uint256 t = block.timestamp;
        for (uint256 i; i < 250; ++i) {
            t += 1 days;
            vm.warp(t);
            vm.prank(alice);
            try pool.claim() {} catch {}
            vm.prank(bob);
            try pool.claim() {} catch {}
        }
        // The floor keeps payouts going until the pool is spent: no dust stuck by rounding.
        assertLt(pool.freeBalance(), 1e18);
        assertEq(pool.cachedDailyRateBps(), pool.MIN_DAILY_RATE_BPS());
        // Trade-off: with an empty pool, accrual continues at the floor as unpaid promises.
        uint256 pending = pool.pendingEarnings(alice);
        vm.warp(t + 10 days);
        assertEq(pool.pendingEarnings(alice), pending + 1_000e18 * 25 * 10 / 10_000);
    }

    function test_ReferralGraphIsAcyclic() public {
        vm.prank(alice);
        pool.deposit(50e18, address(0));
        // Bob (inactive, never deposited) cannot be a referrer.
        vm.prank(carol);
        vm.expectRevert(JetFiPool.BadReferrer.selector);
        pool.deposit(50e18, bob);
        // Self-referral on a first deposit is rejected.
        vm.prank(bob);
        vm.expectRevert(JetFiPool.BadReferrer.selector);
        pool.deposit(50e18, bob);
    }

    function test_CappedPositionStopsDilutingRateAndLosesReferralRights() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 500 days); // alice hits her 1,500 ROI cap without claiming
        assertFalse(pool.isQualifiedReferrer(alice));
        assertTrue(pool.canBeUpline(alice)); // the link still works...
        vm.prank(bob);
        pool.deposit(1_000e18, alice);
        assertEq(pool.referralBalance(alice), 0); // ...but a capped upline earns nothing
        assertEq(pool.totalActivePrincipal(), 2_000e18);
        assertEq(pool.cachedDailyRateBps(), 250);

        vm.prank(carol); // anyone may settle a stale capped position
        pool.poke(alice);
        assertEq(pool.totalActivePrincipal(), 1_000e18);
        assertEq(pool.cachedDailyRateBps(), 250);

        coin.mint(address(pool), 100_000e18); // enough liquidity for one full claim
        vm.prank(alice);
        pool.claim(); // v3: the whole ROI is paid but the body is still inside: stays active
        assertEq(pool.maxPayout(alice), 1_500e18);
        assertEq(pool.totalActivePrincipal(), 1_000e18);
        vm.prank(alice);
        pool.withdrawPrincipal(); // body out in one call: completes without double subtraction
        assertEq(pool.maxPayout(alice), 0);
        assertEq(pool.totalActivePrincipal(), 1_000e18);
    }

    function test_ReinvestRevivesCappedPosition() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 500 days);
        pool.poke(alice);
        assertEq(pool.totalActivePrincipal(), 0);
        vm.prank(alice);
        pool.reinvest(); // 1,500 accrued, limited to the 950 free balance: only the new 855 net earns
        assertEq(pool.totalActivePrincipal(), 855e18);
        assertTrue(pool.isQualifiedReferrer(alice));
    }

    function test_CappedWhaleCannotReinflateDenominatorWithDust() public {
        vm.prank(alice);
        pool.deposit(100_000e18, address(0));
        vm.warp(block.timestamp + 500 days); // whale is capped
        vm.prank(bob);
        pool.deposit(1_000e18, address(0));
        pool.poke(alice);
        assertEq(pool.totalActivePrincipal(), 1_000e18);
        vm.prank(alice);
        pool.deposit(25e18, address(0)); // minimum top-up
        assertEq(pool.totalActivePrincipal(), 1_025e18); // not 101,025
        assertEq(pool.cachedDailyRateBps(), 250);
    }

    // ─── Early exit of the body ───

    function test_ExitReturnsBodyMinusClaimsMinusFee() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0)); // liquidity so the exit fits the daily budget
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 6 days);
        vm.prank(alice);
        pool.claim(); // 150 gross claimed
        uint256 feesBefore = pool.pendingFees();
        uint256 tapBefore = pool.totalActivePrincipal();
        uint256 balBefore = coin.balanceOf(alice);
        vm.prank(alice);
        pool.exit();
        // refund = 1000 - 150 = 850; fee 30% = 255 (170 pool, 85 team); net 595
        assertEq(coin.balanceOf(alice) - balBefore, 595e18);
        assertEq(pool.pendingFees() - feesBefore, 85e18);
        assertEq(tapBefore - pool.totalActivePrincipal(), 1_000e18);
        assertEq(pool.maxPayout(alice), 0);
        assertEq(pool.pendingEarnings(alice), 0);
        assertEq(pool.lifetimeDeposits(), 101_000e18 - 850e18); // exits do not inflate epochs
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.freeBalance());
    }

    function test_WhaleExitDoesNotFitDailyBudgetSmallOneDoes() public {
        vm.prank(alice);
        pool.deposit(50_000e18, address(0)); // free 47.5k, daily exit budget ~2.4k
        vm.prank(bob);
        pool.deposit(100e18, address(0));
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
        uint256 before = coin.balanceOf(bob);
        vm.prank(bob);
        pool.exit();
        assertEq(coin.balanceOf(bob) - before, 70e18);
    }

    function test_DailyExitBudgetIsSharedAndResets() public {
        vm.prank(carol);
        pool.deposit(10_000e18, address(0));
        vm.prank(alice);
        pool.deposit(330e18, address(0));
        vm.prank(bob);
        pool.deposit(330e18, address(0));
        // free = 9,500 + 313.5 * 2 = 10,127 -> limit ~506; each exit takes 264 of outflow
        vm.prank(alice);
        pool.exit();
        vm.prank(bob);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
        vm.warp(block.timestamp + 1 days); // new UTC day, new budget
        vm.prank(bob);
        pool.exit();
        assertEq(pool.totalActivePrincipal(), 10_000e18);
    }

    function test_DustExitCannotFreezeTheDailyBudget() public {
        vm.prank(carol);
        pool.deposit(500e18, address(0));
        vm.prank(alice);
        pool.deposit(300e18, address(0));
        vm.prank(bob);
        pool.deposit(25e18, address(0));
        vm.prank(bob); // dust exit while free is low (~784)
        pool.exit();
        address dave = makeAddr("dave");
        coin.mint(dave, 10_000e18);
        vm.startPrank(dave);
        coin.approve(address(pool), type(uint256).max);
        pool.deposit(10_000e18, address(0)); // free grows the same day
        vm.stopPrank();
        uint256 before = coin.balanceOf(alice);
        vm.prank(alice); // outflow 240 fits 5% of the grown pool
        pool.exit();
        assertEq(coin.balanceOf(alice) - before, 210e18);
    }

    function test_SelfReferralDepositExitCycleIsALoss() public {
        vm.prank(carol);
        pool.deposit(500_000e18, address(0)); // deep pool: the exit fits the budget
        vm.prank(alice);
        pool.deposit(50e18, address(0)); // own upline wallet
        uint256 start = coin.balanceOf(alice) + coin.balanceOf(bob);
        vm.prank(bob);
        pool.deposit(10_000e18, alice);
        vm.prank(bob);
        pool.exit();
        vm.prank(alice);
        pool.withdrawReferral();
        uint256 end = coin.balanceOf(alice) + coin.balanceOf(bob);
        // 7,000 back + 540 net L1 referral (6% - 10% tax) on a 10,000 round trip: a 24.6% loss
        assertEq(start - end, 10_000e18 - 7_000e18 - 540e18);
    }

    function test_ClaimAndReinvestExitRollsBackRefundOnly() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0)); // exit budget funded independently
        vm.prank(alice);
        pool.deposit(50e18, address(0)); // qualified upline
        vm.prank(bob);
        pool.deposit(1_000e18, alice);
        vm.warp(block.timestamp + 2 days);
        vm.prank(bob);
        pool.claim(); // 50 gross claimed, not a deposit
        vm.warp(block.timestamp + 1 days);
        vm.prank(bob);
        pool.reinvest(); // 25 gross; this *is* turnover
        assertEq(pool.firstLineVolume(alice), 1_025e18);
        assertEq(pool.lifetimeDeposits(), 101_075e18);
        vm.prank(bob);
        pool.exit(); // refund 975, so 50 of contributed turnover remains
        assertEq(pool.firstLineVolume(alice), 50e18);
        assertEq(pool.lifetimeDeposits(), 100_100e18);
        assertFalse(pool.getPosition(bob).active);
    }

    function test_ExitRefundsReinvestSoReinvestingIsNotPunished() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 7 days);
        vm.prank(alice);
        pool.reinvest(); // 175 gross (157.5 net principal), in the exit basis like the body
        assertEq(pool.lifetimeDeposits(), 101_175e18); // v3.2: reinvest counts as turnover
        uint256 before = coin.balanceOf(alice);
        vm.prank(alice);
        pool.exit();
        // (1,000 + 175 reinvested) x 70% = 822.5, capped at 80% of the fresh 1,000
        assertEq(coin.balanceOf(alice) - before, 800e18);
        assertEq(pool.lifetimeDeposits(), 100_000e18); // fresh 1,000 + reinvested 175 leave the epoch counter
        assertEq(pool.totalActivePrincipal(), 100_000e18);

        vm.prank(bob);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 60 days);
        vm.prank(bob);
        pool.claim(); // 1,500 gross claimed > 1,000 body; the 7-day window is closed anyway
        vm.prank(bob);
        vm.expectRevert(JetFiPool.ExitWindowClosed.selector);
        pool.exit();
    }

    function test_ExitWindowClosesAfter7DaysAndTopUpDoesNotReopenIt() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 7 days + 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ExitWindowClosed.selector);
        pool.exit();
        vm.prank(alice);
        pool.deposit(25e18, address(0)); // dust top-up during a panic
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ExitWindowClosed.selector);
        pool.exit();
    }

    function test_ReinvestThenExitBeatsClaimThenExitButStaysALoss() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        address dave = makeAddr("dave");
        coin.mint(dave, 1_000e18);
        vm.startPrank(dave);
        coin.approve(address(pool), type(uint256).max);
        pool.deposit(1_000e18, address(0));
        vm.stopPrank();
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 7 days); // both accrued 175

        uint256 a0 = coin.balanceOf(alice);
        vm.prank(alice);
        pool.reinvest();
        vm.prank(alice);
        pool.exit();
        uint256 compounder = coin.balanceOf(alice) - a0; // 0.7 x 1,175 = 822.5 -> 80% cap = 800

        uint256 d0 = coin.balanceOf(dave);
        vm.startPrank(dave);
        pool.claim(); // 175 gross -> 157.5 net
        pool.exit(); // 0.7 x 825 = 577.5
        vm.stopPrank();
        uint256 claimer = coin.balanceOf(dave) - d0;

        assertEq(compounder, 800e18);
        assertEq(claimer, 735e18); // 157.5 claimed + 577.5 exit, under the 800 cap
        assertGt(compounder, claimer); // reinvesting is not punished
        assertLt(compounder, 1_000e18); // a deposit-reinvest-exit round trip is still a loss
    }

    function test_SmallUplineLinkWorksRewardsStartAtRefMinimum() public {
        vm.prank(alice);
        pool.deposit(25e18, address(0)); // below minRefDeposit (50)
        assertTrue(pool.canBeUpline(alice));
        assertFalse(pool.isQualifiedReferrer(alice));
        vm.prank(bob);
        pool.deposit(1_000e18, alice); // link accepted, no reward yet
        assertEq(pool.referrer(bob), alice);
        assertEq(pool.referralBalance(alice), 0);
        vm.prank(alice);
        pool.deposit(25e18, address(0)); // alice reaches 50 and qualifies
        assertTrue(pool.isQualifiedReferrer(alice));
        vm.prank(bob);
        pool.deposit(1_000e18, address(0)); // bob's top-up now pays alice 6%
        assertEq(pool.referralBalance(alice), 60e18);
    }

    // ─── v2: five referral levels, rank, Jet Pass, reinvestReferral ───

    function _user(string memory name) internal returns (address u) {
        u = makeAddr(name);
        coin.mint(u, 2_000_000e18);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
    }

    function _fresh(address u) internal view returns (uint256 fresh) {
        fresh = pool.getPosition(u).freshDeposited;
    }

    function test_FiveLevelPayoutsAndRankGate() public {
        address[5] memory c; // c[4] is L1 of the depositor, c[0] is L5
        for (uint256 i; i < 5; ++i) {
            c[i] = _user(string(abi.encodePacked("chain", vm.toString(i))));
            vm.prank(c[i]);
            pool.deposit(100e18, i == 0 ? address(0) : c[i - 1]);
        }
        address d = _user("depositor");
        uint256[5] memory before;
        for (uint256 i; i < 5; ++i) before[i] = pool.referralBalance(c[i]);
        vm.prank(d);
        pool.deposit(1_000e18, c[4]);
        // No rank yet: only levels 1-2 pay.
        assertEq(pool.referralBalance(c[4]) - before[4], 60e18);
        assertEq(pool.referralBalance(c[3]) - before[3], 30e18);
        for (uint256 i; i < 3; ++i) assertEq(pool.referralBalance(c[i]), before[i]);
        assertEq(pool.referralBps(c[2], 3), 0);

        uint8 pilot = pool.PASS_PILOT(); // read before vm.prank: prank applies to the next call
        for (uint256 i; i < 3; ++i) {
            vm.prank(c[i]);
            pool.buyPass(pilot);
            before[i] = pool.referralBalance(c[i]);
        }
        before[3] = pool.referralBalance(c[3]);
        before[4] = pool.referralBalance(c[4]);
        uint256 reserved = pool.pendingReferrals();
        vm.prank(d);
        pool.deposit(1_000e18, address(0));
        uint256[5] memory want = [uint256(5e18), 10e18, 15e18, 30e18, 60e18];
        for (uint256 i; i < 5; ++i) assertEq(pool.referralBalance(c[i]) - before[i], want[i]);
        assertEq(pool.pendingReferrals() - reserved, 120e18); // 12% of fresh money
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
    }

    function test_RankUnlocksByFirstLineVolumeAndExitsReduceIt() public {
        address whale = _user("whale");
        vm.prank(whale);
        pool.deposit(200_000e18, address(0)); // deep pool so exits fit the daily budget
        vm.prank(alice);
        pool.deposit(100e18, address(0));
        vm.prank(bob);
        pool.deposit(4_000e18, alice);
        assertFalse(pool.rankUnlocked(alice));
        vm.prank(carol);
        pool.deposit(1_000e18, alice);
        assertEq(pool.firstLineVolume(alice), 5_000e18);
        assertTrue(pool.rankUnlocked(alice));

        address dave = _user("dave");
        address eve = _user("eve");
        address fay = _user("fay");
        vm.prank(dave);
        pool.deposit(100e18, carol); // dave -> carol -> alice
        vm.prank(eve);
        pool.deposit(100e18, dave);  // eve: L1 dave, L2 carol, L3 alice
        uint256 a0 = pool.referralBalance(alice);
        vm.prank(fay);
        pool.deposit(1_000e18, eve); // fay: L1 eve, L2 dave, L3 carol, L4 alice
        assertEq(pool.referralBalance(alice) - a0, 10e18); // 1% at level 4

        vm.prank(bob);
        pool.exit(); // bob's 4,000 leaves alice's team volume
        assertEq(pool.firstLineVolume(alice), 1_000e18);
        assertFalse(pool.rankUnlocked(alice));
        a0 = pool.referralBalance(alice);
        vm.prank(fay);
        pool.deposit(1_000e18, address(0));
        assertEq(pool.referralBalance(alice), a0); // rank lost: level 4 closed again
        assertEq(pool.firstLineVolume(eve), 2_000e18);
    }

    function test_PassPurchaseUpgradeAndSplit() public {
        vm.prank(carol);
        pool.deposit(1_000e18, address(0));
        uint256 free0 = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 bal0 = coin.balanceOf(alice);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PassPurchased(alice, 1, 50e18, 25e18, 25e18);
        vm.prank(alice);
        pool.buyPass(1); // no position needed to buy
        assertEq(pool.passTier(alice), 1);
        assertEq(bal0 - coin.balanceOf(alice), 50e18);
        assertEq(pool.pendingFees() - fees0, 25e18);
        assertEq(pool.freeBalance() - free0, 25e18);
        assertEq(pool.lifetimeDeposits(), 1_000e18); // not a deposit

        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PassPurchased(alice, 3, 950e18, 475e18, 475e18);
        vm.prank(alice);
        pool.buyPass(3); // upgrade pays only the difference
        assertEq(bal0 - coin.balanceOf(alice), 1_000e18);
        assertEq(pool.passTier(alice), 3);
        assertEq(pool.pendingFees() - fees0, 500e18);
        assertEq(pool.freeBalance() - free0, 500e18);

        uint8[4] memory bad = [uint8(0), 2, 3, 4];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(JetFiPool.BadPassTier.selector);
            pool.buyPass(bad[i]);
        }
        vm.expectRevert(JetFiPool.BadPassTier.selector);
        pool.passPrice(4);
        assertEq(pool.passPrice(2), 250e18);
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.freeBalance());
    }

    function test_CaptainAndCommanderRaiseOnlyLevelOne() public {
        vm.prank(alice);
        pool.deposit(100e18, address(0));
        vm.prank(alice);
        pool.buyPass(2); // Captain
        vm.prank(bob);
        pool.deposit(1_000e18, alice);
        assertEq(pool.referralBalance(alice), 80e18); // 8%
        vm.prank(bob);
        pool.buyPass(3); // Commander
        vm.prank(carol);
        pool.deposit(1_000e18, bob);
        assertEq(pool.referralBalance(bob), 100e18);       // 10% at L1
        assertEq(pool.referralBalance(alice), 80e18 + 30e18); // L2 stays 3% with a Captain pass
        assertEq(pool.referralBps(bob, 1), 1_000);
        assertEq(pool.referralBps(bob, 5), 50); // any pass opens levels 3-5
        assertEq(pool.referralBps(bob, 6), 0);
    }

    /// v2.2: a pass is a partner license. Without a position it is a valid upline and earns at every
    /// level its tier / rank allows, even with a capped position. Without a pass the old rule stays.
    function test_PassAloneIsAPartnerLicense() public {
        vm.prank(alice);
        pool.buyPass(3);
        assertTrue(pool.canBeUpline(alice));
        assertTrue(pool.isQualifiedReferrer(alice));
        assertFalse(pool.referrerLocked(alice));
        vm.prank(bob);
        pool.deposit(1_000e18, alice); // no position needed
        assertEq(pool.referralBalance(alice), 100e18); // Commander L1 10%
        assertTrue(pool.referrerLocked(alice)); // has a downline now: its own upline is fixed (none)
        vm.prank(alice);
        vm.expectRevert(JetFiPool.UplineAlreadyFixed.selector);
        pool.deposit(25e18, bob); // upline fixed (none): no bob -> alice -> bob cycle
        vm.prank(alice);
        pool.deposit(25e18, address(0));
        assertEq(pool.referrer(alice), address(0));
        vm.warp(vm.getBlockTimestamp() + 500 days); // alice's own position is capped
        assertTrue(pool.isQualifiedReferrer(alice));
        vm.prank(carol);
        pool.deposit(1_000e18, bob); // alice is L2 of carol
        assertEq(pool.referralBalance(alice), 130e18);

        // No pass: the position rule (>= minRefDeposit, not capped) is unchanged.
        address dan = _user("dan");
        address nobody = _user("nobody");
        vm.prank(dan);
        vm.expectRevert(JetFiPool.BadReferrer.selector); // neither a position nor a pass
        pool.deposit(100e18, nobody);
        assertFalse(pool.isQualifiedReferrer(bob)); // bob: 1,000 fresh, capped after 500 days
        vm.prank(dan);
        pool.deposit(100e18, bob);
        assertEq(pool.referralBalance(bob), 0);
    }

    function test_ReinvestReferralIsTaxFreeButNoCreditsNoExitRefund() public {
        address top = _user("top");
        vm.prank(carol);
        pool.deposit(500_000e18, address(0)); // epoch 1 (cap 120%) and a deep pool for exits
        vm.prank(top);
        pool.deposit(100e18, address(0));
        vm.prank(top);
        pool.buyPass(1);
        vm.prank(alice);
        pool.deposit(1_000e18, top);
        vm.prank(bob);
        pool.deposit(10_000e18, alice);
        assertEq(pool.referralBalance(alice), 600e18);

        uint256 topRefs = pool.referralBalance(top);
        uint256 reserved = pool.pendingReferrals();
        uint256 free0 = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 life0 = pool.lifetimeDeposits();
        uint256 tap0 = pool.totalActivePrincipal();
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.ReferralReinvested(alice, 600e18, 1);
        vm.prank(alice);
        pool.reinvestReferral();
        assertEq(pool.referralBalance(alice), 0);
        assertEq(reserved - pool.pendingReferrals(), 600e18);
        assertEq(pool.referralBalance(top), topRefs);          // no new referral credits
        assertEq(pool.firstLineVolume(top), 1_000e18);         // not team volume
        assertEq(pool.lifetimeDeposits(), life0);              // no epoch progress
        assertEq(pool.pendingFees(), fees0);                   // 0% tax
        assertEq(pool.freeBalance() - free0, 600e18);          // reserve released into the pool
        assertEq(pool.totalActivePrincipal() - tap0, 600e18);  // and it earns
        assertEq(_fresh(alice), 1_000e18);                     // not exit-refundable
        assertEq(pool.maxPayout(alice), (1_000e18 + 600e18) * 12_000 / 10_000); // capped at the epoch rate

        uint256 before = coin.balanceOf(alice);
        vm.prank(alice);
        pool.exit();
        assertEq(coin.balanceOf(alice) - before, 700e18); // 70% of the fresh 1,000 only
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
    }

    function test_ReinvestReferralOpensNewCycleAndChecksMinimum() public {
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NoReferralBalance.selector);
        pool.reinvestReferral();
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.prank(bob);
        pool.deposit(300e18, alice); // 18 < minDeposit 25
        vm.prank(alice);
        vm.expectRevert(JetFiPool.BelowMinimum.selector);
        pool.reinvestReferral();
        vm.prank(bob);
        pool.deposit(700e18, address(0)); // alice now has 60

        coin.mint(address(pool), 100_000e18);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        vm.prank(alice);
        pool.claim(); // the whole 1,500 ROI; v3: the body is still inside, the cycle stays open
        assertEq(pool.maxPayout(alice), 1_500e18);
        vm.prank(alice);
        pool.withdrawPrincipal(); // lock long over, body fits 5% of free: completes alice's cycle
        assertEq(pool.maxPayout(alice), 0);
        vm.prank(alice);
        pool.reinvestReferral(); // opens a new cycle from referral money only
        assertEq(pool.maxPayout(alice), 90e18);
        assertEq(_fresh(alice), 0);
        assertTrue(pool.isQualifiedReferrer(alice)); // v2.2: reinvested referral counts (60 >= minRefDeposit 50)
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NothingToExit.selector);
        pool.exit();
    }

    /// Five own wallets as uplines, Commander at L1, Pilots on L3-L5: deposit, exit at once,
    /// withdraw every referral credit, exit the uplines too. Net loss including the passes.
    function test_SelfChainCommanderDepositExitIsNetLoss() public {
        vm.prank(carol);
        pool.deposit(2_000_000e18, address(0)); // deep pool: every exit fits the budget
        address[5] memory u;
        address d = _user("d");
        for (uint256 i; i < 5; ++i) u[i] = _user(string(abi.encodePacked("u", vm.toString(i))));
        uint256 start = coin.balanceOf(d);
        for (uint256 i; i < 5; ++i) start += coin.balanceOf(u[i]);

        for (uint256 i; i < 3; ++i) {
            vm.prank(u[i]);
            pool.buyPass(1);
        }
        vm.prank(u[4]);
        pool.buyPass(3);
        for (uint256 i; i < 5; ++i) {
            vm.prank(u[i]);
            pool.deposit(50e18, i == 0 ? address(0) : u[i - 1]);
        }
        vm.prank(d);
        pool.deposit(100_000e18, u[4]); // 16% to own wallets
        vm.prank(d);
        pool.exit();
        for (uint256 i; i < 5; ++i) {
            vm.startPrank(u[i]);
            pool.withdrawReferral();
            pool.exit();
            vm.stopPrank();
        }
        uint256 end = coin.balanceOf(d);
        for (uint256 i; i < 5; ++i) end += coin.balanceOf(u[i]);
        // out: 100,250 deposits + 1,150 passes; back: 70,000 + 5 x 35 + 90% of (16,000 + 18.5 chain credits)
        assertEq(start - end, 16_808.35e18);
    }

    /// Without exit, self-referral is a one-shot rebate on fresh money: the pool receives the same
    /// 79% as with a real referrer, the depositor's cap is unchanged, and reinvesting the credits
    /// creates no further credits (no rebate loop).
    function test_SelfReferralWithoutExitIsOnlyAnEntryRebate() public {
        address[5] memory u;
        for (uint256 i; i < 5; ++i) {
            u[i] = _user(string(abi.encodePacked("u", vm.toString(i))));
            vm.prank(u[i]);
            pool.buyPass(i == 4 ? 3 : 1);
            vm.prank(u[i]);
            pool.deposit(50e18, i == 0 ? address(0) : u[i - 1]);
        }
        address d = _user("d");
        uint256 free0 = pool.freeBalance();
        uint256 reserved0 = pool.pendingReferrals();
        vm.prank(d);
        pool.deposit(10_000e18, u[4]);
        assertEq(pool.freeBalance() - free0, 7_900e18);           // 100% - 5% fee - 16% referrals
        assertEq(pool.pendingReferrals() - reserved0, 1_600e18);  // the rebate, bounded by 16%
        assertEq(pool.maxPayout(d), 15_000e18);                   // same cap as without a referrer
        uint256 life = pool.lifetimeDeposits();
        for (uint256 i = 5; i > 0; --i) {
            vm.prank(u[i - 1]);
            pool.reinvestReferral();
        }
        for (uint256 i; i < 5; ++i) assertEq(pool.referralBalance(u[i]), 0); // nothing new credited
        assertEq(pool.pendingReferrals(), 0);
        assertEq(pool.lifetimeDeposits(), life);
    }

    /// Best exit-window strategy at the full rate: reinvest daily (claim once the 3x ceiling is hit),
    /// exit on the last day of the 7-day window. The early-exit cash cap holds everything
    /// the position pays out to at most 80% of fresh money.
    uint256 internal lastReinvested; // gross reinvested by the last _exitWindowMaxStrategy before its exit

    function _exitWindowMaxStrategy(address u, uint256 amount, address upline) internal returns (uint256 cash) {
        uint256 b0 = coin.balanceOf(u);
        vm.prank(u);
        pool.deposit(amount, upline);
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 day = 1; day <= 7; ++day) {
            vm.warp(t0 + day * 1 days);
            vm.startPrank(u);
            try pool.reinvest() {} catch { pool.claim(); }
            vm.stopPrank();
        }
        lastReinvested = pool.getPosition(u).reinvested;
        vm.prank(u);
        pool.exit();
        cash = coin.balanceOf(u) + amount - b0; // everything the position paid out in cash
    }

    function test_ExitCashCapHoldsLastDayReinvestMaxStrategyAt80Percent() public {
        vm.prank(carol);
        pool.deposit(200_000e18, address(0));
        uint256 cash = _exitWindowMaxStrategy(alice, 10_000e18, address(0));
        assertEq(cash, 8_000e18); // exactly the 80% cap
        uint256 claimedNet = pool.getPosition(alice).claimedNet;
        assertEq(claimedNet, 0); // position deleted on exit
    }

    function _selfChain(uint8 l1Pass) internal returns (address[5] memory u) {
        for (uint256 i; i < 5; ++i) {
            u[i] = _user(string(abi.encodePacked("u", vm.toString(i))));
            vm.prank(u[i]);
            pool.buyPass(i == 4 ? l1Pass : 1);
            vm.prank(u[i]);
            pool.deposit(50e18, i == 0 ? address(0) : u[i - 1]);
        }
    }

    /// Worst case: own 5-wallet chain (Commander L1 + Pilots), optimal 7-day reinvesting and
    /// claims, exit, every credit withdrawn: < 100% of the deposit even before pass costs.
    /// v3.2: the chain also gets the reinvest referral (5% gross of ~18.7k reinvested, 4.5% net),
    /// so the round trip returns ~95.2% instead of v3.1's 94.4%; still a loss.
    function test_SelfChainWithOptimalStrategyAndExitStaysBelowDeposit() public {
        address[5] memory u = _selfChain(3);
        vm.prank(carol);
        pool.deposit(2_000_000e18, address(0)); // deep pool: limits never bind
        uint256[5] memory r0;
        for (uint256 i; i < 5; ++i) r0[i] = pool.referralBalance(u[i]);
        address d = _user("d");
        uint256 x = 100_000e18;
        uint256 cash = _exitWindowMaxStrategy(d, x, u[4]);
        assertLe(cash, x * 8_000 / 10_000);
        uint256 refCash;
        for (uint256 i; i < 5; ++i) {
            uint256 fromD = pool.referralBalance(u[i]) - r0[i];
            uint256 b = coin.balanceOf(u[i]);
            vm.prank(u[i]);
            pool.withdrawReferral();
            assertGe(coin.balanceOf(u[i]) - b, fromD * 9 / 10);
            refCash += fromD * 9 / 10; // net cash of the credits from d's deposit
        }
        // 16% gross - 10% tax of the deposit, plus 5% gross - 10% tax of the reinvests
        assertApproxEqAbs(refCash, 14_400e18 + lastReinvested * 450 / 10_000, 1e6);
        assertGt(lastReinvested, 18_000e18);
        assertLe(cash + refCash, x * 9_550 / 10_000); // <= 95.5% before passes and upline stakes
        assertLt(cash + refCash, x);
    }

    /// Passes are permanent, so try to amortize them over repeated deposit -> optimal 7 days ->
    /// exit cycles: every cycle still loses >= 4.5% of the deposit (v3.1: 5.6%; v3.2 adds the
    /// referral on the reinvests of the window, see above).
    function test_RepeatedSelfChainCyclesAreNetNegative() public {
        address d = _user("d");
        address[5] memory u = _selfChain(3); // uplines open in epoch 0: they stay qualified 60 days
        uint256 start = coin.balanceOf(d) + 1_150e18 + 250e18; // add back passes and upline stakes
        for (uint256 i; i < 5; ++i) start += coin.balanceOf(u[i]);
        vm.prank(carol);
        pool.deposit(2_000_000e18, address(0));
        uint256 x = 100_000e18;
        for (uint256 cycle; cycle < 3; ++cycle) {
            _exitWindowMaxStrategy(d, x, cycle == 0 ? u[4] : address(0));
            for (uint256 i; i < 5; ++i) assertTrue(pool.isQualifiedReferrer(u[i]));
            vm.warp(vm.getBlockTimestamp() + 1 days);
        }
        uint256 end = coin.balanceOf(d);
        for (uint256 i; i < 5; ++i) {
            vm.prank(u[i]);
            pool.withdrawReferral();
            end += coin.balanceOf(u[i]);
        }
        // Even with passes and upline stakes treated as free: >= 3 x 4.5% of 100k lost.
        assertGt(start - end, 3 * 4_500e18);
    }

    // ─── v2 perks: afterburner, express claims, double reinvest ───

    function _accrued(address u) internal view returns (uint256 accrued) {
        accrued = pool.getPosition(u).accrued;
    }

    function test_AfterburnerAdvancesAtCurrentRateWithCooldownAndForfeitsExit() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        (uint256 price, uint256 advance) = pool.afterburnerQuote(alice);
        assertEq(price, 60e18);    // 6% of principal
        assertEq(advance, 125e18); // 5 days x 2.5% x 1,000
        uint256 free0 = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 bal0 = coin.balanceOf(alice);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.AfterburnerBought(alice, 60e18, 125e18, 30e18, 30e18);
        vm.prank(alice);
        pool.buyAfterburner();
        assertEq(bal0 - coin.balanceOf(alice), 60e18);
        assertEq(pool.freeBalance() - free0, 30e18); // 50% to the pool
        assertEq(pool.pendingFees() - fees0, 30e18); // 50% to the team
        assertEq(pool.pendingEarnings(alice), 125e18);
        assertEq(pool.lifetimeDeposits(), 101_000e18);
        assertEq(_fresh(alice), 1_000e18);

        vm.prank(alice);
        vm.expectRevert(JetFiPool.ExitForfeited.selector); // no reinvest-the-advance-then-exit
        pool.exit();
        uint256 t0 = vm.getBlockTimestamp();
        vm.warp(t0 + 14 days - 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.PerkCooldown.selector);
        pool.buyAfterburner();
        vm.warp(t0 + 14 days);
        vm.prank(alice);
        pool.buyAfterburner();
        assertEq(pool.pendingEarnings(alice), 125e18 + 350e18 + 125e18);
    }

    function test_AfterburnerNearCapIsProportionalAndCannotBypassClaimLimit() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0)); // alone: coverage 95%, full rate
        vm.warp(vm.getBlockTimestamp() + 59 days); // 1,475 of the 1,500 cap accrued
        (uint256 price, uint256 advance) = pool.afterburnerQuote(alice);
        assertEq(advance, 25e18);
        assertEq(price, 12e18); // 60 x 25 / 125
        vm.prank(alice);
        pool.buyAfterburner();
        assertEq(pool.pendingEarnings(alice), 1_500e18);
        assertEq(pool.totalActivePrincipal(), 0); // capped by the advance: out of the denominator
        (price, advance) = pool.afterburnerQuote(alice);
        assertEq(price + advance, 0);

        uint256 free = pool.freeBalance();
        uint256 before = coin.balanceOf(alice);
        vm.prank(alice);
        pool.claim(); // the advance is ordinary accrual: 5% of free per claim
        uint256 gross = free * 500 / 10_000;
        assertEq(coin.balanceOf(alice) - before, gross - 2 * (gross * 500 / 10_000));
        vm.warp(vm.getBlockTimestamp() + 14 days);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NotEarning.selector);
        pool.buyAfterburner();
    }

    function test_AfterburnerSelfDisablesInWeakPool() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 60; ++i) {
            t += 1 days;
            vm.warp(t);
            vm.prank(alice);
            pool.claim();
        }
        uint256 rate = pool.cachedDailyRateBps();
        assertLt(rate, 250);
        (uint256 price, uint256 advance) = pool.afterburnerQuote(alice);
        assertEq(price, 60e18);
        assertEq(advance, 1_000e18 * rate * 5 / 10_000); // same price, smaller advance
    }

    function test_ExpressClaimsEvery12hUpTo10PercentAndRenewalStacks() public {
        vm.prank(alice);
        pool.deposit(50_000e18, address(0));
        vm.warp(vm.getBlockTimestamp() + 60 days); // large backlog
        vm.prank(bob);
        pool.deposit(100e18, address(0));
        uint256 free0 = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 t0 = vm.getBlockTimestamp();
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.ExpressBought(alice, 1_000e18, uint64(t0 + 30 days), 500e18, 500e18);
        vm.prank(alice);
        pool.buyExpress();
        assertEq(pool.freeBalance() - free0, 500e18); // 50% to the pool
        assertEq(pool.pendingFees() - fees0, 500e18); // 50% to the team
        vm.prank(alice);
        pool.buyExpress(); // renewal stacks from the current expiry
        assertEq(pool.expressUntil(alice), t0 + 60 days);

        uint256 free = pool.freeBalance();
        uint256 before = coin.balanceOf(alice);
        vm.prank(alice);
        pool.claim();
        uint256 gross = free * 1_000 / 10_000;
        assertEq(coin.balanceOf(alice) - before, gross - 2 * (gross * 500 / 10_000));
        assertEq(pool.expressUsedToday(), gross - free * 500 / 10_000); // only the part above 5%
        vm.warp(t0 + 12 hours - 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(t0 + 12 hours);
        free = pool.freeBalance();
        before = coin.balanceOf(alice);
        vm.prank(alice);
        pool.claim(); // same UTC day, budget not yet spent: 10% again
        gross = free * 1_000 / 10_000;
        assertEq(coin.balanceOf(alice) - before, gross - 2 * (gross * 500 / 10_000));

        vm.warp(t0 + 60 days); // expired: back to 24h / 5%
        vm.prank(alice);
        pool.claim();
        vm.warp(t0 + 60 days + 12 hours);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(t0 + 61 days);
        free = pool.freeBalance();
        before = coin.balanceOf(alice);
        vm.prank(alice);
        pool.claim();
        gross = free * 500 / 10_000;
        assertEq(coin.balanceOf(alice) - before, gross - 2 * (gross * 500 / 10_000));
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.freeBalance());
    }

    /// M-2: the express part above 5% comes from a shared daily budget of 20% of free balance;
    ///      once spent, express claims fall back to the normal 5% (no revert), next UTC day resets.
    function test_ExpressDailyBudgetIsSharedAndFallsBackToFivePercent() public {
        address[8] memory w;
        for (uint256 i; i < 8; ++i) {
            w[i] = _user(string(abi.encodePacked("w", vm.toString(i))));
            vm.prank(w[i]);
            pool.deposit(50_000e18, address(0));
        }
        uint256 t0 = (vm.getBlockTimestamp() / 1 days + 60) * 1 days; // start of a UTC day, big backlogs
        vm.warp(t0);
        for (uint256 i; i < 8; ++i) {
            vm.prank(w[i]);
            pool.buyExpress();
        }
        uint256 fellBack;
        for (uint256 i; i < 8; ++i) {
            uint256 free = pool.freeBalance();
            uint256 used = pool.expressUsedToday();
            uint256 before = coin.balanceOf(w[i]);
            vm.prank(w[i]);
            pool.claim();
            uint256 extra = pool.expressUsedToday() - used;
            uint256 gross = free * 500 / 10_000 + extra;
            assertApproxEqAbs(coin.balanceOf(w[i]) - before, gross - 2 * (gross * 500 / 10_000), 2); // wei rounding
            assertLe(extra, free * 500 / 10_000);
            if (extra == 0) ++fellBack;
            // shared budget, measured at each claim: above-5% total today <= 20% of (free + taken today)
            if (extra != 0) assertLe(pool.expressUsedToday(), (free + used) * 2_000 / 10_000);
        }
        assertGt(fellBack, 0); // late claimers got the normal 5%, not a revert
        vm.warp(t0 + 1 days); // new UTC day: fresh budget
        uint256 free1 = pool.freeBalance();
        vm.prank(w[7]);
        pool.claim();
        assertApproxEqAbs(pool.expressUsedToday(), free1 * 500 / 10_000, 1);
    }

    function test_ExpressDoesNotChangeExitAndExitRefundExcludesIt() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        uint256 b0 = coin.balanceOf(alice);
        vm.prank(alice);
        pool.buyExpress();
        vm.prank(alice);
        pool.exit();
        assertEq(coin.balanceOf(alice) - b0, 680e18); // 70% of the body back; the 20 express price is not refunded
    }

    function test_PerksAreNotDepositsAndNeedAPosition() public {
        vm.startPrank(alice);
        vm.expectRevert(JetFiPool.Inactive.selector);
        pool.buyAfterburner();
        vm.expectRevert(JetFiPool.Inactive.selector);
        pool.buyExpress();
        pool.deposit(100e18, address(0));
        vm.stopPrank();
        vm.prank(bob);
        pool.deposit(1_000e18, alice);
        uint256 refs = pool.pendingReferrals();
        uint256 life = pool.lifetimeDeposits();
        uint256 vol = pool.firstLineVolume(alice);
        vm.startPrank(bob);
        pool.buyAfterburner();
        pool.buyExpress();
        vm.stopPrank();
        assertEq(pool.pendingReferrals(), refs);
        assertEq(pool.lifetimeDeposits(), life);
        assertEq(pool.firstLineVolume(alice), vol);
        assertEq(_fresh(bob), 1_000e18);
    }

    function _earningPrincipal(address u) internal view returns (uint256) {
        JetFiPool.Position memory p = pool.getPosition(u);
        return p.active && !p.capped ? p.principal : 0;
    }

    /// Fuzz: reserves stay backed and accounting never exceeds caps, with passes,
    ///       a three-level chain (carol -> bob -> alice) and reinvested referrals.
    function testFuzz_ReservesAlwaysBacked(
        uint96 a, uint96 b, uint96 c, uint32 t1, uint32 t2, bool reinvestFirst, uint8 passA, uint8 passB, bool reinvest,
        uint8 perks
    ) public {
        uint256 da = bound(uint256(a), 50e18, 500_000e18);
        uint256 db = bound(uint256(b), 50e18, 500_000e18);
        uint256 dc = bound(uint256(c), 25e18, 500_000e18);
        vm.prank(alice);
        try pool.buyPass(uint8(bound(passA, 0, 4))) {} catch {}
        vm.prank(alice);
        pool.deposit(da, address(0));
        vm.prank(bob);
        pool.deposit(db, alice);
        vm.prank(bob);
        try pool.buyPass(uint8(bound(passB, 0, 4))) {} catch {}
        vm.prank(carol);
        pool.deposit(dc, bob);
        uint256 t = vm.getBlockTimestamp() + bound(uint256(t1), 0, 400 days);
        vm.warp(t);
        bool bobCommitted;
        if (perks & 1 != 0) {
            vm.prank(bob);
            try pool.buyAfterburner() { bobCommitted = true; } catch {}
        }
        if (perks & 4 != 0) {
            vm.prank(alice);
            try pool.buyExpress() {} catch {}
        }
        uint256 bobRe; // reinvest adds to alice's first-line volume (v3.2)
        if (reinvestFirst || perks & 2 != 0) {
            vm.prank(bob);
            try pool.reinvest() { bobRe = pool.getPosition(bob).reinvested; } catch {}
        }
        if (reinvest) {
            vm.prank(bob);
            try pool.reinvestReferral() {} catch {}
        }
        vm.prank(alice);
        try pool.claim() {} catch {}
        vm.prank(alice);
        try pool.buyPass(3) {} catch {}
        vm.warp(t + bound(uint256(t2), 0, 400 days));
        vm.prank(bob);
        try pool.claim() {} catch {}
        if (perks & 8 != 0) {
            vm.prank(alice);
            try pool.buyAfterburner() {} catch {}
            vm.prank(alice);
            try pool.claim() {} catch {}
        }
        vm.prank(alice);
        if (reinvest) {
            try pool.reinvestReferral() {} catch {}
        } else {
            try pool.withdrawReferral() {} catch {}
        }
        vm.prank(bob);
        try pool.exit() {
            assertFalse(bobCommitted); // afterburner forfeits exit
        } catch {}
        vm.prank(carol);
        try pool.exit() {} catch {}

        uint256 bal = coin.balanceOf(address(pool));
        assertGe(bal, pool.pendingFees() + pool.pendingReferrals());
        assertEq(bal, pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
        assertEq(pool.pendingReferrals(),
            pool.referralBalance(alice) + pool.referralBalance(bob) + pool.referralBalance(carol));
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) {
            JetFiPool.Position memory p = pool.getPosition(us[i]);
            (uint256 paid, uint256 accrued) = (p.paid, p.accrued);
            assertLe(paid + accrued, pool.maxPayout(us[i]) == 0 ? paid + accrued : pool.maxPayout(us[i]));
            assertLe(pool.pendingEarnings(us[i]), pool.maxPayout(us[i]));
        }
        assertLe(pool.cachedDailyRateBps(), pool.BASE_DAILY_RATE_BPS());
        // Team volume equals the direct referrals' fresh money and reinvests still counted (single cycle each).
        assertLe(pool.firstLineVolume(alice), db + bobRe);
        assertLe(pool.firstLineVolume(bob), dc);
        for (uint256 i; i < 3; ++i) {
            vm.prank(address(0xBEEF));
            try pool.poke(us[i]) {} catch {}
        }
        assertEq(pool.totalActivePrincipal(),
            _earningPrincipal(alice) + _earningPrincipal(bob) + _earningPrincipal(carol));
    }

    /// Fuzz over strategies: random reinvest / claim / perk half-days, exit on any half-day of the 7-day window.
    ///       If exit succeeds, everything the position paid in cash (claims + exit, perk spend
    ///       added back) is <= 80% of fresh money, and even with the maximum self-referral rebate
    ///       (16% gross, 14.4% net, of the deposit; 5% gross, 4.5% net, of each reinvest) the total
    ///       stays below the deposit. Exit never succeeds after an afterburner.
    function testFuzz_ExitCashOutCappedAt80Percent(uint96 a, uint256 seed, uint8 exitAt, uint8 reinvestOdds) public {
        vm.prank(carol);
        pool.deposit(1_000_000e18, address(0)); // deep pool: limits never bind
        uint256 dep = bound(uint256(a), 25e18, 50_000e18);
        uint256 b0 = coin.balanceOf(alice);
        vm.prank(alice);
        pool.deposit(dep, address(0));
        bool committed;
        uint256 spent;
        uint256 t0 = vm.getBlockTimestamp();
        uint256 last = bound(exitAt, 0, pool.EXIT_WINDOW() / 12 hours); // half-days inside the exit window
        uint256 odds = bound(reinvestOdds, 1, 4);
        for (uint256 h = 1; h <= last; ++h) {
            vm.warp(t0 + h * 12 hours);
            uint256 r = uint256(keccak256(abi.encode(seed, h)));
            vm.startPrank(alice);
            uint256 bal = coin.balanceOf(alice);
            if (seed % 2 == 0 && r % 7 == 0) try pool.buyExpress() {} catch {}
            if (seed % 4 == 0 && r % 23 == 0) try pool.buyAfterburner() { committed = true; } catch {}
            spent += bal - coin.balanceOf(alice);
            if ((r >> 8) % odds == 0) try pool.reinvest() {} catch {}
            if ((r >> 16) % 3 != 0) try pool.claim() {} catch {}
            vm.stopPrank();
        }
        uint256 reinvested = pool.getPosition(alice).reinvested;
        vm.prank(alice);
        try pool.exit() {
            assertFalse(committed);
            uint256 cash = coin.balanceOf(alice) + dep + spent - b0;
            assertLe(cash, dep * 8_000 / 10_000);
            assertLt(cash + dep * 1_440 / 10_000 + reinvested * 450 / 10_000, dep);
        } catch {}
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
    }

    /// v3.2: reinvest pays referral out of its own fee (rates x 31.25%) and counts as turnover.
    function test_ReinvestPaysScaledReferralAndCountsAsTurnover() public {
        coin.mint(address(pool), 1_000e18);
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.prank(bob);
        pool.deposit(1_000e18, alice);
        uint256 refs = pool.pendingReferrals();
        uint256 vol = pool.firstLineVolume(alice);
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob);
        pool.reinvest(); // 750 accrued -> 675 net principal
        assertEq(pool.pendingReferrals() - refs, 14.0625e18); // 750 x 6% x 31.25%
        assertEq(pool.firstLineVolume(alice) - vol, 750e18);
        assertEq(pool.lifetimeDeposits(), 2_750e18);
        assertEq(pool.maxPayout(bob), 2_512.5e18); // 1,500 + 675 x 150%
        vm.prank(bob);
        vm.expectRevert(JetFiPool.NoEarnings.selector);
        pool.reinvest();
    }

    function test_ReferralsAreReservedAndTaxed() public {
        vm.prank(alice);
        pool.deposit(50e18, address(0));
        vm.prank(bob);
        pool.deposit(50e18, alice);
        vm.prank(carol);
        pool.deposit(1_000e18, bob);
        assertEq(pool.referralBalance(alice), 33e18); // 6% of bob's 50 + 3% (L2) of carol's 1,000
        assertEq(pool.referralBalance(bob), 60e18);
        assertEq(pool.pendingReferrals(), 93e18);
        uint256 before = coin.balanceOf(alice);
        vm.prank(alice);
        pool.withdrawReferral();
        assertEq(coin.balanceOf(alice) - before, 29.7e18);
        assertEq(pool.pendingReferrals(), 60e18);
        assertEq(pool.pendingFees(), 1_100e18 * 5 / 100 + 1.65e18); // entry fees + half the 10% tax
    }

    function test_ClosedPositionCanOpenNewCycleWithoutResettingReferrer() public {
        coin.mint(address(pool), 100_000e18); // full claim and body withdrawal fit the 5% limits
        vm.prank(bob);
        pool.buyPass(1); // upline without a position
        vm.prank(alice);
        pool.deposit(1_000e18, bob);
        vm.warp(block.timestamp + 200 days);
        vm.prank(alice);
        pool.claim();
        assertEq(pool.totalActivePrincipal(), 0);
        // v3: the capped cycle closes only once the body is withdrawn (lock long over).
        vm.prank(alice);
        pool.withdrawPrincipal();
        assertFalse(pool.getPosition(alice).active);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.CycleOpened(alice, 1_000e18, 0);
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        assertEq(pool.totalActivePrincipal(), 1_000e18);
        assertEq(pool.maxPayout(alice), 1_500e18);
        assertEq(pool.referrer(alice), bob);
    }

    /// Forward transitions only: a deposit reaching a threshold moves the epoch up and gets the new
    /// epoch's cap on its whole amount. Epochs can also step back after exits, see
    /// test_EpochStepsBackAfterExitsOpenedCapsUnchanged.
    function test_EpochsAdvanceWithDepositsAndCapNewTranches() public {
        vm.prank(alice);
        pool.deposit(250_000e18, address(0));
        assertEq(pool.epoch(), 1);
        assertEq(pool.maxPayout(alice), 300_000e18);
        vm.prank(bob);
        pool.deposit(750_000e18, address(0));
        assertEq(pool.epoch(), 2);
        assertEq(pool.maxPayout(bob), 675_000e18);
    }

    /// The epoch follows net lifetime deposits: exits take their fresh deposits back out, so the epoch
    /// steps back (2 -> 1 and 1 -> 0 here) and new tranches get the higher cap again. Caps of tranches
    /// already opened never change, in either direction.
    function test_EpochStepsBackAfterExitsOpenedCapsUnchanged() public {
        vm.prank(bob);
        pool.deposit(240_000e18, address(0)); // epoch 0: 150%
        vm.prank(alice);
        pool.deposit(15_000e18, address(0)); // crosses 250k: epoch 1, 120% on all of it
        assertEq(pool.epoch(), 1);
        vm.prank(carol);
        pool.deposit(5_000e18, address(0)); // epoch 1: 120%
        assertEq(pool.maxPayout(bob), 360_000e18);
        assertEq(pool.maxPayout(alice), 18_000e18);
        assertEq(pool.maxPayout(carol), 6_000e18);

        vm.expectEmit(false, false, false, true, address(pool));
        emit JetFiPool.EpochChanged(0);
        vm.prank(alice);
        pool.exit(); // net lifetime 245k < 250k: back to epoch 0
        assertEq(pool.lifetimeDeposits(), 245_000e18);
        assertEq(pool.epoch(), 0);
        assertEq(pool.maxPayout(bob), 360_000e18); // unchanged
        assertEq(pool.maxPayout(carol), 6_000e18); // keeps its epoch-1 cap, not raised to 150%
        vm.prank(carol);
        pool.deposit(1_000e18, address(0)); // a new tranche in epoch 0 gets 150% again
        assertEq(pool.maxPayout(carol), 7_500e18);

        vm.prank(bob);
        pool.deposit(755_000e18, address(0)); // net lifetime 1.001M: epoch 2, 90% on the top-up
        assertEq(pool.epoch(), 2);
        assertEq(pool.maxPayout(bob), 360_000e18 + 679_500e18);
        vm.expectEmit(false, false, false, true, address(pool));
        emit JetFiPool.EpochChanged(1);
        vm.prank(carol);
        pool.exit(); // net lifetime 995k < 1M: back to epoch 1
        assertEq(pool.lifetimeDeposits(), 995_000e18);
        assertEq(pool.epoch(), 1);
        assertEq(pool.maxPayout(bob), 1_039_500e18); // the epoch-2 tranche keeps its 90%

        vm.prank(alice);
        pool.deposit(1_000e18, address(0)); // new cycle in epoch 1: 120%
        assertEq(pool.maxPayout(alice), 1_200e18);
    }

    function test_RejectsTaxedDepositToken() public {
        TaxToken taxed = new TaxToken();
        JetFiPool taxedPool = new JetFiPool(address(taxed), team, 25e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        taxed.mint(alice, 100e18);
        vm.startPrank(alice);
        taxed.approve(address(taxedPool), 100e18);
        vm.expectRevert(JetFiPool.UnsupportedToken.selector);
        taxedPool.deposit(100e18, address(0));
        vm.stopPrank();
    }
}
