// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Token that tries to re-enter the pool from transferFrom and records the revert reason.
contract ReentrantToken is TestToken {
    JetFiPool public pool;
    bytes public reason;
    bool public armed;

    function arm(JetFiPool p) external { pool = p; armed = true; }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        if (armed) {
            armed = false;
            try pool.poke(from) {} catch (bytes memory r) { reason = r; }
        }
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// Token whose transfer/transferFrom can return false or revert on demand.
contract FlakyToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint8 public mode; // 0 ok, 1 return false, 2 revert

    function setMode(uint8 m) external { mode = m; }
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        if (mode == 2) revert("blocked");
        if (mode == 1) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (mode == 2) revert("blocked");
        if (mode == 1) return false;
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// USDT-on-Ethereum style token: transfer/transferFrom return nothing.
contract NoReturnToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address spender, uint256 amount) external { allowance[msg.sender][spender] = amount; }
    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }
    function transferFrom(address from, address to, uint256 amount) external {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

/// Pre-audit pass: one test per custom error not covered elsewhere, views of inactive positions,
/// non-standard token handling, and PoCs for the economic / timing findings of the pre-audit report.
contract PreAuditTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");
    address internal team = makeAddr("team");
    uint256 internal t;

    function setUp() public {
        coin = new TestToken();
        pool = _pool(address(coin), 25e18);
        address[4] memory users = [alice, bob, carol, dave];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 10_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = 20_000 days + 1 hours; // 01:00 UTC
        vm.warp(t);
    }

    function _pool(address token, uint256 minDep) internal returns (JetFiPool) {
        return new JetFiPool(token, team, minDep, minDep < 50e18 && minDep < 25e18 ? minDep : 50e18,
            250_000e18, 1_000_000e18, minDep < 25e18 ? minDep : 5_000e18, 50e18, 250e18, 1_000e18);
    }

    function _warp(uint256 dt) internal {
        t += dt;
        vm.warp(t);
    }

    function _funded(JetFiPool p, TestToken c, address u) internal {
        c.mint(u, 1_000_000e18);
        vm.prank(u);
        c.approve(address(p), type(uint256).max);
    }

    // ───────────────────────────── custom errors ─────────────────────────────

    function test_Err_InvalidConfigEveryBranch() public {
        address tk = address(coin);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // token without code
        new JetFiPool(alice, team, 1, 1, 2, 3, 1, 1, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // zero fee recipient
        new JetFiPool(tk, address(0), 1, 1, 2, 3, 1, 1, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // zero min deposit
        new JetFiPool(tk, team, 0, 1, 2, 3, 1, 1, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // minRefDeposit < minDeposit
        new JetFiPool(tk, team, 2, 1, 2, 3, 2, 1, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // epoch1 == 0
        new JetFiPool(tk, team, 1, 1, 0, 3, 1, 1, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // epoch2 <= epoch1
        new JetFiPool(tk, team, 1, 1, 3, 3, 1, 1, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // rankVolume < minRefDeposit
        new JetFiPool(tk, team, 1, 2, 2, 3, 1, 1, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // pilot price 0
        new JetFiPool(tk, team, 1, 1, 2, 3, 1, 0, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // captain <= pilot
        new JetFiPool(tk, team, 1, 1, 2, 3, 1, 2, 2, 3);
        vm.expectRevert(JetFiPool.InvalidConfig.selector); // commander <= captain
        new JetFiPool(tk, team, 1, 1, 2, 3, 1, 1, 3, 3);
        new JetFiPool(tk, team, 1, 1, 2, 3, 1, 1, 2, 3); // the minimal valid config deploys
    }

    function test_Err_ReentrantFromTokenCallback() public {
        ReentrantToken rt = new ReentrantToken();
        JetFiPool p = _pool(address(rt), 25e18);
        _funded(p, rt, alice);
        rt.arm(p);
        vm.prank(alice);
        p.deposit(100e18, address(0)); // the token re-enters poke() from transferFrom
        assertEq(bytes4(rt.reason()), JetFiPool.Reentrant.selector);
        assertTrue(p.canBeUpline(alice));
    }

    function test_Err_NoEarningsInTheSameBlock() public {
        vm.startPrank(alice);
        pool.deposit(100e18, address(0));
        vm.expectRevert(JetFiPool.NoEarnings.selector);
        pool.claim();
        vm.stopPrank();
    }

    function test_Err_TokenTransferFailedOnFalseAndRevert() public {
        FlakyToken ft = new FlakyToken();
        JetFiPool p = new JetFiPool(address(ft), team, 25e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        ft.mint(alice, 1_000e18);
        vm.prank(alice);
        ft.approve(address(p), type(uint256).max);
        ft.setMode(1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.TokenTransferFailed.selector); // transferFrom returned false
        p.deposit(100e18, address(0));
        ft.setMode(0);
        vm.prank(alice);
        p.deposit(100e18, address(0));
        _warp(1 days);
        ft.setMode(2);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.TokenTransferFailed.selector); // transfer reverted
        p.claim();
        ft.setMode(1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.TokenTransferFailed.selector); // transfer returned false
        p.withdrawFees();
    }

    /// Tokens without a return value (USDT on Ethereum) work: the BSC USDT returns bool, but the
    /// pool does not depend on it.
    function test_NoReturnTokenIsSupported() public {
        NoReturnToken nt = new NoReturnToken();
        JetFiPool p = new JetFiPool(address(nt), team, 25e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        nt.mint(alice, 1_000e18);
        vm.prank(alice);
        nt.approve(address(p), type(uint256).max);
        vm.prank(alice);
        p.deposit(1_000e18, address(0));
        _warp(1 days);
        vm.prank(alice);
        p.claim();
        assertEq(nt.balanceOf(alice), 22.5e18); // 25 gross (2.5%), 90% net
        p.withdrawFees();
        assertEq(nt.balanceOf(team), 50e18 + 1.25e18);
    }

    /// Both NothingToExit branches: no basis at all, and a basis whose 80% cash cap is zero.
    function test_Err_NothingToExitWithoutFreshMoney() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(100e18, address(0));
        vm.prank(bob);
        pool.deposit(1_000e18, alice); // alice earns 60 of referral
        vm.prank(alice);
        pool.exit();
        vm.startPrank(alice);
        pool.reinvestReferral(); // new cycle funded only by referral credits: freshDeposited == 0
        vm.expectRevert(JetFiPool.NothingToExit.selector); // basis 0
        pool.exit();
        _warp(1 days);
        pool.reinvest(); // basis = reinvested > 0, but the cash cap is 80% of 0 fresh
        vm.expectRevert(JetFiPool.NothingToExit.selector);
        pool.exit();
        vm.stopPrank();
    }

    /// Perk prices round to zero on wei-sized positions (possible only with a wei-sized minDeposit).
    function test_Err_NotEarningForDustPerks() public {
        JetFiPool p = new JetFiPool(address(coin), team, 1, 1, 1e30, 2e30, 1, 1, 2, 3);
        vm.prank(alice);
        coin.approve(address(p), type(uint256).max);
        vm.startPrank(alice);
        p.deposit(30, address(0));
        vm.expectRevert(JetFiPool.NotEarning.selector);
        p.buyExpress();
        vm.stopPrank();
    }

    /// PoC (Info): claims always leave up to 19 wei that nobody can take (5% of < 20 wei rounds to 0).
    ///      Also: claims below 20 wei pay no team fee (both 5% parts round to zero).
    function test_Err_NoLiquidityLeavesAtMost19Wei() public {
        JetFiPool p = new JetFiPool(address(coin), team, 1, 1, 1e30, 2e30, 1, 1, 2, 3);
        vm.prank(alice);
        coin.approve(address(p), type(uint256).max);
        vm.prank(alice);
        p.deposit(1_000, address(0)); // 50 wei fee, free 950
        uint256 feesBefore = p.pendingFees();
        for (uint256 i; i < 400 && p.freeBalance() >= 20; ++i) {
            _warp(1 days);
            vm.prank(alice);
            p.claim();
        }
        uint256 free = p.freeBalance();
        assertGt(free, 0);
        assertLt(free, 20);
        _warp(1 days);
        assertGt(p.pendingEarnings(alice), 0);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NoLiquidity.selector);
        p.claim();
        assertLt(p.pendingFees() - feesBefore, 50); // most tiny claims paid no fee at all
    }

    // ───────────────────────────── views ─────────────────────────────

    function test_ViewsOfInactivePositionAreZero() public view {
        assertEq(pool.pendingEarnings(dave), 0);
        (uint256 price, uint256 adv) = pool.afterburnerQuote(dave);
        assertEq(price + adv, 0);
        assertEq(pool.perkBase(dave), 0);
        (price, adv) = pool.expressQuote(dave);
        assertEq(price + adv, 0);
        assertEq(pool.expressShareBps(dave), 0);
        (uint256 a1, uint256 a2, uint256 a3, uint256 a4) = pool.reinvestQuote(dave);
        assertEq(a1 + a2 + a3 + a4, 0);
        uint64 unlockAt;
        (a1, a2, a3, unlockAt) = pool.bodyBuckets(dave);
        assertEq(a1 + a2 + a3 + unlockAt, 0);
        (a1, a2, a3, a4) = pool.principalQuote(dave);
        assertEq(a1 + a2 + a3 + a4, 0);
        assertEq(pool.cashPayoutCap(dave), 0);
        assertEq(pool.maxPayout(dave), 0);
        assertFalse(pool.isQualifiedReferrer(dave));
        assertFalse(pool.canBeUpline(dave));
        assertEq(pool.referralBps(dave, 6), 0);
        assertEq(pool.referralBps(dave, 3), 0); // no rank, no pass
        assertEq(pool.dailyRateBps(), pool.BASE_DAILY_RATE_BPS()); // empty pool
    }

    function test_Err_PassPriceOfUnknownTier() public {
        vm.expectRevert(JetFiPool.BadPassTier.selector);
        pool.passPrice(4);
    }

    /// PoC (Info), fixed in v2.2: referralBps(user, 0) returned the L5 rate for a ranked user; the
    ///      NatSpec says level is 1..5. Now every level outside 1..5 returns 0.
    function test_PA_ReferralBpsLevelZeroQuirk() public {
        vm.prank(alice);
        pool.buyPass(1);
        assertEq(pool.referralBps(alice, 0), 0);
        assertEq(pool.referralBps(alice, 5), pool.REF_L5_BPS());
    }

    // ───────────────────────────── PoCs: timing ─────────────────────────────

    /// PoC (Low): the exit budget is per UTC day, not a rolling 24h window. Two exits one second
    ///      apart around 00:00 UTC take ~1.7x the daily budget: in a bank run bots drain ~10% of free
    ///      liquidity within one block pair every midnight.
    function test_PA_ExitBudgetDoublesAcrossUtcMidnight() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(5_500e18, address(0));
        vm.prank(bob);
        pool.deposit(5_500e18, address(0));
        uint256 free0 = pool.freeBalance(); // 105,450
        uint256 budget = (free0 * pool.EXIT_DAILY_BPS()) / pool.BPS();
        vm.warp(20_001 days - 1); // 23:59:59 UTC
        vm.prank(alice);
        pool.exit(); // outflow 4,400
        vm.prank(bob);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
        vm.warp(20_001 days); // 00:00:00 UTC, one second later
        vm.prank(bob);
        pool.exit();
        assertEq(free0 - pool.freeBalance(), 8_800e18);
        assertGt(free0 - pool.freeBalance(), budget * 16 / 10);
    }

    /// PoC (Low): a claim front-running an exit lowers the exit budget (5% of a smaller free
    ///      balance) and makes an exit that fitted revert. Cheap for anyone with accrued earnings;
    ///      the victim can only retry once the pool grows (the claimed money does not come back).
    function test_PA_ClaimFrontRunTipsExitOverBudget() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        _warp(1 days);
        uint256 x = (pool.freeBalance() * 662) / 10_000; // exit outflow 0.8x lands just under 5% of free
        vm.prank(alice);
        pool.deposit(x, address(0));
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        pool.exit(); // fits without the front-run
        vm.revertToState(snap);
        vm.prank(carol);
        pool.claim(); // front-run
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
        _warp(1 days);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ExitLimit.selector); // the claimed money is gone for good
        pool.exit();
        vm.prank(dave);
        pool.deposit(10_000e18, address(0)); // only new inflow reopens the exit
        vm.prank(alice);
        pool.exit();
    }

    /// PoC (Info): the deposit that crosses an epoch threshold gets the new (lower) cap on its
    ///      WHOLE amount, so splitting it in two transactions yields a higher total cap.
    function test_PA_EpochCrossingDepositTakesNewCapOnWholeAmount() public {
        vm.prank(carol);
        pool.deposit(249_900e18, address(0));
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        pool.deposit(10_000e18, address(0));
        assertEq(pool.epoch(), 1);
        uint256 single = pool.cashPayoutCap(alice);
        assertEq(single, 12_000e18);
        vm.revertToState(snap);
        vm.startPrank(alice);
        pool.deposit(99e18, address(0)); // still epoch 0: 150%
        pool.deposit(9_901e18, address(0));
        vm.stopPrank();
        assertEq(pool.cashPayoutCap(alice), 99e18 * 15 / 10 + 9_901e18 * 12 / 10);
        assertGt(pool.cashPayoutCap(alice), single);
    }

    // ───────────────────────────── PoCs: referral ─────────────────────────────

    /// PoC (Info, undocumented): no compression. An unqualified level is skipped and its share
    ///      stays in the pool; the next upline still gets its own level's rate, not the skipped one.
    function test_PA_ReferralCreditsAreNotCompressed() public {
        vm.prank(alice);
        pool.deposit(100e18, address(0)); // qualified
        vm.prank(bob);
        pool.deposit(25e18, alice); // bob below minRefDeposit: unqualified
        vm.prank(carol);
        pool.deposit(1_000e18, bob);
        assertEq(pool.referralBalance(bob), 0);
        assertEq(pool.referralBalance(alice), 1.5e18 + 30e18); // 6% of bob's 25 + L2 3% of carol's 1,000
        assertEq(pool.freeBalance(), (1_125e18 * 95) / 100 - 31.5e18); // carol's skipped 6% stays free
    }

    /// PoC (Info): a link to an upline whose position is closed reverts with BadReferrer. If the
    ///      front end then retries without an upline, the wallet is locked without one forever.
    function test_PA_LinkToClosedPositionRevertsAndFallbackLocksForever() public {
        vm.prank(carol);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(100e18, address(0));
        vm.prank(alice);
        pool.exit();
        vm.prank(bob);
        vm.expectRevert(JetFiPool.BadReferrer.selector);
        pool.deposit(1_000e18, alice);
        vm.prank(bob);
        pool.deposit(1_000e18, address(0)); // fallback
        vm.prank(alice);
        pool.deposit(100e18, address(0)); // alice is back
        vm.prank(bob);
        vm.expectRevert(JetFiPool.UplineAlreadyFixed.selector);
        pool.deposit(1_000e18, alice); // the upline is fixed (none): a different one reverts
        assertEq(pool.referrer(bob), address(0));
        assertTrue(pool.referrerLocked(bob));
        assertEq(pool.referralBalance(alice), 0);
    }

    // ───────────────────────────── PoCs: end game ─────────────────────────────

    /// PoC (Info): when every position is capped, totalActivePrincipal == 0 and dailyRateBps()
    ///      reports the full 2.5% although nothing earns and the backlog exceeds free liquidity.
    ///      A "pool health" widget must not show dailyRateBps alone.
    function test_PA_DeadPoolReportsFullRate() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        _warp(1_000 days);
        pool.poke(alice);
        assertEq(pool.totalActivePrincipal(), 0);
        assertEq(pool.dailyRateBps(), pool.BASE_DAILY_RATE_BPS());
        assertEq(pool.pendingEarnings(alice), 1_500e18); // the whole 150% ROI cap...
        assertEq(pool.freeBalance(), 950e18);
        assertGt(pool.pendingEarnings(alice), pool.freeBalance()); // ...exceeds free liquidity
    }

    /// Long horizon: 40 wallets, 180 days of inflow with referral links and reinvesting, then
    /// 900 days of decay with claims every 3 days, then 10 idle years. Checks the accounting
    /// identities every month, that the pool is spent down to < 20 wei, that every reserve stays
    /// withdrawable at the end, and how a recovery deposit into a drained pool is absorbed by
    /// the accrued backlog of the old positions.
    function test_PA_LongHorizonAccountingAndEndgame() public {
        vm.pauseGasMetering(); // ~60k calls exceed the default per-test gas limit
        uint256 n = 40;
        address[] memory us = new address[](n);
        for (uint256 i; i < n; ++i) {
            us[i] = address(uint160(0xA000 + i));
            coin.mint(us[i], 1e27);
            vm.prank(us[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        uint256 seed = 42;
        for (uint256 day; day < 180; ++day) {
            _warp(1 days);
            for (uint256 k; k < 2; ++k) {
                seed = uint256(keccak256(abi.encode(seed)));
                uint256 idx = seed % n;
                address up = idx == 0 || (seed >> 8) % 4 == 0 ? address(0) : us[(seed >> 16) % idx];
                uint256 amount = 25e18 + ((seed >> 32) % 5_000e18);
                vm.prank(us[idx]);
                try pool.deposit(amount, up) {} catch {
                    vm.prank(us[idx]);
                    pool.deposit(amount, address(0));
                }
            }
            for (uint256 i; i < n; ++i) {
                vm.prank(us[i]);
                if (i % 5 == 0 && day % 7 == 0) { try pool.reinvest() {} catch {} }
                else { try pool.claim() {} catch {} }
            }
            if (day % 30 == 0) _checkAccounting(us);
        }
        for (uint256 step; step < 300; ++step) {
            _warp(3 days);
            for (uint256 i; i < n; ++i) {
                vm.prank(us[i]);
                try pool.claim() {} catch {}
            }
            if (step % 30 == 0) _checkAccounting(us);
        }
        _checkAccounting(us);
        assertLt(pool.freeBalance(), 20, "pool spent down to dust");

        // Recovery: a fresh deposit into the drained pool is mostly taken by the backlog in one round.
        vm.prank(dave);
        pool.deposit(10_000e18, address(0));
        uint256 freeAfterDeposit = pool.freeBalance();
        _warp(1 days);
        for (uint256 i; i < n; ++i) {
            vm.prank(us[i]);
            try pool.claim() {} catch {}
        }
        assertLt(pool.freeBalance(), freeAfterDeposit / 3, "backlog absorbs a recovery deposit");
        _checkAccounting(us);

        // Ten idle years: the index stays far from overflow; settling still works.
        _warp(3_650 days);
        for (uint256 i; i < n; ++i) {
            try pool.poke(us[i]) {} catch {}
        }
        assertLt(pool.rewardIndex(), 1e33);
        _checkAccounting(us);

        // Every reserve is withdrawable at the very end.
        for (uint256 i; i < n; ++i) {
            if (pool.referralBalance(us[i]) != 0) {
                vm.prank(us[i]);
                pool.withdrawReferral();
            }
        }
        pool.withdrawFees();
        assertEq(pool.pendingReferrals(), 0);
        assertEq(pool.pendingFees(), 0);
        assertEq(coin.balanceOf(address(pool)), pool.freeBalance());
    }

    function _checkAccounting(address[] memory us) internal view {
        uint256 bal = coin.balanceOf(address(pool));
        assertEq(bal, pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance(), "reserves");
        uint256 sumActive;
        uint256 sumRef = pool.referralBalance(dave);
        for (uint256 i; i < us.length; ++i) {
            sumRef += pool.referralBalance(us[i]);
            sumActive += _checkPosition(us[i]);
        }
        sumActive += _checkPosition(dave);
        assertEq(sumActive, pool.totalActivePrincipal(), "totalActivePrincipal drift");
        assertEq(sumRef, pool.pendingReferrals(), "pendingReferrals drift");
    }

    /// @return earning principal of `u` counted in totalActivePrincipal
    function _checkPosition(address u) internal view returns (uint256) {
        JetFiPool.Position memory p = pool.getPosition(u);
        if (!p.active) return 0;
        assertLe(p.paid + p.accrued, p.baseCap, "over cap");
        assertLe(p.claimed + p.reinvested, p.baseCap, "cash + reinvested > baseCap");
        if (p.capped) assertGe(p.paid + p.accrued, p.baseCap, "capped flag without cap");
        else assertLe(p.baseCap - p.paid - p.accrued, p.capLeft, "remaining cap > capLeft");
        return p.capped ? 0 : p.principal;
    }
}
