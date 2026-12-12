// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// v2.2 freeze: getPosition, pokeMany, indexer events, referralBps(level 0), named constants,
/// per-wallet claim cooldown.
contract V22Test is Test {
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
        t = block.timestamp;
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    /// getPosition returns exactly what the 20-field `positions` getter returns (v3.2 layout).
    function test_GetPositionMatchesGetter() public {
        vm.prank(lp);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, lp);
        _warp(2 days);
        vm.prank(alice);
        pool.claim();
        vm.prank(alice);
        pool.buyAfterburner();
        _warp(1 days);
        vm.prank(alice);
        pool.reinvest();

        JetFiPool.Position memory p = pool.getPosition(alice);
        // Raw call: the 20 static fields of the getter tuple have exactly the ABI layout of the
        // struct, and the test tree compiles without the getter (script/coverage.sh hides it).
        (bool ok, bytes memory raw) = address(pool).staticcall(abi.encodeWithSignature("positions(address)", alice));
        if (!ok) {
            vm.skip(true); // coverage build: the getter is internal there
            return;
        }
        assertEq(raw.length, 20 * 32);
        assertEq(keccak256(raw), keccak256(abi.encode(p)));
        assertGt(p.claimed, 0);
        assertGt(p.afterburnerAt, 0);
        assertGt(p.reinvested, 0);
        assertGt(p.unlockAt, 0);
        assertEq(p.lockedBody, 1_000e18);
        assertGt(p.capLeft, 0);

        JetFiPool.Position memory none = pool.getPosition(bob);
        assertFalse(none.active);
        assertEq(none.principal, 0);
    }

    function _earning(address u) internal view returns (uint256) {
        JetFiPool.Position memory p = pool.getPosition(u);
        return p.active && !p.capped ? p.principal : 0;
    }

    /// Level 0 used to fall through to the L5 rate for a ranked user.
    function test_ReferralBpsLevelZeroIsZero() public {
        vm.prank(alice);
        pool.buyPass(3); // commander: ranked, L1 10%
        assertTrue(pool.rankUnlocked(alice));
        assertEq(pool.referralBps(alice, 0), 0);
        assertEq(pool.referralBps(alice, 1), 1000);
        assertEq(pool.referralBps(alice, 2), 300);
        assertEq(pool.referralBps(alice, 3), 150);
        assertEq(pool.referralBps(alice, 4), 100);
        assertEq(pool.referralBps(alice, 5), 50);
        assertEq(pool.referralBps(alice, 6), 0);
        assertEq(pool.referralBps(alice, type(uint256).max), 0);
        assertEq(pool.referralBps(bob, 0), 0);
        assertEq(pool.referralBps(bob, 3), 0); // no rank, no pass
    }

    /// Named constants keep their values. v3: ROI caps 150/120/90% (body outside the cap), full
    /// rate down to 50% coverage, 30-day body lock.
    function test_NamedConstants() public view {
        assertEq(pool.EPOCH0_CAP_BPS(), 15_000);
        assertEq(pool.EPOCH1_CAP_BPS(), 12_000);
        assertEq(pool.EPOCH2_CAP_BPS(), 9_000);
        assertEq(pool.capBps(0), 15_000);
        assertEq(pool.capBps(1), 12_000);
        assertEq(pool.capBps(2), 9_000);
        assertEq(pool.capBps(255), 9_000);
        assertEq(pool.FULL_RATE_COVERAGE_BPS(), 5_000);
        assertEq(pool.PRINCIPAL_LOCK(), 30 days);
        assertEq(pool.REF_WITHDRAW_TAX_BPS(), 1000);
        assertEq(pool.REF_WITHDRAW_TEAM_BPS(), 500);
    }

    /// _complete never subtracts from totalActivePrincipal. v3 (converted from
    /// test_CompleteIsAlwaysCapped): a cycle completes only after the whole body was withdrawn, and
    /// queueing the last of it already took the principal out of the denominator. v3.2: queueing the
    /// whole body shrinks principal and remaining cap to 0, so such a position is flagged capped
    /// even if withdrawn before its ROI cap was reached.
    function test_CompleteNeverTouchesDenominator() public {
        vm.prank(lp);
        pool.deposit(10_000e18, address(0));
        vm.prank(alice);
        pool.deposit(100e18, address(0)); // cap 150, far below 5% of free
        vm.prank(bob);
        pool.deposit(100e18, address(0));
        for (uint256 d; d < 30; ++d) {
            _warp(1 days);
            vm.prank(bob); // bob claims daily, never poked
            try pool.claim() {} catch {}
            assertEq(pool.totalActivePrincipal(), _earning(lp) + _earning(alice) + _earning(bob));
        }
        _warp(12 hours);
        vm.prank(bob);
        pool.withdrawPrincipal(); // lock over, well before bob's ROI cap: the whole body, earning stops
        JetFiPool.Position memory pb = pool.getPosition(bob);
        assertTrue(pb.active);
        assertEq(pb.principal, 0);
        assertTrue(pb.capped); // v3.2: nothing left to earn
        assertEq(pb.baseCap, pb.paid + pb.accrued);
        assertEq(pool.principalOf(bob), 0);
        uint256 bobLeft = pb.accrued; // half a day of earnings, still claimable
        assertGt(bobLeft, 0);
        assertEq(pool.totalActivePrincipal(), _earning(lp) + _earning(alice));

        _warp(200 days); // alice: not settled since the deposit
        assertTrue(pool.getPosition(alice).active);
        assertFalse(pool.getPosition(alice).capped);
        vm.prank(alice);
        pool.withdrawPrincipal(); // its own _settle flags it capped; the 150 ROI stays accrued
        assertTrue(pool.getPosition(alice).active);
        assertTrue(pool.getPosition(alice).capped);
        assertEq(pool.totalActivePrincipal(), _earning(lp));
        vm.prank(alice);
        pool.claim(); // empties accrued with the body out: completes
        assertFalse(pool.getPosition(alice).active);
        assertEq(pool.totalActivePrincipal(), _earning(lp));

        assertEq(pool.pendingEarnings(bob), bobLeft); // nothing accrued since the withdrawal
        vm.prank(bob);
        pool.claim(); // completes (before its original ROI cap)
        assertFalse(pool.getPosition(bob).active);
        assertEq(pool.totalActivePrincipal(), _earning(lp));
    }

    // ───────────────────────────── events ─────────────────────────────

    function test_Event_RateUpdatedInConstructor() public {
        vm.expectEmit(false, false, false, true);
        emit JetFiPool.RateUpdated(250);
        new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
    }

    function _count(Vm.Log[] memory logs, bytes32 sig) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) if (logs[i].topics[0] == sig) n++;
    }

    function test_Event_CycleOpenedOnlyForNewCycles() public {
        vm.prank(lp);
        pool.deposit(100_000e18, address(0));
        vm.prank(bob);
        pool.deposit(100e18, address(0));
        vm.expectEmit(true, false, false, true);
        emit JetFiPool.CycleOpened(alice, 1_000e18, 0);
        vm.prank(alice);
        pool.deposit(1_000e18, bob);

        vm.recordLogs();
        vm.prank(alice);
        pool.deposit(500e18, address(0)); // top-up: same cycle
        assertEq(_count(vm.getRecordedLogs(), JetFiPool.CycleOpened.selector), 0);

        vm.prank(alice);
        pool.exit();
        vm.expectEmit(true, false, false, true);
        emit JetFiPool.CycleOpened(alice, 2e18, 0);
        vm.prank(alice);
        pool.deposit(2e18, address(0)); // new cycle after exit

        // referral reinvest opens a cycle too
        vm.prank(bob);
        pool.exit();
        uint256 refBal = pool.referralBalance(bob);
        assertEq(refBal, 90.12e18); // 6% of 1,000 + 500 + 2 (the upline is permanent)
        vm.expectEmit(true, false, false, true);
        emit JetFiPool.CycleOpened(bob, refBal, 0);
        vm.prank(bob);
        pool.reinvestReferral();
    }

    function test_Event_CappedAndUncapped() public {
        vm.prank(lp);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(100e18, address(0));

        _warp(200 days);
        vm.expectEmit(true, false, false, false);
        emit JetFiPool.PositionCapped(alice);
        pool.poke(alice);
        assertTrue(pool.getPosition(alice).capped);

        vm.recordLogs();
        pool.poke(alice); // already capped: no second event
        assertEq(_count(vm.getRecordedLogs(), JetFiPool.PositionCapped.selector), 0);

        // reinvest un-caps (a new tranche with its own cap), the next settlement caps again
        vm.expectEmit(true, false, false, false);
        emit JetFiPool.PositionUncapped(alice);
        vm.prank(alice);
        pool.reinvest();
        assertFalse(pool.getPosition(alice).capped);
        assertEq(pool.getPosition(alice).principal, 135e18);
        _warp(60 days); // the new 135 of principal earns its 202.5 of cap (135 x 2.5% x 60)
        vm.expectEmit(true, false, false, false);
        emit JetFiPool.PositionCapped(alice);
        pool.poke(alice);

        // a top-up un-caps without a new cycle
        vm.recordLogs();
        vm.prank(alice);
        pool.deposit(10e18, address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, JetFiPool.PositionUncapped.selector), 1);
        assertEq(_count(logs, JetFiPool.CycleOpened.selector), 0);
        assertEq(pool.getPosition(alice).principal, 10e18);
    }

    function test_Event_RateUpdatedOnlyOnChange() public {
        address[3] memory us = [lp, alice, bob];
        vm.recordLogs();
        for (uint256 i; i < 3; ++i) {
            vm.prank(us[i]);
            pool.deposit(100_000e18, address(0)); // coverage 95%: still the base rate
        }
        assertEq(_count(vm.getRecordedLogs(), JetFiPool.RateUpdated.selector), 0);
        assertEq(pool.cachedDailyRateBps(), 250);

        // three wallets claim 5% of free liquidity every day: coverage falls below 50%
        for (uint256 d; d < 120; ++d) {
            if (d % 3 == 0) _warp(1 days);
            vm.recordLogs();
            vm.prank(us[d % 3]);
            try pool.claim() {} catch {}
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 n = _count(logs, JetFiPool.RateUpdated.selector);
            assertLe(n, 1);
            if (n == 1) {
                for (uint256 i; i < logs.length; ++i) {
                    if (logs[i].topics[0] == JetFiPool.RateUpdated.selector) {
                        assertEq(abi.decode(logs[i].data, (uint256)), pool.cachedDailyRateBps());
                    }
                }
            }
        }
        assertLt(pool.cachedDailyRateBps(), 250); // the rate did move
    }

    /// Indexer model: replay only the logs of random actions and rebuild active / capped / rate.
    /// Must equal the contract state after every action.
    struct Derived { bool active; bool capped; }
    mapping(address => Derived) internal derived;
    uint256 internal derivedRate = 250;

    function _apply(Vm.Log[] memory logs) internal {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pool)) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == JetFiPool.RateUpdated.selector) {
                derivedRate = abi.decode(logs[i].data, (uint256));
                continue;
            }
            if (logs[i].topics.length < 2) continue;
            address u = address(uint160(uint256(logs[i].topics[1])));
            if (sig == JetFiPool.CycleOpened.selector) derived[u] = Derived(true, false);
            else if (sig == JetFiPool.PositionCapped.selector) derived[u].capped = true;
            else if (sig == JetFiPool.PositionUncapped.selector) derived[u].capped = false;
            else if (sig == JetFiPool.PositionCompleted.selector) derived[u].active = false;
            else if (sig == JetFiPool.Exited.selector) derived[u] = Derived(false, false);
        }
    }

    function testFuzz_EventsRebuildState(uint256 seed) public {
        address[4] memory us = [alice, bob, lp, makeAddr("dan")];
        coin.mint(us[3], 100_000_000e18);
        vm.prank(us[3]);
        coin.approve(address(pool), type(uint256).max);
        for (uint256 step; step < 60; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            address u = us[seed % 4];
            uint256 action = (seed >> 8) % 10;
            uint256 amt = 1e18 + ((seed >> 16) % 20_000e18);
            vm.recordLogs();
            vm.startPrank(u);
            if (action == 0) try pool.deposit(amt, address(0)) {} catch {}
            else if (action == 1) try pool.claim() {} catch {}
            else if (action == 2) try pool.reinvest() {} catch {}
            else if (action == 3) try pool.exit() {} catch {}
            else if (action == 4) try pool.buyAfterburner() {} catch {}
            else if (action == 5) try pool.buyExpress() {} catch {} // v3.2: was double reinvest
            else if (action == 6) try pool.poke(us[(seed >> 32) % 4]) {} catch {}
            else if (action == 7) try pool.reinvestReferral() {} catch {}
            else if (action == 8) try pool.withdrawPrincipal() {} catch {} // v3: completes cycles
            else _warp(1 + (seed >> 40) % 20 days);
            vm.stopPrank();
            _apply(vm.getRecordedLogs());
            for (uint256 i; i < 4; ++i) {
                JetFiPool.Position memory p = pool.getPosition(us[i]);
                assertEq(derived[us[i]].active, p.active, "active");
                if (p.active) assertEq(derived[us[i]].capped, p.capped, "capped");
            }
            assertEq(derivedRate, pool.cachedDailyRateBps(), "rate");
        }
    }

    // ───────────────────────────── pokeMany ─────────────────────────────

    function test_PokeManyCapsOnlyCappedAndSkipsTheRest() public {
        address dan = makeAddr("dan");
        vm.prank(lp);
        pool.deposit(1_000_000e18, address(0));
        vm.prank(alice);
        pool.deposit(100e18, address(0));
        vm.prank(bob);
        pool.deposit(100e18, address(0));
        _warp(150 days); // alice and bob reached 150% at <= 2.5%/day; lp (1M, 150%) too
        vm.prank(bob);
        pool.deposit(1_000e18, address(0)); // bob: settled and uncapped, earning again
        JetFiPool.Position memory bobBefore = pool.getPosition(bob);
        assertFalse(bobBefore.capped);

        address[] memory list = new address[](5);
        (list[0], list[1], list[2], list[3], list[4]) = (alice, bob, dan, alice, lp);
        uint256 got = pool.pokeMany(list);
        assertEq(got, 2); // alice and lp; bob still earning, dan inactive, alice twice
        assertTrue(pool.getPosition(alice).capped);
        assertTrue(pool.getPosition(lp).capped);
        assertEq(keccak256(abi.encode(pool.getPosition(bob))), keccak256(abi.encode(bobBefore))); // untouched
        assertEq(pool.totalActivePrincipal(), bobBefore.principal);
        assertEq(pool.cachedDailyRateBps(), pool.dailyRateBps());

        // second run: nothing to do, no events except none
        vm.recordLogs();
        assertEq(pool.pokeMany(list), 0);
        assertEq(_count(vm.getRecordedLogs(), JetFiPool.PositionCapped.selector), 0);
    }

    function test_PokeManyMatchesPoke() public {
        vm.prank(lp);
        pool.deposit(100_000e18, address(0));
        vm.prank(alice);
        pool.deposit(100e18, address(0));
        _warp(200 days);
        uint256 snap = vm.snapshotState();
        pool.poke(alice);
        bytes32 viaPoke = keccak256(abi.encode(pool.getPosition(alice), pool.totalActivePrincipal(),
            pool.cachedDailyRateBps(), pool.rewardIndex()));
        vm.revertToState(snap);
        address[] memory list = new address[](1);
        list[0] = alice;
        assertEq(pool.pokeMany(list), 1);
        assertEq(keccak256(abi.encode(pool.getPosition(alice), pool.totalActivePrincipal(),
            pool.cachedDailyRateBps(), pool.rewardIndex())), viaPoke);
    }

    function test_PokeManyBounds() public {
        address[] memory list = new address[](101);
        vm.expectRevert(JetFiPool.BatchTooLarge.selector);
        pool.pokeMany(list);
        list = new address[](100); // zero addresses: inactive, skipped
        assertEq(pool.pokeMany(list), 0);
        assertEq(pool.pokeMany(new address[](0)), 0);
        assertEq(pool.MAX_POKE_BATCH(), 100);
    }

    function test_PokeManyGasFullBatch() public {
        vm.prank(lp);
        pool.deposit(1_000_000e18, address(0));
        address[] memory list = new address[](100);
        for (uint256 i; i < 100; ++i) {
            list[i] = address(uint160(0x1000 + i));
            coin.mint(list[i], 10e18);
            vm.startPrank(list[i]);
            coin.approve(address(pool), type(uint256).max);
            pool.deposit(1e18, address(0));
            vm.stopPrank();
        }
        _warp(200 days);
        uint256 g = gasleft();
        assertEq(pool.pokeMany(list), 100);
        g -= gasleft();
        console2.log("pokeMany 100 capped, gas (warm-ish, in-test)", g);
        assertLt(g, 8_000_000); // ~64k per newly capped position (accrued 0 -> x is a fresh SSTORE)
    }

    // ───────────────────────────── packed hot slot ─────────────────────────────

    /// rewardIndex / lastCheckpoint / cachedDailyRateBps / epoch live in one slot with the lock:
    /// the views read them back exactly, and the index after 100 years at the max rate is far
    /// below 2^160.
    function test_PackedSlotViewsAndRange() public {
        uint256 slot13 = uint256(vm.load(address(pool), bytes32(uint256(13))));
        assertEq(slot13 >> 248, 1, "_locked");
        assertEq(uint64(slot13 >> 160), pool.lastCheckpoint());
        assertEq(uint16(slot13 >> 224), 250);
        vm.prank(lp);
        pool.deposit(300_000e18, address(0)); // epoch 1
        _warp(100 * 365 days); // index at 2.5%/day for 100 years
        pool.poke(lp);
        slot13 = uint256(vm.load(address(pool), bytes32(uint256(13))));
        assertEq(uint160(slot13), pool.rewardIndex());
        assertEq(uint64(slot13 >> 160), pool.lastCheckpoint());
        assertEq(pool.lastCheckpoint(), t);
        assertEq(uint16(slot13 >> 224), pool.cachedDailyRateBps());
        assertEq(uint8(slot13 >> 240), pool.epoch());
        assertEq(pool.epoch(), 1);
        assertEq(slot13 >> 248, 1, "_locked");
        assertEq(pool.rewardIndex(), uint256(250) * 100 * 365 * 1e27 / 10_000);
        assertLt(pool.rewardIndex(), uint256(type(uint160).max) / 1e15);
    }

    // ─────────── Per-wallet claim cooldown ───────────

    /// Exit + re-deposit in the same block does not reopen the claim: the cooldown is on the wallet.
    function test_ClaimCooldownSurvivesExitAndRedeposit() public {
        vm.prank(lp);
        pool.deposit(1_000_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        _warp(2 days);
        vm.prank(alice);
        pool.claim();
        vm.prank(alice);
        pool.exit();
        vm.prank(alice);
        pool.deposit(10_000e18, address(0));
        _warp(1 hours);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        _warp(1 days - 1 hours - 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        _warp(1);
        vm.prank(alice);
        pool.claim();
        assertEq(pool.lastClaimAt(alice), t);
    }

    /// Express shortens the same per-wallet cooldown (12 h when it covers the whole base).
    function test_ExpressCooldownUsesWalletClock() public {
        vm.prank(lp);
        pool.deposit(1_000_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.prank(alice);
        pool.buyExpress();
        _warp(1 days);
        vm.prank(alice);
        pool.claim();
        _warp(12 hours - 1);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        _warp(1);
        vm.prank(alice);
        pool.claim();
        assertEq(pool.lastClaimAt(alice), t);
        assertEq(pool.lastClaimAt(bob), 0);
    }
}
