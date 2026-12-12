// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Token that calls back into the pool from inside transfer / transferFrom and records how the pool
/// answered. The callback is wrapped in try/catch so the outer transfer still completes: what is under
/// test is the pool's own guard, not how _tokenCall reports a failed token call.
contract ReentrantToken is TestToken {
    JetFiPool public pool;
    bool public armed;
    bytes public lastError;
    uint256 public attempts;

    function setPool(JetFiPool p) external { pool = p; }
    function arm(bool on) external { armed = on; }

    function _reenter() internal {
        if (!armed || address(pool) == address(0)) return;
        armed = false; // one attempt per transfer
        attempts++;
        try pool.claim() {
            lastError = "";
        } catch (bytes memory err) {
            lastError = err;
        }
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        _reenter();
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        _reenter();
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// The two branches the suite did not reach (AUDIT.md §6.2): the nonReentrant guard
/// (BSC-USD has no callbacks, so it never fires with the test token) and reinvest() with no free
/// liquidity left. Tests only; the contract is unchanged.
contract GuardBranchesTest is Test {
    address internal alice = makeAddr("alice");
    address internal lp = makeAddr("lp");
    address internal team = makeAddr("team");

    function _pool(TestToken coin) internal returns (JetFiPool pool) {
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        address[2] memory users = [alice, lp];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 10_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        vm.warp(20_000 days + 1 hours);
    }

    /// Re-entry while the pool pulls a deposit (transferFrom) hits `Reentrant`; the outer deposit
    /// still completes exactly once.
    function test_ReentryDuringDepositPullIsRejected() public {
        ReentrantToken coin = new ReentrantToken();
        JetFiPool pool = _pool(coin);
        coin.setPool(pool);
        coin.arm(true);

        vm.prank(alice);
        pool.deposit(1_000e18, address(0));

        assertEq(coin.attempts(), 1);
        assertEq(bytes4(coin.lastError()), JetFiPool.Reentrant.selector);
        assertTrue(pool.getPosition(alice).active);
        assertEq(coin.balanceOf(address(pool)), 1_000e18);
    }

    /// Re-entry while the pool pays out (transfer in claim) hits `Reentrant` too; the claim is paid once.
    function test_ReentryDuringClaimPayoutIsRejected() public {
        ReentrantToken coin = new ReentrantToken();
        JetFiPool pool = _pool(coin);
        coin.setPool(pool);
        vm.prank(lp);
        pool.deposit(200_000e18, address(0));
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 2 days);

        uint256 before = coin.balanceOf(alice);
        coin.arm(true);
        vm.prank(alice);
        pool.claim();

        assertEq(coin.attempts(), 1);
        assertEq(bytes4(coin.lastError()), JetFiPool.Reentrant.selector);
        assertGt(coin.balanceOf(alice), before);
        assertEq(pool.getPosition(alice).accrued, 0);
    }

    /// reinvest() with earnings and room under the ceiling, but no free liquidity: `NoLiquidity`, and
    /// nothing in the position changes. Free balance is forced to 0 by moving the pool's tokens out
    /// with `deal` (the reserves for fees and referrals stay covered); in production the same state
    /// comes from claims and withdrawals draining the free balance.
    function test_ReinvestWithoutFreeLiquidityReverts() public {
        TestToken coin = new TestToken();
        JetFiPool pool = _pool(coin);
        vm.prank(alice);
        pool.deposit(1_000e18, address(0));
        vm.warp(block.timestamp + 3 days);
        assertGt(pool.pendingEarnings(alice), 0);

        deal(address(coin), address(pool), pool.pendingFees() + pool.pendingReferrals());
        assertEq(pool.freeBalance(), 0);

        bytes32 original = keccak256(abi.encode(pool.getPosition(alice)));
        vm.prank(alice);
        vm.expectRevert(JetFiPool.NoLiquidity.selector);
        pool.reinvest();
        assertEq(keccak256(abi.encode(pool.getPosition(alice))), original);
    }
}
