// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Independent review of the v2.2 changes (F1, F2 fixed; the rest checked safe).
contract IndepReviewTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal lp = makeAddr("lp");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal inviter = makeAddr("inviter");
    address internal victim = makeAddr("victim");
    address internal attacker = makeAddr("attacker");
    address internal team = makeAddr("team");
    uint256 internal t;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[6] memory users = [lp, alice, bob, inviter, victim, attacker];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 1e40);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = block.timestamp;
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    // ───────────────────────── F1: gift + deposit front-run ─────────────────────────

    /// LOW, fixed. The victim sends deposit(amount, inviter). A front-runner gifts the victim a Pilot
    /// pass and deposits minDeposit with the victim as upline, which locks the victim with no upline.
    /// The victim's deposit naming `inviter` now reverts with UplineAlreadyFixed instead of silently
    /// dropping `inviter`, so the victim sees it. Residual (accepted): the upline stays empty; the
    /// victim can deposit with address(0) (what the UI sends for a locked account). Naming the
    /// upline that is already fixed is still accepted. Cost to the attacker: pilotPrice + minDeposit.
    function test_F1_GiftFrontrunNowRevertsInsteadOfSilentDrop() public {
        vm.prank(inviter);
        pool.deposit(100e18, address(0));

        vm.startPrank(attacker);
        pool.buyPassFor(victim, 1);
        pool.deposit(1e18, victim);
        vm.stopPrank();

        // the victim's pending tx naming another upline now reverts visibly
        vm.prank(victim);
        vm.expectRevert(JetFiPool.UplineAlreadyFixed.selector);
        pool.deposit(10_000e18, inviter);
        // with no upline (what the UI sends for a locked account) it goes through
        vm.prank(victim);
        pool.deposit(10_000e18, address(0));
        assertEq(pool.referrer(victim), address(0));
        // repeating the already fixed upline is accepted
        vm.prank(alice);
        pool.deposit(100e18, inviter);
        vm.prank(alice);
        pool.deposit(100e18, inviter);
        assertEq(pool.referrer(alice), inviter);
    }

    // ─────────────── F2: pass gifted to the pool itself (or any sink address) ───────────────

    /// LOW, fixed. A pass gifted to the pool would make it a valid upline (canBeUpline), and every
    /// deposit naming it would reserve the L1 credit in referralBalance[pool] forever (the pool can
    /// never withdraw or reinvest it), shrinking freeBalance and the rate. buyPassFor now reverts
    /// with BadPassRecipient for the pool and the token contract, so neither can become an upline.
    /// Other sinks (0xdead, feeRecipient-like addresses) cannot be detected on-chain: accepted, the
    /// gifter pays the pass price and only the deposits that name such an upline reserve credits.
    function test_F2_PassToPoolOrTokenReverts() public {
        address tok = address(pool.token());
        vm.startPrank(attacker);
        vm.expectRevert(JetFiPool.BadPassRecipient.selector);
        pool.buyPassFor(address(pool), 1);
        vm.expectRevert(JetFiPool.BadPassRecipient.selector);
        pool.buyPassFor(tok, 1);
        vm.stopPrank();
        assertFalse(pool.canBeUpline(address(pool)));
    }

    // ───────────────────────── Storage packing ─────────────────────────

    /// SAFE. uint160 index: at the max 2.5%/day the index needs > 1e20 years to overflow; a whale
    /// deposit of 1e12 USDT (1e30 wei) over 1000 years of checkpoints keeps the exact uint256 math.
    function test_Safe_IndexHorizonAndHugeDeposit() public {
        uint256 perDay = uint256(250) * 1e27 / 10_000;
        assertGt(uint256(type(uint160).max) / perDay / 365, 1e20);

        vm.prank(lp);
        pool.deposit(1e30, address(0));
        uint256 expected;
        for (uint256 i; i < 10; ++i) {
            _warp(100 * 365 days);
            uint256 rate = pool.cachedDailyRateBps();
            expected += rate * (100 * 365 days) * 1e27 / (10_000 * 1 days);
            pool.poke(lp);
            assertEq(pool.rewardIndex(), expected);
            assertLe(pool.cachedDailyRateBps(), 250);
        }
        JetFiPool.Position memory p = pool.getPosition(lp);
        assertEq(p.paid + p.accrued, p.baseCap); // capped exactly, no wrap
        assertTrue(p.capped);
        assertEq(pool.totalActivePrincipal(), 0);
    }

    // ───────────────────────── Cooldown ─────────────────────────

    /// SAFE. After a claim no path reopens a claim before 24h: reinvest, afterburner, poke, pokeMany,
    /// reinvestReferral, top-up, exit + re-deposit.
    function test_Safe_CooldownNotBypassed() public {
        vm.prank(lp);
        pool.deposit(1_000_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.prank(bob);
        pool.deposit(1_000e18, alice); // alice gets referral balance
        _warp(2 days);
        vm.prank(alice);
        pool.claim();
        uint256 claimedAt = t;

        _warp(1 hours);
        vm.startPrank(alice);
        pool.reinvest();
        pool.reinvestReferral();
        pool.deposit(5e18, address(0));
        address[] memory us = new address[](1);
        us[0] = alice;
        pool.pokeMany(us);
        pool.poke(alice);
        _warp(1 hours); // something accrued, so the revert is the cooldown and not NoEarnings
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        pool.exit();
        pool.deposit(1_000e18, address(0));
        _warp(1 hours);
        pool.buyAfterburner();
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(claimedAt + 1 days - 1);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        vm.warp(claimedAt + 1 days);
        pool.claim();
        vm.stopPrank();
    }

    /// SAFE. Completion -> immediate new cycle via reinvestReferral: still the wallet clock.
    /// v3: the completing claim is the one that empties accrued after the body was withdrawn.
    function test_Safe_CooldownAcrossCompletion() public {
        vm.prank(lp);
        pool.deposit(10_000_000e18, address(0));
        vm.prank(alice);
        pool.deposit(100e18, address(0));
        vm.prank(bob);
        pool.deposit(1_000e18, alice);
        for (uint256 i; i < 30; ++i) {
            _warp(1 days);
            if (i == 29) {
                vm.prank(alice);
                pool.withdrawPrincipal(); // lock over: the body out, today's earnings stay accrued
            }
            vm.prank(alice);
            pool.claim(); // the last one completes the cycle
        }
        assertFalse(pool.getPosition(alice).active, "completed");
        vm.prank(alice);
        pool.reinvestReferral(); // new cycle in the same block
        _warp(23 hours);
        vm.prank(alice);
        vm.expectRevert(JetFiPool.ClaimCooldown.selector);
        pool.claim();
        _warp(1 hours);
        vm.prank(alice);
        pool.claim();
    }

    // ───────────────────────── pokeMany ─────────────────────────

    /// SAFE. Junk input (zero, pool, token, never-used, duplicates, earning, already capped) never
    /// reverts, and only positions that reached the cap change.
    function test_Safe_PokeManyJunkInput() public {
        vm.prank(lp);
        pool.deposit(10_000e18, address(0));
        vm.prank(alice);
        pool.deposit(10_000e18, address(0));
        _warp(150 days); // both reach the cap (150% at <= 2.5%/day)
        vm.prank(bob);
        pool.deposit(1_000e18, address(0)); // bob: fresh, earning
        pool.poke(lp); // lp capped already

        address[] memory us = new address[](8);
        us[0] = address(0); us[1] = address(pool); us[2] = address(coin); us[3] = makeAddr("never");
        us[4] = alice; us[5] = alice; us[6] = lp; us[7] = bob;
        bytes32 bobBefore = keccak256(abi.encode(pool.getPosition(bob)));
        bytes32 lpBefore = keccak256(abi.encode(pool.getPosition(lp)));
        uint256 n = pool.pokeMany(us);
        assertEq(n, 1);
        assertTrue(pool.getPosition(alice).capped);
        assertEq(keccak256(abi.encode(pool.getPosition(bob))), bobBefore);
        assertEq(keccak256(abi.encode(pool.getPosition(lp))), lpBefore);
        assertEq(pool.totalActivePrincipal(), 1_000e18);
    }

    // ───────────────────────── _complete branch ─────────────────────────

    /// SAFE. Random sequences: whenever a cycle completes, totalActivePrincipal equals the sum of
    /// earning principals, so _complete needs no subtraction branch. v3 (was "CompleteAlwaysCapped"):
    /// cycles complete only via withdrawPrincipal or a claim after it, and the first withdrawal
    /// already took the principal out of the denominator, capped or not.
    uint256 internal completions;

    function _assertDenominatorExact(address[2] memory us) internal view {
        uint256 sum;
        for (uint256 k; k < 2; ++k) {
            JetFiPool.Position memory q = pool.getPosition(us[k]);
            if (q.active && !q.capped) sum += q.principal; // 0 once the whole body is queued
        }
        JetFiPool.Position memory l = pool.getPosition(lp);
        if (l.active && !l.capped) sum += l.principal;
        assertEq(sum, pool.totalActivePrincipal());
    }

    function testFuzz_Safe_CompleteKeepsDenominatorExact(uint256 seed) public {
        vm.prank(lp);
        pool.deposit(2_000_000e18, address(0));
        address[2] memory us = [alice, bob];
        for (uint256 i; i < 120; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address u = us[seed % 2];
            uint256 op = (seed >> 8) % 8;
            vm.startPrank(u);
            // top-ups only rarely (1/8 of deposit ops), otherwise only (re)open: cycles do complete
            if (op == 0 || !pool.getPosition(u).active) {
                if (!pool.getPosition(u).active || (seed >> 200) % 8 == 0) {
                    try pool.deposit(1e18 + (seed >> 16) % 5_000e18, address(0)) {} catch {}
                }
            }
            else if (op == 1 || op == 3) try pool.reinvest() {} catch {} // v3.2: op 3 was double reinvest
            else if (op == 2) try pool.buyAfterburner() {} catch {}
            else if (op == 4) try pool.buyExpress() {} catch {}
            else {
                bool wasActive = pool.getPosition(u).active;
                bool ok;
                if (op == 5) {
                    try pool.withdrawPrincipal() { ok = true; } catch {}
                } else {
                    try pool.claim() { ok = true; } catch {}
                }
                if (ok && wasActive && !pool.getPosition(u).active) {
                    _assertDenominatorExact(us);
                    completions++;
                }
            }
            vm.stopPrank();
            _warp(((seed >> 32) % 6) * 1 days + 1);
        }
        console2.log("completions", completions);
    }
}
