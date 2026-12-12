// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Gas of the hot paths, perk purchases and (v3) body withdrawals. Run isolated so every call is its own transaction
/// (cold storage, real refunds): `forge test --match-contract GasBench --isolate -vv`.
contract GasBench is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal lp = makeAddr("lp");

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), makeAddr("team"), 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[3] memory users = [alice, bob, lp];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 10_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        vm.prank(lp);
        pool.deposit(200_000e18, address(0));
        vm.prank(alice);
        pool.deposit(10_000e18, address(0));
        vm.prank(bob);
        pool.deposit(10_000e18, alice);
        // Steady state: a non-zero reward index, so no measured call pays a one-off 0 -> x SSTORE.
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        pool.poke(lp);
    }

    function _log(string memory name) internal view {
        console2.log(name, vm.lastFrameGas().gasTotalUsed);
    }

    function test_gas() public {
        uint256 t = vm.getBlockTimestamp();

        vm.prank(alice);
        pool.deposit(5_000e18, address(0));
        _log("deposit top-up");

        t += 2 days;
        vm.warp(t);
        vm.prank(alice);
        pool.claim();
        _log("claim (no express)");

        vm.prank(bob);
        pool.buyExpress();
        _log("buyExpress (first)");
        vm.prank(bob);
        pool.buyExpress();
        _log("buyExpress (renewal)");

        vm.prank(bob);
        pool.claim();
        _log("claim (express)");

        t += 1 days;
        vm.warp(t);
        vm.prank(alice);
        pool.reinvest();
        _log("reinvest (no upline)");
        vm.prank(bob);
        pool.reinvest();
        _log("reinvest (1-level referral)");
        t += 1 days;
        vm.warp(t);
        vm.prank(bob);
        pool.reinvest();
        _log("reinvest (again, next day)");
    }

    /// v3.2 buckets: a top-up after the first body matured, then withdrawing only the matured
    /// bucket (queue + pro-rata shrink, the locked top-up keeps earning).
    function test_gas_buckets() public {
        uint256 t = vm.getBlockTimestamp() + 31 days;
        vm.warp(t);
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        _log("deposit top-up (after maturity)");
        vm.prank(alice);
        pool.withdrawPrincipal();
        _log("withdrawPrincipal (matured bucket, rest earns)");
        require(pool.getPosition(alice).principal > 0, "the locked top-up keeps earning");
    }

    /// Cold paths that touch the hot globals: first deposit with a referral walk, perks,
    /// referral cash-out/reinvest, poke of a capped position, exit, team fees.
    function test_gas_more() public {
        uint256 t = vm.getBlockTimestamp();
        address carol = makeAddr("carol");
        address dave = makeAddr("dave");
        address[2] memory more = [carol, dave];
        for (uint256 i; i < more.length; ++i) {
            coin.mint(more[i], 10_000_000e18);
            vm.prank(more[i]);
            coin.approve(address(pool), type(uint256).max);
        }

        vm.prank(carol);
        pool.deposit(10_000e18, bob);
        _log("deposit first (2-level referral)");

        vm.prank(alice);
        pool.buyPass(1);
        _log("buyPass");

        t += 1 days;
        vm.warp(t);
        vm.prank(alice);
        pool.buyAfterburner();
        _log("buyAfterburner");

        vm.prank(alice);
        pool.withdrawReferral();
        _log("withdrawReferral");
        vm.prank(bob);
        pool.reinvestReferral();
        _log("reinvestReferral");

        vm.prank(carol);
        pool.exit();
        _log("exit");

        // dave: small position that runs to its cap and is poked out of the denominator
        vm.prank(dave);
        pool.deposit(1e18, address(0));
        t += 200 days;
        vm.warp(t);
        pool.poke(dave);
        _log("poke (capped)");

        pool.withdrawFees();
        _log("withdrawFees");
    }

    /// v3 body withdrawal: the first call (queues the body, partial for a body above 5% of free), the
    /// next day's call, a whole small body in one call, and the claim that then closes the cycle.
    function test_gas_principal() public {
        uint256 t = vm.getBlockTimestamp() + 30 days;
        vm.warp(t);
        vm.prank(bob);
        pool.withdrawPrincipal();
        _log("withdrawPrincipal (first, whole body)");
        require(pool.principalOf(bob) == 0, "bob's body should leave in one call");
        vm.prank(lp);
        pool.withdrawPrincipal();
        _log("withdrawPrincipal (first, partial)");
        t += 1 days;
        vm.warp(t);
        vm.prank(lp);
        pool.withdrawPrincipal();
        _log("withdrawPrincipal (next day)");
        vm.prank(bob);
        pool.claim();
        _log("claim (closes the cycle)");
        require(!pool.getPosition(bob).active, "cycle should be closed");
    }

    /// JF-02: the guarded body withdrawal the app calls (quote → minNet / deadline / maxNewQueued).
    function test_gas_principalChecked() public {
        uint256 t = vm.getBlockTimestamp() + 30 days;
        vm.warp(t);
        (uint256 body, , uint256 net,) = pool.principalQuote(bob);
        vm.prank(bob);
        pool.withdrawPrincipalChecked(net, t, body, false);
        _log("withdrawPrincipalChecked (whole body)");
        require(pool.principalOf(bob) == 0, "bob's body should leave in one call");
        (body, , net,) = pool.principalQuote(lp);
        vm.prank(lp);
        pool.withdrawPrincipalChecked(net, t, body, false);
        _log("withdrawPrincipalChecked (partial, rest queued)");
    }
}
