// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// v2.2 scope addition: Jet Pass = partner license (qualifies and is an upline without a position),
/// buyPassFor (gift), reinvested referral counts toward the minRefDeposit qualification.
/// Production-like parameters: minDeposit 1, minRefDeposit 50, passes 50 / 250 / 1,000 USDT.
contract PassLicenseTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal team = makeAddr("team");
    address internal lp = makeAddr("lp");
    uint256 internal t;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        _fund(lp);
        vm.prank(lp);
        pool.deposit(2_000_000e18, address(0)); // deep pool: exits fit the daily budget
        t = block.timestamp;
    }

    function _fund(address u) internal returns (address) {
        coin.mint(u, 10_000_000e18);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
        return u;
    }

    function _u(string memory name) internal returns (address) {
        return _fund(makeAddr(name));
    }

    // ───────────────────────────── buyPassFor ─────────────────────────────

    function test_BuyPassForChargesThePayerAndEmitsPassGifted() public {
        address payer = _u("payer");
        address friend = makeAddr("friend"); // no tokens, never interacted
        uint256 b0 = coin.balanceOf(payer);
        uint256 fees0 = pool.pendingFees();
        vm.expectEmit(true, false, false, true);
        emit JetFiPool.PassPurchased(friend, 1, 50e18, 25e18, 25e18);
        vm.expectEmit(true, true, false, true);
        emit JetFiPool.PassGifted(friend, payer, 1, 50e18);
        vm.prank(payer);
        pool.buyPassFor(friend, 1);
        assertEq(pool.passTier(friend), 1);
        assertEq(pool.passTier(payer), 0);
        assertEq(b0 - coin.balanceOf(payer), 50e18);
        assertEq(pool.pendingFees() - fees0, 25e18); // 50% team, 50% stays free

        vm.prank(payer);
        pool.buyPassFor(friend, 3); // upgrade pays the difference
        assertEq(b0 - coin.balanceOf(payer), 1_000e18);
        vm.prank(payer);
        vm.expectRevert(JetFiPool.BadPassTier.selector);
        pool.buyPassFor(friend, 2); // no downgrade
        vm.prank(payer);
        vm.expectRevert(JetFiPool.ZeroAddress.selector);
        pool.buyPassFor(address(0), 1);

        // For oneself it is exactly buyPass: no PassGifted.
        vm.recordLogs();
        vm.prank(payer);
        pool.buyPassFor(payer, 2);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) assertTrue(logs[i].topics[0] != JetFiPool.PassGifted.selector);
        assertEq(pool.passTier(payer), 2);
    }

    /// Griefing check: a forced pass changes nothing but the pass. Position, balances, upline,
    /// lock, perks of the victim stay identical; it can still choose any upline later.
    function test_BuyPassForOnlyAddsRights() public {
        address victim = _u("victim");
        address griefer = _u("griefer");
        address up = _u("up");
        vm.prank(up);
        pool.deposit(100e18, address(0));
        vm.prank(victim);
        pool.deposit(1_000e18, up);
        vm.prank(victim);
        pool.buyExpress();
        t += 3 days;
        vm.warp(t);
        bytes memory before = abi.encode(pool.getPosition(victim), pool.referralBalance(victim), pool.referrer(victim),
            pool.referrerLocked(victim), pool.expressUntil(victim), pool.pendingEarnings(victim), coin.balanceOf(victim));
        vm.prank(griefer);
        pool.buyPassFor(victim, 3);
        bytes memory afterGift = abi.encode(pool.getPosition(victim), pool.referralBalance(victim), pool.referrer(victim),
            pool.referrerLocked(victim), pool.expressUntil(victim), pool.pendingEarnings(victim), coin.balanceOf(victim));
        assertEq(keccak256(afterGift), keccak256(before));
        assertEq(pool.passTier(victim), 3);

        // A fresh address: a gift does not lock it, its first deposit still picks an upline.
        address fresh = _u("fresh");
        vm.prank(griefer);
        pool.buyPassFor(fresh, 1);
        assertFalse(pool.referrerLocked(fresh));
        vm.prank(fresh);
        pool.deposit(10e18, up);
        assertEq(pool.referrer(fresh), up);
    }

    /// Info: the only state a third party can move on a pass holder is the upline lock, by
    /// depositing with it as upline before it ever deposited (needed to keep the tree acyclic).
    /// The holder is credited for that deposit; it can no longer choose an upline of its own.
    function test_PassHolderIsLockedWhenFirstChosenAsUpline() public {
        address partner = _u("partner");
        address recruit = _u("recruit");
        address wanted = _u("wanted");
        vm.prank(wanted);
        pool.deposit(100e18, address(0));
        vm.prank(partner);
        pool.buyPass(1);
        vm.prank(recruit);
        pool.deposit(100e18, partner);
        assertEq(pool.referralBalance(partner), 6e18);
        assertTrue(pool.referrerLocked(partner));
        vm.prank(partner);
        vm.expectRevert(JetFiPool.UplineAlreadyFixed.selector);
        pool.deposit(100e18, wanted); // too late: upline stays none
        vm.prank(partner);
        pool.deposit(100e18, address(0));
        assertEq(pool.referrer(partner), address(0));
        assertEq(pool.referralBalance(wanted), 0);
    }

    /// The lock is what prevents a cycle: P (pass, no deposit) <- A, then P picks A.
    function test_NoReferralCycleThroughPassOnlyUpline() public {
        address p = _u("p");
        address a = _u("a");
        vm.prank(p);
        pool.buyPass(3);
        vm.prank(a);
        pool.deposit(1_000e18, p);
        vm.prank(p);
        vm.expectRevert(JetFiPool.UplineAlreadyFixed.selector);
        pool.deposit(1_000e18, a); // would be a 2-cycle: rejected, no self-credit through A
        vm.prank(p);
        pool.deposit(1_000e18, address(0));
        assertEq(pool.referrer(p), address(0));
        assertEq(pool.referrer(a), p);
        assertEq(pool.referralBalance(a), 0);
        assertEq(pool.referralBalance(p), 100e18); // from A's deposit only
    }

    // ───────────────────────── reinvest counts toward qualification ─────────────────────────

    function test_ReinvestedReferralQualifies() public {
        address ref = _u("ref");
        address a = _u("a2");
        vm.prank(ref);
        pool.deposit(40e18, address(0)); // below minRefDeposit 50: not qualified
        assertFalse(pool.isQualifiedReferrer(ref));
        vm.prank(ref);
        pool.buyPass(1);
        vm.prank(a);
        pool.deposit(1_000e18, ref); // pass: 60 credited
        assertEq(pool.referralBalance(ref), 60e18);
        // Without a pass: 60 fresh qualifies, then a cycle opened by reinvested referral alone.
        address np = _u("np");
        address b = _u("b2");
        vm.prank(np);
        pool.deposit(60e18, address(0)); // qualified with 60 fresh
        vm.prank(b);
        pool.deposit(1_000e18, np);
        assertEq(pool.referralBalance(np), 60e18);
        // A new cycle opened by reinvest only: 60 >= 50 of capital, qualified (was not before v2.2).
        t += 200 days;
        vm.warp(t);
        vm.startPrank(np);
        pool.claim(); // the whole ROI (60 x 150%) within 5% of free
        pool.withdrawPrincipal(); // v3: the body out after the lock completes np's cycle
        assertFalse(pool.getPosition(np).active);
        pool.reinvestReferral();
        vm.stopPrank();
        JetFiPool.Position memory p = pool.getPosition(np);
        assertEq(p.freshDeposited, 0);
        assertEq(p.refReinvested, 60e18);
        assertTrue(pool.isQualifiedReferrer(np));
        uint256 life = pool.lifetimeDeposits();
        vm.prank(b);
        pool.deposit(1_000e18, address(0)); // b's upline is np: credited again
        assertEq(pool.referralBalance(np), 60e18);
        assertEq(pool.lifetimeDeposits() - life, 1_000e18); // the reinvest itself never counted
        vm.prank(np);
        vm.expectRevert(JetFiPool.NothingToExit.selector); // still never refunded by exit
        pool.exit();
    }

    // ───────────────────────────── self-referral bound ─────────────────────────────

    /// Five own uplines as in test_SelfChainCommanderDepositExitIsNetLoss, under the old rule (every
    /// sybil holds a 50 USDT position; Pilots on L3-L5, Commander on L1) and the new one (u0 pass only,
    /// u1..u4 hold 1 USDT, the minimum to attach an upline, so L2 needs a Pilot too). The rebate is
    /// the same 16% either way; the new chain swaps four 50 USDT positions for one more 50 USDT pass.
    function test_SelfChainPassOnlyVsPositions() public {
        uint256 lossOld = _selfChain("old", 50e18);
        uint256 lossNew = _selfChain("new", 1e18);
        console2.log("self-chain net loss, sybils with 50 USDT positions", lossOld / 1e16);
        console2.log("self-chain net loss, pass-only / 1 USDT sybils   ", lossNew / 1e16);
        assertGt(lossNew, 16_000e18); // still a heavy net loss with an exit
        assertGt(lossNew + 100e18, lossOld); // within 100 USDT of the old rule (sybil positions vs a pass)
    }

    function _selfChain(string memory tag, uint256 sybilDeposit) internal returns (uint256 loss) {
        address[5] memory u;
        address d = _u(string.concat(tag, "-d"));
        for (uint256 i; i < 5; ++i) u[i] = _u(string.concat(tag, "-u", vm.toString(i)));
        uint256 start = coin.balanceOf(d);
        for (uint256 i; i < 5; ++i) start += coin.balanceOf(u[i]);
        for (uint256 i; i < 3; ++i) {
            vm.prank(u[i]);
            pool.buyPass(1);
        }
        if (sybilDeposit < 50e18) {
            vm.prank(u[3]); // L2 without a 50 USDT position needs a pass to qualify
            pool.buyPass(1);
        }
        vm.prank(u[4]);
        pool.buyPass(3);
        for (uint256 i; i < 5; ++i) {
            if (i == 0 && sybilDeposit < 50e18) continue; // pass only: no position at all
            vm.prank(u[i]);
            pool.deposit(sybilDeposit, i == 0 ? address(0) : u[i - 1]);
        }
        uint256 reserved0 = pool.pendingReferrals();
        vm.prank(d);
        pool.deposit(100_000e18, u[4]);
        assertEq(pool.pendingReferrals() - reserved0, 16_000e18); // 10 + 3 + 1.5 + 1 + 0.5 = 16%, both rules
        vm.prank(d);
        pool.exit();
        for (uint256 i; i < 5; ++i) {
            vm.startPrank(u[i]);
            if (pool.referralBalance(u[i]) != 0) pool.withdrawReferral();
            if (pool.getPosition(u[i]).active) pool.exit();
            vm.stopPrank();
        }
        uint256 end = coin.balanceOf(d);
        for (uint256 i; i < 5; ++i) end += coin.balanceOf(u[i]);
        loss = start - end;
        t += 1 days; // fresh exit budget for the next run
        vm.warp(t);
    }

    /// Without exit the rebate is bounded by 16% of the fresh deposit minus the passes, exactly as
    /// before: e.g. 100,000 deposited -> 16,000 credits (14,400 net of the withdraw tax) - 1,150 passes.
    function test_SelfRebateBoundWithoutExit() public {
        address[5] memory u;
        for (uint256 i; i < 5; ++i) u[i] = _u(string.concat("r", vm.toString(i)));
        for (uint256 i; i < 5; ++i) {
            vm.prank(u[i]);
            pool.buyPass(i == 4 ? 3 : 1);
            if (i != 0) {
                vm.prank(u[i]);
                pool.deposit(1e18, u[i - 1]);
            }
        }
        address d = _u("rd");
        uint256 free0 = pool.freeBalance();
        vm.prank(d);
        pool.deposit(100_000e18, u[4]);
        assertEq(pool.freeBalance() - free0, 79_000e18); // the pool keeps 79%, as with a real referrer
        assertEq(pool.maxPayout(d), 100_000e18 * pool.capBps(pool.epoch()) / 10_000); // cap unchanged
        uint256 credits;
        for (uint256 i; i < 5; ++i) credits += pool.referralBalance(u[i]);
        assertEq(credits, 16_000e18 + 0.06e18 + 0.03e18 + 0.015e18 + 0.01e18 + 0.06e18 + 0.03e18 + 0.015e18 + 0.06e18 + 0.03e18 + 0.06e18);
    }
}
