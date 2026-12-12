// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// PoCs for the second independent review. M-1b tests are inverted: they show the
/// perk-price snapshot no longer works (Express covers only the paid base; v3.2 removed Double reinvest). Parameters as in
/// script/DeployLocal.s.sol: minDeposit 1 USDT, minRefDeposit 50, epochs 250k / 1M, rank 5k, passes 50/250/1000.
contract ReReviewPoC is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal whale = makeAddr("whale");
    address internal lp = makeAddr("lp");
    address internal victim = makeAddr("victim");
    address internal front = makeAddr("front");
    address internal ref = makeAddr("ref");
    address internal team = makeAddr("team");
    uint256 internal t;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[5] memory users = [whale, lp, victim, front, ref];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 10_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = block.timestamp;
    }

    function _warp(uint256 dt) internal {
        t += dt;
        vm.warp(t);
    }

    function _paid(address u, function() external f) internal returns (uint256) {
        uint256 b = coin.balanceOf(u);
        vm.prank(u);
        f();
        return b - coin.balanceOf(u);
    }

    // ───────────────────────── M-1b: perk price snapshot (fixed) ─────────────────────────

    /// Express bought on a 1 USDT position covers 1 USDT only: after a 100k top-up the boost is
    /// pro rata (~0), claims stay at 24h / 5% until the express is bought on the real base.
    function test_M1b_ExpressBoughtOnDustThenTopUp() public {
        vm.prank(lp);
        pool.deposit(200_000e18, address(0)); // liquidity, epoch 0
        vm.prank(whale);
        pool.deposit(1e18, address(0));
        uint256 cost = _paid(whale, pool.buyExpress);
        assertEq(cost, 0.02e18);
        assertEq(pool.expressShareBps(whale), 10_000);
        vm.prank(whale);
        pool.deposit(100_000e18, address(0)); // top-up after the purchase
        assertEq(pool.expressUntil(whale), t + 30 days);
        assertEq(pool.expressShareBps(whale), 0); // 1 / 100,001 of the base: no boost

        _warp(20 days); // 50k accrued > 10% of free
        uint256 free = pool.freeBalance();
        vm.prank(whale);
        pool.claim();
        uint256 claimed1 = pool.getPosition(whale).claimed;
        assertEq(claimed1, free * 500 / 10_000); // the normal 5%
        _warp(12 hours);
        vm.prank(whale);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim(); // no 12h cadence either

        // The honest price: 2% of the whole base; the leftover 10 days on 1 USDT become ~9 seconds.
        (uint256 price, uint256 until) = pool.expressQuote(whale);
        assertEq(price, 100_001e18 * 200 / 10_000);
        assertEq(until, t + 30 days + uint256(10 days - 12 hours) * 1e18 / 100_001e18);
        assertEq(_paid(whale, pool.buyExpress), price);
        assertEq(pool.expressShareBps(whale), 10_000);
        _warp(12 hours);
        free = pool.freeBalance();
        vm.prank(whale);
        pool.claim(); // 12h after the last claim
        uint256 claimed2 = pool.getPosition(whale).claimed;
        assertEq(claimed2 - claimed1, free * 1000 / 10_000);
    }

    /// Express time bought on a dust cycle keeps its base x time: a year on 1 USDT is ~5 minutes
    /// on a 100k cycle, so it gives no express cadence there.
    function test_M1b_ExpressCarriedFromDustCycleToWhaleCycle() public {
        vm.prank(lp);
        pool.deposit(200_000e18, address(0));
        vm.prank(whale);
        pool.deposit(1e18, address(0));
        uint256 cost;
        for (uint256 i; i < 12; ++i) cost += _paid(whale, pool.buyExpress);
        assertEq(cost, 0.24e18);
        assertEq(pool.expressUntil(whale), t + 360 days); // same base: renewals stack as before
        vm.prank(whale);
        pool.exit(); // dust cycle closed
        _warp(1 days);
        vm.prank(whale);
        pool.deposit(100_000e18, address(0)); // new cycle
        assertEq(pool.expressShareBps(whale), 0);
        _warp(5 days);
        vm.prank(whale);
        pool.claim();
        _warp(12 hours);
        vm.prank(whale);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        (uint256 price, uint256 until) = pool.expressQuote(whale);
        assertEq(price, 2_000e18);
        assertEq(until, t + 30 days + uint256(360 days - 6 days - 12 hours) * 1e18 / 100_000e18); // + ~5 min
    }

    /// Perks on a position grown by reinvestReferral are priced on all its capital, also after a
    /// dust reinvest trimmed the earning principal of a capped position.
    function test_M1b_PerksCheapOnReferralFundedPosition() public {
        vm.prank(ref);
        pool.deposit(50e18, address(0));
        vm.prank(lp);
        pool.deposit(200_000e18, ref); // ref earns 6% = 12,000
        vm.prank(ref);
        pool.reinvestReferral();
        JetFiPool.Position memory p = pool.getPosition(ref);
        (uint256 principal, uint256 fresh, uint256 baseCap, uint256 reinvested) =
            (p.principal, p.freshDeposited, p.baseCap, p.refReinvested);
        assertEq(fresh, 50e18);
        assertEq(reinvested, 12_000e18);
        assertEq(principal, 12_050e18);
        assertEq(pool.perkBase(ref), 12_050e18);
        uint256 snap = vm.snapshotState();
        assertEq(baseCap, 18_075e18);
        assertEq(_paid(ref, pool.buyExpress), 241e18); // 2% of 12,050
        vm.revertToState(snap);

        // Capped with an unclaimed backlog, then a small reinvest: earning principal falls to 6,
        // but the perk base stays the capital put in (50 fresh + 12,006 reinvested).
        vm.prank(victim);
        pool.deposit(100e18, ref); // 6 USDT of referral, kept for later
        _warp(130 days);
        pool.poke(ref);
        vm.prank(ref);
        pool.reinvestReferral();
        p = pool.getPosition(ref);
        (principal, reinvested) = (p.principal, p.refReinvested);
        assertEq(principal, 6e18);
        assertEq(pool.perkBase(ref), 12_056e18);
        (uint256 price,) = pool.expressQuote(ref);
        assertEq(price, 241.12e18);
    }

    /// Partly covered express: half of the base paid -> claims every 18h, up to 7.5% of free.
    function test_M1b_ExpressProRataWhenBaseGrows() public {
        vm.prank(lp);
        pool.deposit(100_000e18, address(0));
        vm.prank(whale);
        pool.deposit(10_000e18, address(0));
        _paid(whale, pool.buyExpress);
        vm.prank(whale);
        pool.deposit(10_000e18, address(0)); // base 20,000, express paid on 10,000
        assertEq(pool.expressShareBps(whale), 5_000);
        _warp(20 days); // ~10k backlog > 7.5% of free
        uint256 free = pool.freeBalance();
        vm.prank(whale);
        pool.claim();
        uint256 c1 = pool.getPosition(whale).claimed;
        assertEq(c1, free * 750 / 10_000);
        _warp(18 hours - 1);
        vm.prank(whale);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        _warp(1);
        vm.prank(whale);
        pool.claim();
    }

    /// Renewing on a smaller base (new, smaller cycle) converts the unused time: base x time is
    /// kept, never increased; the next big cycle gets it back only pro rata.
    function test_M1b_ExpressRenewalConservesBaseTimesTime() public {
        vm.prank(lp);
        pool.deposit(200_000e18, address(0));
        vm.prank(whale);
        pool.deposit(10_000e18, address(0));
        _paid(whale, pool.buyExpress); // 30 days on 10,000
        _warp(1 days);
        vm.prank(whale);
        pool.exit();
        vm.prank(whale);
        pool.deposit(1_000e18, address(0)); // new cycle, base 1,000
        assertEq(pool.expressShareBps(whale), 10_000); // covers the smaller base fully
        assertEq(_paid(whale, pool.buyExpress), 20e18);
        assertEq(pool.expressUntil(whale), t + 30 days + 29 days * 10); // 29 days x 10,000 / 1,000
        assertEq(pool.expressBase(whale), 1_000e18);
        vm.prank(whale);
        pool.deposit(9_000e18, address(0)); // back to 10,000: 10% covered
        assertEq(pool.expressShareBps(whale), 1_000);
    }

    // ───────────────── L-1: top-up trimming slows the remaining entitlement ─────────────────

    /// A 1 USDT top-up (or a small reinvestReferral) at ~90% of the cap trims the old body to ~10%:
    /// the remaining ~10% of the cap now takes the full 36 days (90% cap / 2.5%) instead of ~4. No
    /// cash is lost, but daily accrual of the old part drops ~9x and the user has no way to undo it.
    function test_L1_DustTopUpSlowsRemainingEntitlementTenfold() public {
        vm.prank(lp);
        pool.deposit(2_000_000e18, address(0)); // keeps the rate at 2.5% (epoch 2 for later deposits)
        vm.prank(victim);
        pool.deposit(100_000e18, address(0)); // epoch 2: cap 90k
        _warp(31 days); // 77.5k of 90k accrued (~86%)
        uint256 before = pool.pendingEarnings(victim);
        _warp(1 days);
        uint256 dailyBefore = pool.pendingEarnings(victim) - before; // 2,500
        assertEq(dailyBefore, 2_500e18);
        vm.prank(victim);
        pool.deposit(1e18, address(0)); // dust top-up
        before = pool.pendingEarnings(victim);
        _warp(1 days);
        uint256 dailyAfter = pool.pendingEarnings(victim) - before;
        assertLt(dailyAfter, dailyBefore / 8); // ~278/day: the 10k remainder now needs ~36 days instead of 4
    }

    // ───────────── L-2: no slippage guard on deposit (epoch cap) ─────────────

    /// A deposit that lands after another one crossing the epoch threshold silently gets 120%
    /// instead of 150%: deposit() has no min-cap / expected-epoch parameter.
    function test_L2_DepositFrontRunAcrossEpochLowersVictimCap() public {
        vm.prank(lp);
        pool.deposit(245_000e18, address(0)); // UI shows epoch 0, 150%
        vm.prank(front);
        pool.deposit(5_000e18, address(0)); // lands first, crosses 250k
        vm.prank(victim);
        pool.deposit(10_000e18, address(0));
        assertEq(pool.maxPayout(victim), 12_000e18); // expected 15,000: -3,000 of cap, no revert
    }

    // ─────────────────────────── Info ───────────────────────────

    /// v2.2: the claim cooldown is per wallet. Before, a new cycle opened with a zero cooldown, so
    /// the last claim of the old cycle and an afterburner-funded claim of the new one could happen
    /// in the same block. Now the second claim waits for the cooldown.
    function test_I_ClaimCooldownSurvivesNewCycle() public {
        vm.prank(lp);
        pool.deposit(1_000_000e18, address(0));
        vm.prank(victim);
        pool.deposit(1_000e18, address(0));
        _warp(120 days);
        vm.prank(victim);
        pool.withdrawPrincipal(); // v3: body out first (lock over), the 1,500 ROI stays accrued
        vm.prank(victim);
        pool.claim(); // empties accrued after the withdrawal: completes the cycle
        assertEq(pool.maxPayout(victim), 0);
        uint64 last = pool.lastClaimAt(victim);
        assertEq(last, block.timestamp);
        vm.prank(victim);
        pool.deposit(1_000e18, address(0));
        vm.prank(victim);
        pool.buyAfterburner();
        assertEq(pool.lastClaimAt(victim), last); // the new cycle keeps the wallet cooldown
        vm.prank(victim);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim(); // second claim within the same second
        _warp(1 days);
        vm.prank(victim);
        pool.claim();
    }

    /// Reinvest of a backlog restores referral rights of an exhausted position without fresh money
    /// (the body is still in it; v3.2 reinvest pays its 10% fee).
    function test_I_ReinvestRestoresReferralRights() public {
        vm.prank(lp);
        pool.deposit(1_000_000e18, address(0));
        vm.prank(ref);
        pool.deposit(1_000e18, address(0));
        _warp(120 days);
        pool.poke(ref);
        assertFalse(pool.isQualifiedReferrer(ref));
        vm.prank(ref);
        pool.reinvest(); // epoch 2 (90% caps): 900 of backlog -> principal 810, cap 729
        assertEq(pool.getPosition(ref).principal, 810e18);
        assertTrue(pool.isQualifiedReferrer(ref));
        vm.prank(victim);
        pool.deposit(10_000e18, ref);
        assertEq(pool.referralBalance(ref), 600e18);
    }

    // ─────────── Exit window 7 days: 80% cash cap and self-chain bound still hold ───────────

    /// Best 7-day strategy (reinvest daily then exit on day 7) with a 5-wallet Commander chain:
    /// cash back stays < 95.5% of the deposit (v3.1: 94.4%; v3.2 adds up to 5% referral on each
    /// reinvest); without the chain it stays <= 80%.
    function test_ExitWindow7_BestStrategyStillBelowBody() public {
        address[5] memory chain;
        for (uint256 i; i < 5; ++i) {
            chain[i] = address(uint160(0xC000 + i));
            coin.mint(chain[i], 2_000e18);
            vm.prank(chain[i]);
            coin.approve(address(pool), type(uint256).max);
            vm.prank(chain[i]);
            pool.deposit(50e18, i == 0 ? address(0) : chain[i - 1]);
            vm.prank(chain[i]);
            pool.buyPass(i == 4 ? 3 : 1);
        }
        vm.prank(lp);
        pool.deposit(2_000_000e18, address(0)); // exit budget room
        uint256 F = 10_000e18;
        uint256 r0 = pool.pendingReferrals();
        uint256 b0 = coin.balanceOf(whale);
        vm.prank(whale);
        pool.deposit(F, chain[4]);
        uint256 rebate = pool.pendingReferrals() - r0;
        for (uint256 d; d < 7; ++d) {
            _warp(1 days);
            vm.prank(whale);
            try pool.reinvest() {} catch {}
        }
        uint256 reinvested = pool.getPosition(whale).reinvested;
        uint256 rebateAll = pool.pendingReferrals() - r0;
        vm.prank(whale);
        pool.exit();
        uint256 cash = coin.balanceOf(whale) + F - b0; // = cash received
        assertLe(cash, F * 8000 / 10_000);
        assertEq(rebate, F * 1600 / 10_000);
        assertApproxEqAbs(rebateAll - rebate, reinvested * 500 / 10_000, 10); // 5% of each reinvest
        assertLt(cash + rebateAll * 9 / 10, F * 9550 / 10_000);
        assertLt(cash + rebateAll * 9 / 10, F);
    }
}
