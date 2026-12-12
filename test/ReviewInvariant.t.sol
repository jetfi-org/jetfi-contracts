// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {Action, InvariantActions} from "./InvariantActions.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Stateful invariant suite from the independent v2 review: random sequences of every action
/// over five wallets with referral links, passes and perks; v3 adds body withdrawals, v3.2 reinvest
/// (fee split and referral below the fee) and the two body buckets.
contract Handler is InvariantActions {
    JetFiPool public pool;
    TestToken public coin;
    address[5] public users;
    uint256 public tnow;

    constructor(JetFiPool p, TestToken c) {
        pool = p;
        coin = c;
        tnow = block.timestamp;
        for (uint256 i; i < 5; ++i) {
            users[i] = address(uint160(0x1000 + i));
            coin.mint(users[i], 1e30);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
    }

    function _u(uint256 s) internal view returns (address) { return users[s % 5]; }
    function warp(uint32 dt) external { tnow += bound(dt, 0, 20 days); vm.warp(tnow); }
    function warpLock(uint32 dt) external { tnow += bound(dt, 25 days, 40 days); vm.warp(tnow); } // v3: across the body lock
    function deposit(uint256 s, uint96 a, uint256 up) external {
        address u = _u(s);
        address upl = up % 3 == 0 ? address(0) : _u(up);
        vm.prank(u);
        try pool.deposit(bound(a, 25e18, 300_000e18), upl) { _ok(Action.Deposit); }
        catch (bytes memory err) { _rejectDeposit(upl, err); }
    }
    function claim(uint256 s) external {
        vm.prank(_u(s));
        try pool.claim() { _ok(Action.Claim); }
        catch (bytes memory err) { _reject(Action.Claim, err); }
    }
    /// v3.2 reinvest ghost: team fee exactly 5% of the amount, referral credited <= 5% (< the 10% fee),
    /// free balance drops by exactly team + referral, earning principal <= 3x earning body.
    uint256 public reinvests;
    uint256 public reinvestBad;
    function reinvest(uint256 s) external {
        address u = _u(s);
        JetFiPool.Position memory p0 = pool.getPosition(u);
        uint256 fees0 = pool.pendingFees();
        uint256 refs0 = pool.pendingReferrals();
        uint256 free0 = pool.freeBalance();
        (uint256 quote,,,) = pool.reinvestQuote(u);
        vm.prank(u);
        try pool.reinvest() {
            _ok(Action.Reinvest);
            reinvests++;
            JetFiPool.Position memory p1 = pool.getPosition(u);
            uint256 amount = p1.reinvested - p0.reinvested;
            uint256 team = pool.pendingFees() - fees0;
            uint256 refs = pool.pendingReferrals() - refs0;
            if (amount == 0 || amount != quote || amount > free0 || team != amount * 500 / 10_000 ||
                refs * 10_000 > amount * 500 || free0 - pool.freeBalance() != team + refs ||
                p1.principal > (pool.principalOf(u) - p1.bodyQueued) * 3) reinvestBad++;
        } catch (bytes memory err) { _reject(Action.Reinvest, err); }
    }
    function exit(uint256 s) external {
        vm.prank(_u(s));
        try pool.exit() { _ok(Action.Exit); }
        catch (bytes memory err) { _reject(Action.Exit, err); }
    }
    function wref(uint256 s) external {
        vm.prank(_u(s));
        try pool.withdrawReferral() { _ok(Action.WithdrawReferral); }
        catch (bytes memory err) { _reject(Action.WithdrawReferral, err); }
    }
    function rref(uint256 s) external {
        vm.prank(_u(s));
        try pool.reinvestReferral() { _ok(Action.ReinvestReferral); }
        catch (bytes memory err) { _reject(Action.ReinvestReferral, err); }
    }
    function pass(uint256 s, uint8 t) external {
        vm.prank(_u(s));
        try pool.buyPass(uint8(bound(t, 1, 3))) { _ok(Action.Pass); }
        catch (bytes memory err) { _reject(Action.Pass, err); }
    }
    function gift(uint256 s, uint256 to, uint8 t) external {
        vm.prank(_u(s));
        try pool.buyPassFor(_u(to), uint8(bound(t, 1, 3))) { _ok(Action.Gift); }
        catch (bytes memory err) { _reject(Action.Gift, err); }
    }
    function ab(uint256 s) external { _perk(s, 0); }
    function ex(uint256 s) external { _perk(s, 1); }

    /// Perk ghost: every purchase reserves exactly floor(price / 2) for the team and leaves the
    /// rest in free balance (the split shared with Jet Passes).
    uint256 public perkBuys;
    uint256 public perkSplitBad;
    function _perk(uint256 s, uint8 kind) internal {
        address u = _u(s);
        uint256 bal0 = coin.balanceOf(u);
        uint256 fees0 = pool.pendingFees();
        uint256 free0 = pool.freeBalance();
        vm.prank(u);
        if (kind == 0) {
            try pool.buyAfterburner() { _ok(Action.Afterburner); }
            catch (bytes memory err) { _reject(Action.Afterburner, err); return; }
        } else {
            try pool.buyExpress() { _ok(Action.Express); }
            catch (bytes memory err) { _reject(Action.Express, err); return; }
        }
        perkBuys++;
        uint256 price = bal0 - coin.balanceOf(u);
        if (price == 0 || pool.pendingFees() - fees0 != price / 2 || pool.freeBalance() - free0 != price - price / 2) {
            perkSplitBad++;
        }
    }
    /// v3 body withdrawal ghost: 15% fee split exactly 5% reserved for the team / 10% kept in free,
    /// net >= 85% of gross, gross <= 5% of free and <= what is left of the shared daily body budget
    /// (which then drops by exactly gross). v3.2: the call queues the whole matured bucket (the locked
    /// bucket is untouched), pays out of the queue, and pays 0 only when it queued something.
    uint256 public bodyCalls;
    uint256 public bodyBad;
    function wp(uint256 s) external {
        address u = _u(s);
        (uint256 locked0, uint256 matured0, uint256 queued0,) = pool.bodyBuckets(u);
        uint256 w0 = pool.getPosition(u).principalWithdrawn;
        uint256 free0 = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 bal0 = coin.balanceOf(u);
        uint256 left0 = pool.bodyBudgetToday();
        vm.prank(u);
        try pool.withdrawPrincipalChecked(0, type(uint256).max, type(uint256).max, true) {
            _ok(Action.WithdrawPrincipal);
            bodyCalls++;
            JetFiPool.Position memory p1 = pool.getPosition(u);
            uint256 gross = p1.principalWithdrawn - w0;
            uint256 net = coin.balanceOf(u) - bal0;
            uint256 fee = gross * 500 / 10_000;
            (uint256 locked1, uint256 matured1,,) = pool.bodyBuckets(u);
            if ((gross == 0 && matured0 == 0) || gross > free0 * 500 / 10_000 || net != gross - fee - gross * 1000 / 10_000 ||
                pool.pendingFees() - fees0 != fee || free0 - pool.freeBalance() != net + fee ||
                (p1.active && (p1.bodyQueued + gross != queued0 + matured0 || locked1 != locked0 || matured1 != 0)) ||
                gross > left0 || pool.bodyBudgetToday() != left0 - gross) bodyBad++;
        } catch (bytes memory err) {
            _reject(Action.WithdrawPrincipal, err);
            if (bytes4(err) == JetFiPool.BodyBudgetExhausted.selector && (left0 != 0 || matured0 != 0)) bodyBad++;
            if (bytes4(err) == JetFiPool.StillLocked.selector && (matured0 != 0 || queued0 != 0)) bodyBad++;
        }
    }
    function poke(uint256 s) external {
        try pool.poke(_u(s)) { _ok(Action.Poke); }
        catch (bytes memory err) { _reject(Action.Poke, err); }
    }
    function pokeMany(uint256 s) external {
        address[] memory list = new address[](3);
        (list[0], list[1], list[2]) = (_u(s), _u(s >> 8), _u(s >> 16));
        try pool.pokeMany(list) { _ok(Action.PokeMany); }
        catch (bytes memory err) { _reject(Action.PokeMany, err); }
    }
    function fees() external {
        try pool.withdrawFees() { _ok(Action.Fees); }
        catch (bytes memory err) { _reject(Action.Fees, err); }
    }
}

contract ReviewInvariant is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    Handler internal h;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), address(0xFEE), 25e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        h = new Handler(pool, coin);
        targetContract(address(h));
    }

    function test_actionCoverage() public {
        h.claim(0); // Inactive
        h.pass(1, 2);
        h.gift(1, 2, 1);
        h.deposit(1, 100_000e18, 0);
        h.deposit(0, 5_000e18, 1);
        h.rref(1);
        h.deposit(3, 100e18, 1);
        h.wref(1);
        h.exit(3);
        h.ab(0);
        h.ex(0);
        h.warp(2 days);
        h.claim(0);
        h.reinvest(1);
        h.poke(1);
        h.pokeMany(1);
        h.wp(1); // StillLocked
        h.warpLock(30 days);
        h.wp(1);
        h.fees();
        invariant_accounting();
        assertEq(h.expectedBySelector(Action.Claim, JetFiPool.Inactive.selector), 1);
        assertEq(h.expectedBySelector(Action.WithdrawPrincipal, JetFiPool.StillLocked.selector), 1);
        h.reportActions(true, true);
    }

    function _checkUnexpectedClaim(bytes memory reason) internal {
        vm.mockCallRevert(address(pool), abi.encodeCall(pool.claim, ()), reason);
        h.claim(0);
        (uint256 attempts, uint256 ok, uint256 expected, uint256 unexpected) = h.stats(Action.Claim);
        assertEq(attempts, 1);
        assertEq(ok + expected, 0);
        assertEq(unexpected, 1);
        vm.expectRevert(abi.encodeWithSelector(InvariantActions.UnexpectedRevert.selector, Action.Claim, reason));
        this.invariant_accounting();
    }

    function test_rejectWrongAction() public { _checkUnexpectedClaim(abi.encodeWithSelector(JetFiPool.NoFees.selector)); }
    function test_rejectPanic() public { _checkUnexpectedClaim(abi.encodeWithSignature("Panic(uint256)", 0x11)); }
    function test_rejectEmpty() public { _checkUnexpectedClaim(""); }

    function invariant_accounting() public view {
        h.assertNoUnexpected();
        uint256 bal = coin.balanceOf(address(pool));
        assertGe(bal, pool.pendingFees() + pool.pendingReferrals());
        assertEq(bal, pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
        uint256 sumRef;
        uint256 sumActive;
        for (uint256 i; i < 5; ++i) {
            address u = h.users(i);
            sumRef += pool.referralBalance(u);
            JetFiPool.Position memory p = pool.getPosition(u);
            if (p.active && !p.capped) sumActive += p.principal;
            if (p.active) {
                assertLe(p.paid + p.accrued, p.baseCap);
                assertLe(p.claimed, pool.cashPayoutCap(u)); // gross cash claims never exceed cashPayoutCap
                assertLe(p.principalWithdrawn, p.freshDeposited + p.refReinvested); // body never overdrawn
                uint256 earningBody = pool.principalOf(u) - p.bodyQueued;
                assertLe(p.principal, earningBody * 3, "earning principal > 3x earning body");
                if (!p.capped) assertLe(p.baseCap - p.paid - p.accrued, p.capLeft, "remaining cap > capLeft");
                (uint256 locked, uint256 matured, uint256 queued,) = pool.bodyBuckets(u);
                assertEq(locked + matured + queued, pool.principalOf(u), "buckets != body");
            }
        }
        assertEq(sumRef, pool.pendingReferrals());
        assertEq(sumActive, pool.totalActivePrincipal());
        uint256 life = pool.lifetimeDeposits();
        assertEq(pool.epoch(), life >= pool.epoch2Threshold() ? 2 : life >= pool.epoch1Threshold() ? 1 : 0);
        assertEq(h.perkSplitBad(), 0, "perk price not split 50/50");
        assertEq(h.bodyBad(), 0, "body withdrawal outside the rule");
        assertEq(h.reinvestBad(), 0, "reinvest outside the rule");
    }

    function afterInvariant() public view {
        h.reportActions(true, false);
        console2.log("perk purchases", h.perkBuys(), "body withdrawals", h.bodyCalls());
        console2.log("reinvests", h.reinvests());
    }
}
