// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Regression tests for the independent v2 review (H-1, M-1, L-1, L-4). Each one failed on the
/// contract before the fix and passes after it.
contract ReviewRegressionTest is Test {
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
        pool = new JetFiPool(address(coin), team, 25e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[4] memory users = [alice, bob, carol, dave];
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

    /// H-1: a top-up into a nearly exhausted (not yet flagged) position must not let the used-up
    ///      principal fill the new tranche's cap, and must not keep it in the rate denominator.
    function test_H1_NearCapTopUpDoesNotTurboTheNewTranche() public {
        vm.prank(alice);
        pool.deposit(100_000e18, address(0));
        vm.prank(dave);
        pool.deposit(100_000e18, address(0));
        _warp(59 days + 22 hours); // 149.79k of alice's 150k earned, not flagged yet
        uint256 activeBefore = pool.totalActivePrincipal();
        uint256 left = pool.maxPayout(alice) - pool.pendingEarnings(alice);
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.prank(carol);
        pool.deposit(1_000e18, address(0));
        // alice keeps only 100k x left / 150k of the old principal (~139), plus the new 1,000
        uint256 kept = 100_000e18 * left / 150_000e18;
        assertEq(pool.totalActivePrincipal(), activeBefore - 100_000e18 + kept + 2_000e18);

        uint256 aliceBase = pool.pendingEarnings(alice);
        _warp(1 days);
        uint256 aliceGain = pool.pendingEarnings(alice) - aliceBase;
        uint256 carolGain = pool.pendingEarnings(carol);
        assertEq(carolGain, 25e18);
        assertLt(aliceGain, carolGain * 12 / 10); // was > 1,500 (the whole new cap in a day)
    }

    /// H-1: topping up a little every day must not keep an exhausted whale earning on its old body.
    function test_H1_NearCapPerpetualTopUpsEarnLikeFreshMoney() public {
        vm.prank(bob);
        pool.deposit(2_000_000e18, address(0)); // epoch 2, caps 90%
        vm.prank(alice);
        pool.deposit(100_000e18, address(0));
        for (uint256 d; d < 35; ++d) {
            _warp(1 days);
            vm.prank(alice);
            pool.claim(); // 87.5k of 90k
        }
        uint256 deposited;
        uint256 claimedNet;
        for (uint256 d; d < 20; ++d) {
            vm.prank(alice);
            pool.deposit(1_500e18, address(0));
            deposited += 1_500e18;
            _warp(1 days);
            uint256 b = coin.balanceOf(alice);
            vm.prank(alice);
            pool.claim();
            claimedNet += coin.balanceOf(alice) - b;
        }
        // Fresh money at 2.5%/day: ~7.9k gross over these 20 days, plus the old 2.5k remainder.
        assertLt(claimedNet, deposited / 2); // was > 1.5x deposited
    }

    /// M-1: Express is priced on the cycle's fresh deposits, not on a principal that a dust
    ///      top-up reset. (v3.2: the double reinvest perk is gone.)
    function test_M1_PerksPricedOnFreshDepositsNotResetPrincipal() public {
        vm.prank(alice);
        pool.deposit(100_000e18, address(0));
        vm.prank(bob);
        pool.deposit(100_000e18, address(0));
        _warp(101 days); // alice capped with a big unclaimed backlog
        pool.poke(alice);
        vm.prank(alice);
        pool.deposit(25e18, address(0)); // principal reset to 25
        uint256 bal = coin.balanceOf(alice);
        vm.prank(alice);
        pool.buyExpress();
        assertEq(bal - coin.balanceOf(alice), 100_025e18 * 200 / 10_000); // was 0.5
    }

    /// L-1: a deposit that crosses an epoch threshold and exits must not lower caps for everyone.
    function test_L1_EpochFollowsNetDepositsAfterExit() public {
        vm.prank(bob);
        pool.deposit(240_000e18, address(0));
        vm.prank(alice);
        pool.deposit(10_000e18, address(0));
        assertEq(pool.epoch(), 1);
        _warp(1 days);
        vm.prank(alice);
        pool.exit();
        assertLt(pool.lifetimeDeposits(), 250_000e18);
        assertEq(pool.epoch(), 0); // back to epoch 0
        vm.prank(carol);
        pool.deposit(1_000e18, address(0));
        assertEq(pool.maxPayout(carol), 1_500e18); // was 1,200
    }

    /// L-4: a dust top-up on an exhausted position must not restore referral rewards.
    function test_L4_DustTopUpOnCappedPositionDoesNotRestoreReferralRights() public {
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        _warp(500 days);
        pool.poke(alice);
        vm.prank(alice);
        pool.deposit(25e18, address(0)); // earning principal 25 < minRefDeposit 50
        assertFalse(pool.isQualifiedReferrer(alice));
        vm.prank(bob);
        pool.deposit(10_000e18, alice);
        assertEq(pool.referralBalance(alice), 0);
        // v3.2: a second dust top-up keeps the first one whole (the old backlog is not counted
        // against it again; v3.1 trimmed it), so 25 + 25 = 50 of earning principal qualifies.
        vm.prank(alice);
        pool.deposit(25e18, address(0));
        assertEq(pool.getPosition(alice).principal, 50e18);
        assertTrue(pool.isQualifiedReferrer(alice));
    }

    /// L-3: Express is per wallet and survives a new cycle.
    function test_L3_ExpressSurvivesNewCycle() public {
        vm.prank(bob);
        pool.deposit(200_000e18, address(0)); // liquidity, still epoch 0
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.startPrank(alice);
        for (uint256 i; i < 4; ++i) pool.buyExpress(); // 120 days of express
        vm.stopPrank();
        uint256 until = pool.expressUntil(alice);
        _warp(100 days); // the whole 1,500 cap accrued
        vm.prank(alice);
        pool.claim(); // one claim (<= 10% of free) takes the whole ROI
        vm.prank(alice);
        pool.withdrawPrincipal(); // v3: the body fits 5% of free in one call: completes the cycle
        assertEq(pool.maxPayout(alice), 0);
        vm.prank(alice);
        pool.deposit(1_000e18, address(0)); // new cycle
        assertEq(pool.expressUntil(alice), until); // express kept
        _warp(1 days);
        vm.prank(alice);
        pool.claim();
        _warp(12 hours);
        vm.prank(alice);
        pool.claim(); // 12h cadence still active in the new cycle
    }

    /// I-1 (v3.2): reinvest raises maxPayout but the reinvested earnings are consumed, not paid:
    ///      gross cash claims of a completed cycle equal cashPayoutCap (= baseCap - reinvested) and,
    ///      with the reinvests, the whole ROI cap. The cycle completes once the ROI is fully claimed
    ///      and the body withdrawn; the reinvested tranches are not body.
    function test_I1_CashClaimsEqualCashPayoutCapWithReinvest() public {
        vm.prank(bob);
        pool.deposit(200_000e18, address(0)); // liquidity, still epoch 0
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        assertEq(pool.cashPayoutCap(alice), 1_500e18);
        uint256 gross;
        uint256 reinvested;
        uint256 cashCap;
        uint256 roiCap;
        for (uint256 i; i < 400 && pool.maxPayout(alice) != 0; ++i) {
            _warp(1 days);
            if (i < 10) {
                vm.recordLogs();
                vm.prank(alice);
                pool.reinvest();
                reinvested += _lastAmount(JetFiPool.Reinvested.selector);
                continue;
            }
            vm.recordLogs();
            vm.prank(alice);
            try pool.claim() {
                gross += _lastAmount(JetFiPool.Claimed.selector);
            } catch {
                (cashCap, roiCap) = (pool.cashPayoutCap(alice), pool.maxPayout(alice));
                vm.prank(alice);
                pool.withdrawPrincipal(); // ROI exhausted (NoEarnings): the body closes the cycle
            }
        }
        assertEq(pool.maxPayout(alice), 0); // completed
        assertEq(pool.getPosition(alice).principalWithdrawn, 1_000e18); // the body left separately
        assertGt(reinvested, 250e18);           // ten daily reinvests...
        assertGt(roiCap, 1_500e18 + reinvested); // ...each with its own 150% cap (net 90%)
        assertEq(gross, cashCap);                // cash claims total exactly cashPayoutCap
        assertEq(gross + reinvested, roiCap);    // and with the reinvests the whole ROI cap
    }

    /// First data word of the last log with this topic (amount / gross).
    function _lastAmount(bytes32 topic) internal returns (uint256 v) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) v = abi.decode(logs[i].data, (uint256));
        }
    }
}
