// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Perk prices are split like a Jet Pass: floor(price / 2) to the team reserve (pendingFees, paid
/// to feeRecipient by withdrawFees), the rest (price - floor(price / 2), the odd wei included) stays
/// in the pool's free balance. Covers full prices, the partial prices (afterburner near the cap,
/// express renewal) and odd-wei rounding. (v3.2: the double reinvest perk was removed.)
contract PerkSplitTest is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal alice = makeAddr("alice");
    address internal lp = makeAddr("lp");
    address internal team = makeAddr("team");
    uint256 internal t;

    uint8 internal constant AB = 0;
    uint8 internal constant EX = 1;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[2] memory users = [alice, lp];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 10_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        t = 20_000 days + 1 hours;
        vm.warp(t);
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    function _topic(uint8 kind) internal pure returns (bytes32) {
        if (kind == AB) return JetFiPool.AfterburnerBought.selector;
        return JetFiPool.ExpressBought.selector;
    }

    function _call(uint8 kind) internal {
        vm.prank(alice);
        if (kind == AB) pool.buyAfterburner();
        else pool.buyExpress();
    }

    /// Buys perk `kind` for alice and checks every leg of the split, including the event fields and
    /// the actual transfer to feeRecipient. Returns the price paid.
    function _buyAndCheck(uint8 kind) internal returns (uint256 price) {
        if (pool.pendingFees() != 0) pool.withdrawFees(); // isolate the perk's team share
        uint256 user0 = coin.balanceOf(alice);
        uint256 poolBal0 = coin.balanceOf(address(pool));
        uint256 free0 = pool.freeBalance();
        uint256 refs0 = pool.pendingReferrals();
        uint256 team0 = coin.balanceOf(team);

        vm.recordLogs();
        _call(kind);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        price = user0 - coin.balanceOf(alice);
        assertGt(price, 0, "price");
        uint256 toTeam = price / 2;
        uint256 toPool = price - toTeam;
        assertEq(coin.balanceOf(address(pool)) - poolBal0, price, "pool received the whole price");
        assertEq(pool.pendingFees(), toTeam, "team reserve = floor(price / 2)");
        assertEq(pool.freeBalance() - free0, toPool, "free balance = price - floor(price / 2)");
        assertEq(pool.pendingReferrals(), refs0, "no referral credits");

        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pool) || logs[i].topics[0] != _topic(kind)) continue;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), alice);
            (uint256 evPrice,, uint256 evPool, uint256 evTeam) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
            assertEq(evPrice, price, "event price");
            assertEq(evPool, toPool, "event toPool");
            assertEq(evTeam, toTeam, "event toTeam");
            assertEq(evPool + evTeam, evPrice);
            found = true;
        }
        assertTrue(found, "perk event");

        if (toTeam != 0) {
            pool.withdrawFees();
            assertEq(coin.balanceOf(team) - team0, toTeam, "feeRecipient got exactly 50%");
        }
        assertEq(coin.balanceOf(address(pool)) - poolBal0, toPool, "pool kept exactly the rest");
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
    }

    function _setUpEarning(uint256 amount) internal {
        vm.prank(lp);
        pool.deposit(100_000e18, address(0)); // keeps the rate at the full 2.5%
        vm.prank(alice);
        pool.deposit(amount, address(0));
    }

    // ─── Full prices ───

    function test_AfterburnerSplit() public {
        _setUpEarning(1_000e18);
        (uint256 quote,) = pool.afterburnerQuote(alice);
        assertEq(quote, 60e18);
        assertEq(_buyAndCheck(AB), 60e18); // 30 team, 30 pool
    }

    function test_ExpressSplit() public {
        _setUpEarning(1_000e18);
        assertEq(_buyAndCheck(EX), 20e18); // 10 team, 10 pool
    }

    // ─── Partial prices ───

    /// Near the cap only the remaining headroom is advanced and the price shrinks pro rata; the
    /// shrunk price is split the same way.
    function test_AfterburnerNearCapSplitsPartialPrice() public {
        _setUpEarning(1_000e18 + 50); // 6% = 60e18 + 3 wei: odd before shrinking
        _warp(57 days); // 142.5% accrued: 7.5% room < 12.5% advance
        (uint256 quote, uint256 advance) = pool.afterburnerQuote(alice);
        uint256 full = (uint256(1_000e18 + 50) * 600) / 10_000;
        assertLt(quote, full, "partial price");
        assertLt(advance, (uint256(1_000e18 + 50) * 250 * 5) / 10_000, "partial advance");
        uint256 price = _buyAndCheck(AB);
        assertEq(price, quote);
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertTrue(p.capped); // the advance filled the cap
    }

    /// An express renewal pays the full price again (unused time is converted, not refunded).
    function test_ExpressRenewalSplit() public {
        _setUpEarning(1_000e18);
        _buyAndCheck(EX);
        _warp(10 days);
        assertEq(_buyAndCheck(EX), 20e18);
    }

    // ─── Odd wei ───

    function test_OddWeiStaysInPool_Express() public {
        _setUpEarning(1e18 + 50); // 2% = 2e16 + 1
        uint256 price = _buyAndCheck(EX);
        assertEq(price, 2e16 + 1);
        assertEq(price % 2, 1);
    }

    function test_OddWeiStaysInPool_Afterburner() public {
        _setUpEarning(1e18 + 50); // 6% = 6e16 + 3
        assertEq(_buyAndCheck(AB), 6e16 + 3);
    }

    /// Passes and perks share the split: the same price routes the same way.
    function test_PassAndPerkSplitAlike() public {
        uint256 fees0 = pool.pendingFees();
        vm.prank(alice);
        pool.buyPass(1); // 50e18
        assertEq(pool.pendingFees() - fees0, 25e18);
        _setUpEarning(1e18 + 50);
        uint256 price = _buyAndCheck(EX);
        assertEq(pool.pendingFees(), 0); // flushed by _buyAndCheck
        assertEq(price - price / 2, price / 2 + 1);
    }

    // ─── Fuzz ───

    function testFuzz_PerkSplit(uint96 amount, uint8 kind, uint16 dayOffset, uint96 topUp) public {
        amount = uint96(bound(amount, 1e18, 1_000_000e18));
        kind = uint8(bound(kind, 0, 1));
        _setUpEarning(amount);
        _warp(bound(dayOffset, 0, 120) * 1 hours * 24 + bound(dayOffset, 0, 86_399));
        if (topUp % 3 == 0) { // a top-up first: express is priced on the larger perk base
            vm.prank(alice);
            pool.deposit(bound(topUp, 1e18, 1_000_000e18), address(0));
        }
        if (kind == AB) {
            (uint256 q,) = pool.afterburnerQuote(alice);
            if (q == 0) return; // capped: NotEarning, nothing to split
        }
        _buyAndCheck(kind);
    }
}
