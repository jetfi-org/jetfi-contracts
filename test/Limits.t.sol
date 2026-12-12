// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// @dev Helper wallet: tries to claim twice in one transaction.
contract DoubleClaimer {
    JetFiPool internal pool;
    constructor(JetFiPool p) { pool = p; }
    function approve(TestToken t) external { t.approve(address(pool), type(uint256).max); }
    function dep(uint256 a) external { pool.deposit(a, address(0)); }
    function claimTwice() external { pool.claim(); pool.claim(); }
}

/// Focused review of the payout limits: claim 5% / 24h, express 5%+5%*share / 24h-12h*share with
/// the 20% daily extra budget, the 5% daily exit budget, caps, reserves, fees and dust.
contract LimitsTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    uint256 internal constant T0 = 1_800_000_000; // 08:00 UTC
    uint256 internal constant E = 1e18;
    uint256 internal nextId = 0x5000;

    struct P {
        uint256 principal; uint256 fresh; uint256 baseCap; uint256 reinvested; uint256 paid; uint256 accrued;
        bool active; bool capped; uint64 lastClaimAt; uint256 claimed; uint256 claimedNet;
    }

    function setUp() public {
        vm.warp(T0);
        coin = new TestToken();
        pool = new JetFiPool(address(coin), address(0xFEE), 1e18, 50e18, 1e40, 2e40, 5_000e18, 50e18, 250e18, 1_000e18);
    }

    // ───────────────────────── helpers ─────────────────────────
    function _w() internal returns (address u) {
        u = address(uint160(nextId++));
        coin.mint(u, 1e32);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
    }

    function _dep(address u, uint256 a) internal { vm.prank(u); pool.deposit(a, address(0)); }
    function _claim(address u) internal returns (uint256 gross) {
        uint256 b = _p(u).paid;
        vm.prank(u);
        pool.claim();
        gross = _p(u).paid - b;
    }
    function _exit(address u) internal returns (uint256 net, uint256 outflow) {
        uint256 b = coin.balanceOf(u);
        uint256 f = pool.pendingFees();
        vm.prank(u);
        pool.exit();
        net = coin.balanceOf(u) - b;
        outflow = net + (pool.pendingFees() - f);
    }
    function _p(address u) internal view returns (P memory r) {
        JetFiPool.Position memory p = pool.getPosition(u);
        (r.principal, r.fresh, r.baseCap, r.reinvested, r.paid, r.accrued, r.active, r.capped) =
            (p.principal, p.freshDeposited, p.baseCap, p.reinvested, p.paid, p.accrued, p.active, p.capped);
        (r.lastClaimAt, r.claimed, r.claimedNet) = (pool.lastClaimAt(u), p.claimed, p.claimedNet); // v2.2: cooldown per wallet
    }
    function _nextMidnight() internal view returns (uint256) { return (vm.getBlockTimestamp() / 1 days + 1) * 1 days; }
    /// sets free balance to exactly `f` (simulates a drained pool without breaking reserves)
    function _setFree(uint256 f) internal {
        deal(address(coin), address(pool), pool.pendingFees() + pool.pendingReferrals() + f);
        assertEq(pool.freeBalance(), f);
    }

    // ───────────────── 1. one wallet, more than one claim per window ─────────────────

    /// Safe: a helper contract cannot claim twice in one transaction.
    function test_L01_sameTxDoubleClaimReverts() public {
        DoubleClaimer h = new DoubleClaimer(pool);
        coin.mint(address(h), 1e24);
        h.approve(coin);
        coin.mint(address(h), 1e30);
        h.dep(1_000_000 * E);
        vm.warp(vm.getBlockTimestamp() + 10 days); // accrued 250k > 5% of free: first claim is partial
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        h.claimTwice();
    }

    /// Safe: a top-up does not reset the cooldown.
    function test_L02_claimTopUpClaimReverts() public {
        address a = _w();
        _dep(a, 1000 * E);
        _dep(_w(), 100_000 * E);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _claim(a);
        _dep(a, 50_000 * E);
        vm.warp(vm.getBlockTimestamp() + 1 days - 1);
        vm.prank(a);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(vm.getBlockTimestamp() + 1);
        _claim(a);
    }

    /// Fixed in v2.2 (was FINDING low): a new cycle used to start with lastClaimAt = 0, so a wallet
    /// whose claim completed the cycle could re-deposit, buy an afterburner (instant 5-day advance)
    /// and claim again in the same block. The cooldown is now per wallet: the second claim reverts.
    /// v3: a claim completes the cycle when it empties accrued after the body was withdrawn.
    function test_L03_newCycleKeepsCooldown_complete() public {
        address a = _w();
        address whale = _w();
        _dep(a, 1000 * E);
        _dep(whale, 1_000_000 * E);
        vm.warp(vm.getBlockTimestamp() + 101 days); // a reaches its 150% cap (free stays > 50% of capital)
        vm.prank(a);
        pool.withdrawPrincipal(); // the whole body in one call; the ROI stays accrued
        assertTrue(_p(a).active);
        uint256 g1 = _claim(a); // completes the cycle
        assertEq(g1, 1500 * E);
        assertFalse(_p(a).active);
        uint256 t1 = vm.getBlockTimestamp();
        // same block: new cycle, afterburner, second claim -> cooldown
        _dep(a, 400_000 * E);
        vm.prank(a);
        pool.buyAfterburner();
        assertEq(_p(a).lastClaimAt, t1);
        vm.prank(a);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(t1 + 1 days - 1);
        vm.prank(a);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(t1 + 1 days);
        assertGt(_claim(a), 0); // the advance stays accrued and is claimable after the cooldown
    }

    /// Same after an exit: claim -> exit -> deposit -> afterburner -> claim in one block reverts.
    function test_L03b_newCycleKeepsCooldown_exit() public {
        address a = _w();
        _dep(_w(), 1_000_000 * E);
        _dep(a, 10_000 * E);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        _claim(a);
        uint256 t1 = vm.getBlockTimestamp();
        _exit(a);
        _dep(a, 200_000 * E);
        vm.prank(a);
        pool.buyAfterburner();
        vm.prank(a);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(t1 + 1 days);
        assertGt(_claim(a), 0);
    }

    /// Safe: express renewal never gives a cooldown under 12h and a partial share gives 24h-12h*share.
    function test_L04_expressRenewTiming() public {
        address a = _w();
        _dep(_w(), 1_000_000 * E);
        _dep(a, 10_000 * E);
        vm.prank(a);
        pool.buyExpress();
        uint256 until = pool.expressUntil(a);
        vm.warp(until - 1);
        _claim(a); // express claim one second before expiry
        vm.prank(a);
        pool.buyExpress(); // renew right after expiry would be the same
        vm.warp(vm.getBlockTimestamp() + 12 hours - 1);
        vm.prank(a);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(vm.getBlockTimestamp() + 1);
        _claim(a);
        // top-up doubles the base: share 50% -> 18h cooldown
        _dep(a, 10_000 * E);
        assertEq(pool.expressShareBps(a), 5000);
        vm.warp(vm.getBlockTimestamp() + 18 hours - 1);
        vm.prank(a);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(vm.getBlockTimestamp() + 1);
        _claim(a);
        // expiry without renewal: back to 24h
        vm.warp(pool.expressUntil(a) + 1);
        uint256 last = _p(a).lastClaimAt;
        if (vm.getBlockTimestamp() < last + 1 days) {
            vm.prank(a);
            vm.expectRevert(JetFiPool.ClaimCooldown.selector);
            pool.claim();
        }
    }

    // ───────────────── 1b. UTC-midnight boundaries ─────────────────

    /// Documented property: the exit budget is per calendar UTC day, so two days' budget can be
    /// spent one second apart (23:59:59 and 00:00:00).
    function test_L05_exitBudgetMidnightDouble() public {
        _dep(_w(), 1_000_000 * E);
        address e1 = _w(); address e2 = _w(); address e3 = _w();
        _dep(e1, 50_000 * E); _dep(e2, 50_000 * E); _dep(e3, 50_000 * E);
        uint256 free0 = pool.freeBalance();
        vm.warp(_nextMidnight() - 1);
        (, uint256 o1) = _exit(e1);
        vm.prank(e2);
        vm.expectRevert(JetFiPool.ExitLimit.selector); // same day: budget spent
        pool.exit();
        vm.warp(vm.getBlockTimestamp() + 1); // 00:00:00
        (, uint256 o2) = _exit(e2);
        uint256 total = o1 + o2;
        assertGt(total, free0 * 500 / 10_000); // more than one day's 5% in one second
        assertLe(total, free0 * 1000 / 10_000); // but never more than two budgets
        emit log_named_decimal_uint("exit outflow in 1 second, % of free x100", total * 10_000 / free0, 2);
    }

    /// Documented property: same for the express extra budget (20% / UTC day).
    function test_L06_expressBudgetMidnightDouble() public {
        address[10] memory w;
        for (uint256 i; i < 10; ++i) { w[i] = _w(); _dep(w[i], 100_000 * E); }
        vm.warp(vm.getBlockTimestamp() + 40 days);
        for (uint256 i; i < 10; ++i) { vm.prank(w[i]); pool.buyExpress(); }
        vm.warp(_nextMidnight() - 1);
        uint256 free0 = pool.freeBalance();
        uint256 extra1; uint256 extra2; uint256 out;
        for (uint256 i; i < 5; ++i) {
            uint256 f = pool.freeBalance();
            uint256 g = _claim(w[i]);
            extra1 += g - f * 500 / 10_000;
            out += g;
        }
        assertLe(extra1, free0 * 2000 / 10_000);
        assertEq(extra1, pool.expressUsedToday());
        vm.warp(vm.getBlockTimestamp() + 1);
        for (uint256 i = 5; i < 10; ++i) {
            uint256 f = pool.freeBalance();
            uint256 g = _claim(w[i]);
            extra2 += g - f * 500 / 10_000;
            out += g;
        }
        assertEq(extra2, pool.expressUsedToday());
        emit log_named_decimal_uint("express extra before midnight, % of free x100", extra1 * 10_000 / free0, 2);
        emit log_named_decimal_uint("express extra after midnight,  % of free x100", extra2 * 10_000 / free0, 2);
        emit log_named_decimal_uint("total gross claimed in 1 second, % of free x100", out * 10_000 / free0, 2);
    }

    // ───────────────── 1c. exit vs claims, exit loops ─────────────────

    /// Safe: claims before an exit reduce it (cash of the cycle <= 80% fresh); claim after exit is impossible.
    function test_L07_exitAfterClaimsAndClaimAfterExit() public {
        address a = _w();
        _dep(_w(), 1_000_000 * E);
        _dep(a, 10_000 * E);
        uint256 cash;
        for (uint256 d; d < 6; ++d) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            vm.prank(a); pool.reinvest();
        }
        vm.warp(vm.getBlockTimestamp() + 1 days - 1);
        uint256 b = coin.balanceOf(a);
        _claim(a);
        cash += coin.balanceOf(a) - b;
        (uint256 net,) = _exit(a);
        cash += net;
        assertLe(cash, 8_000 * E);
        vm.prank(a);
        vm.expectRevert(JetFiPool.Inactive.selector);
        pool.claim();
    }

    /// Safe: exit + re-deposit loops lose 30% each and consume the shared budget.
    function test_L08_exitRedepositLoop() public {
        address a = _w();
        _dep(_w(), 1_000_000 * E);
        uint256 b0 = coin.balanceOf(a);
        uint256 loops;
        for (uint256 i; i < 20; ++i) {
            _dep(a, 10_000 * E);
            vm.prank(a);
            try pool.exit() { loops++; } catch { break; }
        }
        uint256 lost = b0 - coin.balanceOf(a);
        assertGe(lost, loops * 3_000 * E);
        assertLe(pool.exitUsedToday(), (pool.freeBalance() + pool.exitUsedToday()) * 500 / 10_000);
        emit log_named_uint("loops before ExitLimit", loops);
        emit log_named_decimal_uint("lost by the looper", lost, 18);
    }

    // ───────────────── 2. dust / rounding ─────────────────

    /// Safe: free < 20 wei reverts NoLiquidity without touching the cooldown; free >= 20 pays >= 1 wei net.
    function testFuzz_L09_tinyFree(uint256 f) public {
        f = bound(f, 0, 2_000);
        address a = _w();
        _dep(a, 10_000 * E);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setFree(f);
        P memory before = _p(a);
        before.accrued = pool.pendingEarnings(a);
        uint256 b = coin.balanceOf(a);
        vm.prank(a);
        if (f < 20) {
            vm.expectRevert(JetFiPool.NoLiquidity.selector);
            pool.claim();
            assertEq(_p(a).lastClaimAt, before.lastClaimAt);
            return;
        }
        pool.claim();
        P memory aft = _p(a);
        uint256 gross = aft.paid - before.paid;
        assertEq(gross, f * 500 / 10_000);
        assertGe(coin.balanceOf(a) - b, 1); // a claim that resets the cooldown always pays something
        assertEq(before.accrued - aft.accrued, gross); // remainder preserved
    }

    /// Safe: net >= 1 for any gross >= 1 and fees never exceed the gross.
    function testFuzz_L09b_feeRounding(uint256 gross) public pure {
        gross = bound(gross, 1, 1e36);
        uint256 dev = gross * 500 / 10_000;
        uint256 kept = gross * 500 / 10_000;
        assertLe(dev + kept, gross);
        assertGe(gross - dev - kept, 1);
    }

    /// Safe: no permanent "pays 0, resets cooldown" loop at 20..39 wei of free: 1 wei per claim,
    /// the claimer can always wait for a deposit; nobody else can force the reset.
    function test_L09c_dustClaimStillProgresses() public {
        address a = _w();
        _dep(a, 10_000 * E);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setFree(25);
        assertEq(_claim(a), 1);
        _dep(_w(), 1_000 * E); // any deposit restores the 5%
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertGt(_claim(a), 40 * E);
    }

    // ───────────────── 3. partial claims and caps ─────────────────

    /// Safe: many partial claims never exceed cashPayoutCap, the remainder is preserved, the
    /// capped flag is set when the cap is reached. v3: once capped the body is withdrawn alongside
    /// the claims (5% of free each); the cycle completes when both the body and accrued are empty.
    function test_L10_partialClaimsCapAndFlag() public {
        address whale = _w();
        address feeder = _w();
        _dep(whale, 100_000 * E);
        uint256 sum;
        uint256 partials;
        bool sawCapped;
        for (uint256 d; d < 2000 && _p(whale).active; ++d) {
            vm.warp(vm.getBlockTimestamp() + (d < 4 ? 1 days : 5 days)); // claims every 5 days: backlog > 5%
            if (d < 4) { vm.prank(whale); pool.reinvest(); continue; } // reinvested > 0
            coin.mint(address(pool), 5_000 * E); // outside inflow (donation) keeps free alive
            _dep(feeder, 1 * E);
            P memory pre = _p(whale);
            pre.accrued = pool.pendingEarnings(whale);
            pre.capped = pre.capped || pre.paid + pre.accrued >= pre.baseCap;
            if (pre.capped && pool.principalOf(whale) != 0) {
                vm.prank(whale);
                pool.withdrawPrincipal(); // nothing left to earn: take the body out too
                if (!_p(whale).active) break; // the last withdrawal completed the cycle
            }
            if (pre.accrued == 0) continue; // the ROI is fully claimed: only the body is left
            uint256 free = pool.freeBalance();
            vm.prank(whale);
            pool.claim();
            P memory post = _p(whale);
            uint256 g = post.paid - pre.paid;
            assertLe(g, free * 500 / 10_000);
            assertEq(pre.accrued - post.accrued, g); // remainder preserved
            if (g < pre.accrued) partials++;
            if (pre.capped) sawCapped = true;
            if (post.active && post.paid + post.accrued >= post.baseCap) assertTrue(post.capped);
            sum += g;
            assertEq(post.claimed, sum);
            assertLe(sum, post.baseCap);
        }
        P memory fin = _p(whale);
        assertFalse(fin.active);
        assertEq(pool.getPosition(whale).principalWithdrawn, 100_000 * E);
        assertTrue(sawCapped);
        assertGt(partials, 10);
        assertGt(fin.reinvested, 0);
        assertEq(sum, fin.baseCap - fin.reinvested); // cash claims stop exactly at cashPayoutCap
        assertEq(pool.totalActivePrincipal(), _p(feeder).capped ? 0 : _p(feeder).principal);
        emit log_named_uint("partial claims", partials);
        emit log_named_decimal_uint("cash claimed (= baseCap)", sum, 18);
    }

    // ───────────────── 4. Sybil splitting ─────────────────

    /// Documented race: N wallets x 5% in one block drain free geometrically (x0.9525 per claim);
    /// each wallet only takes its own accrued.
    function test_L11_sybilGeometricDrain() public {
        uint256 n = 60;
        address[] memory w = new address[](n);
        for (uint256 i; i < n; ++i) { w[i] = _w(); _dep(w[i], 100_000 * E); }
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _setFree(500_000 * E); // each wallet has 75k accrued > 5% of free (simulated weak pool)
        uint256 free0 = pool.freeBalance();
        uint256 taken;
        for (uint256 i; i < n; ++i) {
            uint256 own = pool.pendingEarnings(w[i]);
            uint256 f = pool.freeBalance();
            uint256 g = _claim(w[i]);
            assertLe(g, f * 500 / 10_000);
            assertLe(g, own);
            taken += g;
            if (i == 0 || i == 13 || i == 29 || i == 47 || i == n - 1) {
                emit log_named_uint("wallets", i + 1);
                emit log_named_decimal_uint("  free left, % x100", pool.freeBalance() * 10_000 / free0, 2);
            }
        }
        assertLt(pool.freeBalance() * 10_000 / free0, 6_000);
    }

    /// Safe: the exit budget is global, so splitting across wallets does not raise it.
    function test_L11b_sybilExitBudgetGlobal() public {
        _dep(_w(), 1_000_000 * E);
        address[] memory w = new address[](40);
        for (uint256 i; i < 40; ++i) { w[i] = _w(); _dep(w[i], 2_000 * E); }
        uint256 base = pool.freeBalance();
        uint256 out;
        uint256 ok;
        for (uint256 i; i < 40; ++i) {
            uint256 fees0 = pool.pendingFees();
            uint256 b = coin.balanceOf(w[i]);
            vm.prank(w[i]);
            try pool.exit() {
                ok++;
                out += coin.balanceOf(w[i]) - b + pool.pendingFees() - fees0;
            } catch {}
        }
        assertLe(out, base * 500 / 10_000);
        assertEq(out, pool.exitUsedToday());
        emit log_named_uint("sybil exits that fit", ok);
        emit log_named_decimal_uint("exit outflow, % of free x100", out * 10_000 / base, 2);
    }

    // ───────────────── 5. griefing ─────────────────

    /// Griefing: an exit that nearly fills the budget can be blocked by a 1 USDT deposit + exit
    /// front-run (cost ~0.3 USDT) or by any claim that shrinks free (cost 0).
    function test_L12_griefExitNearBudget() public {
        _dep(_w(), 1_000_000 * E);
        address c = _w();
        _dep(c, 100_000 * E);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        address v = _w();
        // victim outflow 0.8*Dv just under the budget 5% * (F + 0.95*Dv)
        uint256 dv = pool.freeBalance() * 500 / 7525 - 0.5e18;
        _dep(v, dv);
        uint256 budget = pool.freeBalance() * 500 / 10_000;
        uint256 vOut = dv * 8000 / 10_000;
        assertLt(vOut, budget);
        emit log_named_decimal_uint("victim outflow / budget, % x100", vOut * 10_000 / budget, 2);
        uint256 snap = vm.snapshotState();
        vm.prank(v); pool.exit(); // fits when nobody front-runs
        vm.revertToState(snap);
        snap = vm.snapshotState();
        // front-run 1: dust round trip
        address att = _w();
        uint256 b = coin.balanceOf(att);
        _dep(att, 1 * E);
        _exit(att);
        vm.prank(v);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
        emit log_named_decimal_uint("attacker cost (dust round trip), USDT", b - coin.balanceOf(att), 18);
        vm.revertToState(snap);
        // front-run 2: any claim of own earnings shrinks free and the budget
        _claim(c);
        vm.prank(v);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
    }

    /// Griefing: block ALL exits for a day by filling the budget at 00:00 UTC.
    /// Cost = 30% of the round trip = ~1.9% of free per day (without a self-referral chain).
    function test_L12b_griefExitBudgetWholeDay() public {
        _dep(_w(), 1_000_000 * E);
        address v = _w();
        _dep(v, 1_000 * E); // small honest exit (outflow 800)
        vm.warp(_nextMidnight());
        uint256 free = pool.freeBalance();
        address att = _w();
        // 0.8 d ~= 5% * (free + 0.95 d)
        uint256 d = (free * 500 / 10_000) * 10_000 / 7525 - 1e18;
        uint256 b = coin.balanceOf(att);
        _dep(att, d);
        _exit(att);
        uint256 cost = b - coin.balanceOf(att);
        vm.prank(v);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
        emit log_named_decimal_uint("attacker cost per day, % of free x100", cost * 10_000 / free, 2);
        emit log_named_decimal_uint("attacker cost per day, USDT", cost, 18);
        // the victim's 7-day window costs the attacker 7x that
    }

    /// Griefing (minor): front-running a claim lowers its 5% and still burns the 24h cooldown;
    /// the unpaid remainder stays accrued (delay, not loss). No minOut parameter.
    function test_L13_claimFrontRunBurnsCooldown() public {
        address v = _w(); address att = _w();
        _dep(v, 500_000 * E); _dep(att, 500_000 * E);
        vm.warp(vm.getBlockTimestamp() + 20 days);
        uint256 expected = pool.freeBalance() * 500 / 10_000;
        _claim(att);
        uint256 got = _claim(v);
        assertLt(got, expected);
        assertGt(_p(v).accrued, 0);
        emit log_named_decimal_uint("victim got / expected, % x100", got * 10_000 / expected, 2);
    }

    // ───────────────── 6. budget formulas at small free ─────────────────

    /// Safe: tiny free gives ExitLimit / 5% fallback, never a panic; usedToday larger than the
    /// current budget clamps the express extra to 0.
    function test_L14_budgetsWithTinyFree() public {
        address a = _w(); address x = _w();
        _dep(a, 10_000 * E); _dep(x, 10_000 * E);
        vm.prank(x); pool.buyExpress();
        vm.warp(vm.getBlockTimestamp() + 1 days); // 08:00 UTC
        _setFree(2_000 * E); // x accrued 250 > 5% of free (100)
        assertEq(_claim(x), 200 * E); // 10%: 100 normal + 100 express extra
        assertEq(pool.expressUsedToday(), 100 * E);
        _setFree(100); // used today (100e18) >> 20% of (free + used)
        vm.prank(a);
        vm.expectRevert(JetFiPool.ExitLimit.selector);
        pool.exit();
        vm.warp(vm.getBlockTimestamp() + 12 hours); // 20:00, same UTC day
        assertEq(_claim(x), 5); // falls back to 5% of 100 wei, no underflow
        assertEq(pool.expressUsedToday(), 100 * E);
        _setFree(0);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        vm.prank(x);
        vm.expectRevert(JetFiPool.NoLiquidity.selector);
        pool.claim();
    }

    // ───────────────── 7. fees on the paid amount ─────────────────

    /// Safe: fees and the pool share are computed on the PAID gross, not the requested accrued.
    function test_L15_feesOnPaidAmount() public {
        address a = _w();
        _dep(a, 1_000_000 * E);
        vm.warp(vm.getBlockTimestamp() + 60 days);
        uint256 own = pool.pendingEarnings(a);
        uint256 free = pool.freeBalance();
        uint256 fees = pool.pendingFees();
        uint256 bal = coin.balanceOf(address(pool));
        uint256 g = _claim(a);
        assertLt(g, own); // partial
        assertEq(g, free * 500 / 10_000);
        assertEq(pool.pendingFees() - fees, g * 500 / 10_000);
        assertEq(bal - coin.balanceOf(address(pool)), g - 2 * (g * 500 / 10_000));
        assertEq(free - pool.freeBalance(), g - g * 500 / 10_000); // 5% retained stays free
        assertLe(pool.pendingFees() + pool.pendingReferrals(), coin.balanceOf(address(pool)));
    }

    // ───────────────── 8. end state: drained and recovered ─────────────────

    /// Documented race: after free is drained, a new deposit is shared by whoever claims first,
    /// each at most 5% of the current free; nobody can take more than their own accrued.
    function test_L16_recoveryAfterDrain() public {
        address[] memory w = new address[](5);
        for (uint256 i; i < 5; ++i) { w[i] = _w(); _dep(w[i], 100_000 * E); }
        vm.warp(vm.getBlockTimestamp() + 80 days);
        _setFree(19); // drained
        for (uint256 i; i < 5; ++i) {
            vm.prank(w[i]);
            vm.expectRevert(JetFiPool.NoLiquidity.selector);
            pool.claim();
        }
        address n = _w();
        _dep(n, 50_000 * E);
        uint256 free = pool.freeBalance();
        uint256 total;
        for (uint256 i; i < 5; ++i) {
            uint256 f = pool.freeBalance();
            uint256 g = _claim(w[i]);
            assertEq(g, f * 500 / 10_000);
            total += g;
        }
        // the newcomer cannot jump the queue: its accrued is ~0
        vm.prank(n);
        vm.expectRevert(JetFiPool.NoEarnings.selector);
        pool.claim();
        emit log_named_decimal_uint("5 old wallets took, % of new free x100", total * 10_000 / free, 2);
    }
}
