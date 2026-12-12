// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {Action, InvariantActions} from "./InvariantActions.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Second-review stateful suite: 8 wallets (dust and whale sizes, minDeposit 1 USDT), referral
/// chains, donations, all actions. Ghost accounting checks what the first suite does not:
/// per-cycle exit cash cap, lifetimeDeposits / firstLineVolume bookkeeping, cached rate,
/// capped-flag consistency, fee withdrawal not touching free balance; v3: body withdrawals leave
/// lifetimeDeposits / firstLineVolume alone and a 30-day round trip under a referral chain gets at
/// most 85% of the body back. v3.2: reinvest counts as turnover (lifetimeDeposits, firstLineVolume),
/// its referral stays below its fee, earning principal <= 3x earning body, a body withdrawal never
/// inflates the cap (remaining cap and principal per unit of earning body never grow).
contract ReHandler is InvariantActions {
    JetFiPool public pool;
    TestToken public coin;
    uint256 internal constant N = 8;
    address[N] public users;
    uint256 public tnow;

    // ghosts
    uint256 public ghostLife;                 // fresh deposits - exit backs
    mapping(address => uint256) public ghostVolume;
    mapping(address => uint256) public cycleFresh;
    mapping(address => uint256) public cycleClaimNet;
    mapping(address => uint256) public cycleReinvested; // v3.2: gross reinvested this cycle
    uint256 public reinvests;
    bool public donatedSinceAction;
    uint256 public violations;                // handler-level assertion failures
    uint256 public exits;
    uint256 public lastCode;

    constructor(JetFiPool p, TestToken c) {
        pool = p;
        coin = c;
        tnow = block.timestamp;
        for (uint256 i; i < N; ++i) {
            users[i] = address(uint160(0x2000 + i));
            coin.mint(users[i], 1e32);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
        // v2.2 partners: pass holders that may never deposit, used as uplines (listed in `extra`
        // so the invariant covers their referral balances and volumes).
        for (uint256 i; i < 3; ++i) {
            address q = address(uint160(0xA000 + i));
            partners[i] = q;
            extra.push(q);
            coin.mint(q, 1e32);
            vm.prank(q);
            coin.approve(address(pool), type(uint256).max);
        }
    }

    address[3] public partners;

    function _u(uint256 s) internal view returns (address) { return users[s % N]; }

    /// Upline choice: none, a user, or a partner (pass holder without a position, if gifted one).
    function _up(uint256 up) internal view returns (address) {
        uint256 k = up % 5;
        return k == 0 ? address(0) : k == 4 ? partners[(up >> 8) % 3] : _u(up);
    }

    /// Someone buys a pass for a partner (or for a user).
    function gift(uint256 s, uint256 who, uint8 tier) external {
        address to = who % 2 == 0 ? partners[(who >> 8) % 3] : _u(who >> 8);
        vm.prank(_u(s));
        try pool.buyPassFor(to, uint8(bound(tier, 1, 3))) { _ok(Action.Gift); _done(); }
        catch (bytes memory err) { _reject(Action.Gift, err); }
    }

    /// A partner deposits too (its upline only sticks if it was never chosen as one).
    function partnerDeposit(uint256 i, uint96 a, uint256 up) external {
        address q = partners[i % 3];
        uint256 amt = bound(a, 1e18, 5_000e18);
        bool wasActive = _active(q);
        vm.prank(q);
        try pool.deposit(amt, _up(up)) {
            _ok(Action.Deposit);
            if (!wasActive) _reset(q);
            cycleFresh[q] += amt;
            ghostLife += amt;
            address realUp = pool.referrer(q);
            if (realUp != address(0)) ghostVolume[realUp] += amt;
            _done();
        } catch (bytes memory err) { _rejectDeposit(_up(up), err); }
    }

    function partnerWref(uint256 i) external {
        vm.prank(partners[i % 3]);
        try pool.withdrawReferral() { _ok(Action.WithdrawReferral); _done(); }
        catch (bytes memory err) { _reject(Action.WithdrawReferral, err); }
    }

    function _active(address u) internal view returns (bool a) {
        a = pool.getPosition(u).active;
    }

    function _done() internal { donatedSinceAction = false; }
    function _reset(address u) internal { cycleFresh[u] = 0; cycleClaimNet[u] = 0; cycleReinvested[u] = 0; }

    function warp(uint32 dt) external { tnow += bound(dt, 0, 2 days); vm.warp(tnow); }
    function warpLong(uint32 dt) external { tnow += bound(dt, 0, 30 days); vm.warp(tnow); }

    function deposit(uint256 s, uint96 a, uint256 up, bool dust) external {
        address u = _u(s);
        address upl = _up(up);
        uint256 amt = dust ? bound(a, 1e18, 200e18) : bound(a, 1e18, 400_000e18);
        bool wasActive = _active(u);
        bool wasLocked = pool.referrerLocked(u);
        vm.prank(u);
        try pool.deposit(amt, upl) {
            _ok(Action.Deposit);
            if (!wasActive) _reset(u);
            cycleFresh[u] += amt;
            ghostLife += amt;
            address realUp = pool.referrer(u);
            if (!wasLocked && realUp != address(0) && realUp != upl) { violations++; lastCode = 1; }
            if (realUp != address(0)) ghostVolume[realUp] += amt;
            _done();
        } catch (bytes memory err) { _rejectDeposit(upl, err); }
    }

    function claim(uint256 s) external { _claim(_u(s)); }

    function _claim(address u) internal {
        uint256 b = coin.balanceOf(u);
        uint256 free = pool.freeBalance();
        uint256 share = pool.expressShareBps(u);
        vm.prank(u);
        try pool.claim() {
            _ok(Action.Claim);
            uint256 got = coin.balanceOf(u) - b;
            cycleClaimNet[u] += got;
            // a claim never takes more than 10% of free (express) as gross
            if (got > free * 1000 / 10_000) { violations++; lastCode = 2; }
            // and the express part above 5% is pro rata to the paid base (net = 90% of gross)
            if (got > free * (500 + 500 * share / 10_000) / 10_000 * 9 / 10 + 3) { violations++; lastCode = 7; } // wei rounding of the fees
            _done();
        } catch (bytes memory err) { _reject(Action.Claim, err); }
    }

    function exit(uint256 s) external { _exit(_u(s)); }

    function _exit(address u) internal {
        JetFiPool.Position memory p = pool.getPosition(u);
        (uint256 fresh, uint256 reinv, uint256 claimed) = (p.freshDeposited, p.reinvested, p.claimed);
        uint256 b = coin.balanceOf(u);
        uint256 freeBefore = pool.freeBalance();
        vm.prank(u);
        try pool.exit() {
            _ok(Action.Exit);
            uint256 net = coin.balanceOf(u) - b;
            exits++;
            uint256 refund = fresh + reinv - claimed;
            // 70% of the refund at most, and cash of the whole cycle <= 80% of its fresh deposits
            if (net > refund * 7000 / 10_000 + 2) { violations++; lastCode = 3; }
            if (cycleClaimNet[u] + net > cycleFresh[u] * 8000 / 10_000 + 1) { violations++; lastCode = 4; }
            // exit outflow <= 5% of free (first exit of the day bound is looser; check total)
            if (net > freeBefore) { violations++; lastCode = 5; }
            uint256 back = refund; // v3.2: fresh and reinvested both counted as turnover
            ghostLife -= back;
            address up = pool.referrer(u);
            if (up != address(0)) ghostVolume[up] -= back;
            _reset(u);
            _done();
        } catch (bytes memory err) { _reject(Action.Exit, err); }
    }

    address[] public extra;
    function extraLen() external view returns (uint256) { return extra.length; }

    /// Targeted exit-window strategy on a brand-new wallet (optionally under a referral chain):
    /// deposit, then up to 7 daily reinvest/claim steps, then exit.
    function roundTrip(uint256 up, uint96 a, uint8 days_, uint8 mask) external {
        if (extra.length >= 43) return;
        address u = address(uint160(0x9000 + extra.length));
        extra.push(u);
        coin.mint(u, 1e32);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
        address upl = _up(up);
        uint256 amt = bound(a, 1e18, 50_000e18);
        vm.prank(u);
        try pool.deposit(amt, upl) {
            _ok(Action.Deposit);
            _reset(u);
            cycleFresh[u] = amt;
            ghostLife += amt;
            if (pool.referrer(u) != address(0)) ghostVolume[pool.referrer(u)] += amt;
        } catch (bytes memory err) { _rejectDeposit(upl, err); return; }
        uint256 d = bound(days_, 0, 7);
        for (uint256 i; i < d; ++i) {
            tnow += 1 days;
            vm.warp(tnow);
            if ((mask >> i) & 1 == 1) {
                _reinvest(u);
            } else {
                _claim(u);
            }
        }
        _exit(u);
        _done();
    }

    function reinvest(uint256 s) external { _reinvest(_u(s)); }

    /// v3.2 reinvest: exactly the quote; 5% team fee reserved; referral credits <= 5% (< the 10% fee:
    /// an own chain always loses on it); turnover ghosts; earning principal <= 3x earning body.
    function _reinvest(address u) internal {
        (uint256 quote,,,) = pool.reinvestQuote(u);
        uint256 fees0 = pool.pendingFees();
        uint256 refs0 = pool.pendingReferrals();
        uint256 free0 = pool.freeBalance();
        uint256 r0 = pool.getPosition(u).reinvested;
        vm.prank(u);
        try pool.reinvest() {
            _ok(Action.Reinvest);
            reinvests++;
            JetFiPool.Position memory p = pool.getPosition(u);
            uint256 amount = p.reinvested - r0;
            uint256 team = pool.pendingFees() - fees0;
            uint256 refs = pool.pendingReferrals() - refs0;
            if (amount != quote || amount == 0 || amount > free0) { violations++; lastCode = 18; }
            if (team != amount * 500 / 10_000) { violations++; lastCode = 19; }
            if (refs * 10_000 > amount * 500 || (amount >= 10 && refs * 10_000 >= amount * 1000)) { violations++; lastCode = 20; }
            if (free0 - pool.freeBalance() != team + refs) { violations++; lastCode = 21; }
            if (p.principal > (pool.principalOf(u) - p.bodyQueued) * 3) { violations++; lastCode = 22; }
            cycleReinvested[u] += amount;
            ghostLife += amount;
            address up = pool.referrer(u);
            if (up != address(0)) ghostVolume[up] += amount;
            _done();
        } catch (bytes memory err) { _reject(Action.Reinvest, err); }
    }

    uint256 public bodyCalls;
    function wp(uint256 s) external { _wp(_u(s)); }

    /// v3 body withdrawal: never moves epochs or ranks. v3.2: settled first (poke), it never raises
    /// the cap, never changes earned (paid + accrued), and the remaining cap and the principal per unit
    /// of earning body never grow; referral rights need the earning body.
    function _wp(address u) internal returns (uint256 net) {
        try pool.poke(u) { _ok(Action.Poke); _done(); }
        catch (bytes memory err) { _reject(Action.Poke, err); }
        JetFiPool.Position memory p0 = pool.getPosition(u);
        uint256 e0 = pool.principalOf(u) - p0.bodyQueued;
        uint256 life = pool.lifetimeDeposits();
        address up = pool.referrer(u);
        uint256 vol = up == address(0) ? 0 : pool.firstLineVolume(up);
        uint256 b = coin.balanceOf(u);
        uint256 left0 = pool.bodyBudgetToday();
        uint256 body0 = pool.principalOf(u);
        vm.prank(u);
        try pool.withdrawPrincipalChecked(0, type(uint256).max, type(uint256).max, true) {
            _ok(Action.WithdrawPrincipal);
            bodyCalls++;
            net = coin.balanceOf(u) - b;
            if (body0 - pool.principalOf(u) > left0) { violations++; lastCode = 17; } // shared daily body budget
            if (pool.lifetimeDeposits() != life) { violations++; lastCode = 10; }
            if (up != address(0) && pool.firstLineVolume(up) != vol) { violations++; lastCode = 11; }
            JetFiPool.Position memory p = pool.getPosition(u);
            if (p.active) {
                uint256 e1 = pool.principalOf(u) - p.bodyQueued;
                if (e1 == 0 && p.principal != 0) { violations++; lastCode = 12; } // nothing earns without a body
                if (pool.passTier(u) == 0 && pool.isQualifiedReferrer(u) && e1 < pool.minRefDeposit()) { violations++; lastCode = 13; }
                if (p.baseCap > p0.baseCap) { violations++; lastCode = 23; }
                if (p.paid + p.accrued != p0.paid + p0.accrued) { violations++; lastCode = 24; }
                if ((p.baseCap - p.paid - p.accrued) * e0 > (p0.baseCap - p0.paid - p0.accrued) * e1) { violations++; lastCode = 25; }
                if (p.principal * e0 > p0.principal * e1) { violations++; lastCode = 26; }
            }
            _done();
        } catch (bytes memory err) { _reject(Action.WithdrawPrincipal, err); }
    }

    /// v3: brand-new wallet (optionally under a referral chain) deposits, waits out the 30-day lock
    /// and withdraws the body over several days: the body pays back at most 85% of the deposit, the
    /// chain above it got at most 16% of it as referral credits, and body + credits net of the 10%
    /// referral withdraw tax stay below the deposit (v3.1 self-referral bound: a strict loss).
    function lockTrip(uint256 up, uint96 a, uint8 days_) external {
        if (extra.length >= 43) return;
        address u = address(uint160(0x9000 + extra.length));
        extra.push(u);
        coin.mint(u, 1e32);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
        uint256 amt = bound(a, 1e18, 50_000e18);
        uint256 reserved = pool.pendingReferrals();
        vm.prank(u);
        try pool.deposit(amt, _up(up)) {
            _ok(Action.Deposit);
            _reset(u);
            cycleFresh[u] = amt;
            ghostLife += amt;
            if (pool.referrer(u) != address(0)) ghostVolume[pool.referrer(u)] += amt;
        } catch (bytes memory err) { _rejectDeposit(_up(up), err); return; }
        uint256 credits = pool.pendingReferrals() - reserved;
        if (credits > amt * 1600 / 10_000) { violations++; lastCode = 14; }
        tnow += 30 days;
        vm.warp(tnow);
        uint256 bodyNet;
        uint256 d = bound(days_, 1, 8);
        for (uint256 i; i < d; ++i) {
            bodyNet += _wp(u);
            tnow += 1 days;
            vm.warp(tnow);
        }
        if (bodyNet > amt * 8500 / 10_000 + 2 * d) { violations++; lastCode = 15; } // <= 85% (+< 2 wei of fee rounding per call)
        if (bodyNet + credits - credits * 1000 / 10_000 >= amt) { violations++; lastCode = 16; } // round trip loses
        _done();
    }
    function wref(uint256 s) external {
        vm.prank(_u(s));
        try pool.withdrawReferral() { _ok(Action.WithdrawReferral); _done(); }
        catch (bytes memory err) { _reject(Action.WithdrawReferral, err); }
    }

    function rref(uint256 s) external {
        address u = _u(s);
        bool wasActive = _active(u);
        vm.prank(u);
        try pool.reinvestReferral() {
            _ok(Action.ReinvestReferral);
            if (!wasActive) _reset(u);
            _done();
        } catch (bytes memory err) { _reject(Action.ReinvestReferral, err); }
    }

    function pass(uint256 s, uint8 tier) external {
        vm.prank(_u(s));
        try pool.buyPass(uint8(bound(tier, 1, 3))) { _ok(Action.Pass); _done(); }
        catch (bytes memory err) { _reject(Action.Pass, err); }
    }
    function ab(uint256 s) external {
        vm.prank(_u(s));
        try pool.buyAfterburner() { _ok(Action.Afterburner); _done(); }
        catch (bytes memory err) { _reject(Action.Afterburner, err); }
    }
    // perk ghost: base x time bought
    mapping(address => uint256) public expressBT;

    function ex(uint256 s) external {
        address u = _u(s);
        uint256 base = pool.perkBase(u);
        uint256 b = coin.balanceOf(u);
        vm.prank(u);
        try pool.buyExpress() {
            _ok(Action.Express);
            uint256 paid = b - coin.balanceOf(u);
            if (paid * 10_000 + 10_000 < pool.expressBase(u) * 200) { violations++; lastCode = 8; }
            if (pool.expressBase(u) != base) { violations++; lastCode = 9; }
            expressBT[u] += base * 30 days;
            _done();
        } catch (bytes memory err) { _reject(Action.Express, err); }
    }

    /// perk surface for the invariant: express base x time never exceeds what was bought.
    function perkOk(address u) external view returns (bool) {
        uint256 until = pool.expressUntil(u);
        if (until > block.timestamp && pool.expressBase(u) * (until - block.timestamp) > expressBT[u]) return false;
        return true;
    }
    function poke(uint256 s) external {
        try pool.poke(_u(s)) { _ok(Action.Poke); _done(); }
        catch (bytes memory err) { _reject(Action.Poke, err); }
    }
    function pokeMany(uint256 s) external {
        address[] memory list = new address[](4);
        (list[0], list[1], list[2], list[3]) = (_u(s), _u(s >> 8), _u(s >> 16), _u(s >> 24));
        try pool.pokeMany(list) { _ok(Action.PokeMany); _done(); }
        catch (bytes memory err) { _reject(Action.PokeMany, err); }
    }

    function fees() external {
        uint256 free = pool.freeBalance();
        try pool.withdrawFees() {
            _ok(Action.Fees);
            if (pool.freeBalance() != free) { violations++; lastCode = 6; }
        } catch (bytes memory err) { _reject(Action.Fees, err); }
    }

    function donate(uint96 a) external {
        coin.mint(address(pool), bound(a, 0, 50_000e18));
        donatedSinceAction = true;
    }
}

contract ReReviewInvariant is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    ReHandler internal h;

    function setUp() public {
        coin = new TestToken();
        pool = new JetFiPool(address(coin), address(0xFEE), 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        h = new ReHandler(pool, coin);
        targetContract(address(h));
    }

    function test_actionCoverage() public {
        h.pass(1, 2);
        h.gift(1, 0, 1); // партнёр без позиции
        h.deposit(1, 100_000e18, 4, false);
        h.partnerWref(0);
        assertEq(pool.referralBalance(h.partners(0)), 0);
        h.partnerDeposit(0, 100e18, 0);
        h.deposit(2, 1_000e18, 1, false);
        h.rref(1);
        h.roundTrip(1, 100e18, 2, 1); // день 1 — реинвест, день 2 — клейм, затем выход
        (, uint256 claims,,) = h.stats(Action.Claim);
        assertEq(claims, 1, "roundTrip claim");
        assertEq(h.reinvests(), 1, "roundTrip reinvest");
        assertEq(h.exits(), 1, "roundTrip exit");
        h.wref(1);
        h.ab(2);
        h.ex(2);
        h.poke(2);
        h.pokeMany(2);
        h.lockTrip(1, 100e18, 1);
        assertEq(h.bodyCalls(), 1, "lockTrip withdrawal");
        h.wp(1);
        h.fees();
        invariant_ghostsAndFlags();
        invariant_passLicenseAndAcyclicTree();
        h.reportActions(true, true);
    }

    function afterInvariant() public view {
        h.reportActions(true, false);
        console2.log("exits", h.exits(), "lifetime", pool.lifetimeDeposits() / 1e18);
        console2.log("body withdrawals", h.bodyCalls());
        uint256 nE;
        for (uint256 i; i < 8; ++i) if (h.expressBT(h.users(i)) != 0) nE++;
        console2.log("wallets with express", nE, "reinvests", h.reinvests());
    }

    function invariant_ghostsAndFlags() public view {
        h.assertNoUnexpected();
        assertEq(h.lastCode(), 0, "handler-level violation code");
        assertEq(pool.lifetimeDeposits(), h.ghostLife(), "lifetimeDeposits drift");
        uint256 bal = coin.balanceOf(address(pool));
        assertEq(bal, pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance(), "reserves");
        if (!h.donatedSinceAction()) assertEq(pool.cachedDailyRateBps(), pool.dailyRateBps(), "stale rate");
        uint256 sumActive;
        uint256 sumRef;
        uint256 total = 8 + h.extraLen();
        for (uint256 i; i < total; ++i) {
            address u = i < 8 ? h.users(i) : h.extra(i - 8);
            assertEq(pool.firstLineVolume(u), h.ghostVolume(u), "firstLineVolume drift");
            if (i < 8) assertTrue(h.perkOk(u), "perk paid less than covered");
            sumRef += pool.referralBalance(u);
            JetFiPool.Position memory p = pool.getPosition(u);
            if (!p.active) continue;
            if (!p.capped) sumActive += p.principal;
            assertLe(p.principalWithdrawn, p.freshDeposited + p.refReinvested, "body overdrawn");
            assertLe(p.paid + p.accrued, p.baseCap, "over cap");
            assertLe(p.claimed, pool.cashPayoutCap(u), "cash > cashPayoutCap");
            uint256 earningBody = pool.principalOf(u) - p.bodyQueued;
            assertLe(p.principal, earningBody * 3, "earning principal > 3x earning body");
            if (!p.capped) assertLe(p.baseCap - p.paid - p.accrued, p.capLeft, "remaining cap > capLeft");
            (uint256 locked, uint256 matured, uint256 queued,) = pool.bodyBuckets(u);
            assertEq(locked + matured + queued, pool.principalOf(u), "buckets != body");
            if (block.timestamp < p.unlockAt) assertLe(p.lockedBody, earningBody, "locked bucket > earning body");
            assertEq(p.reinvested, h.cycleReinvested(u), "reinvested drift");
            assertLe(p.claimedNet, p.claimed, "net > gross");
            assertLe(p.indexPaid, pool.rewardIndex(), "indexPaid ahead");
            if (p.capped) assertGe(p.paid + p.accrued, p.baseCap, "capped flag without cap");
            assertEq(p.freshDeposited, h.cycleFresh(u), "fresh drift");
        }
        assertEq(sumActive, pool.totalActivePrincipal(), "totalActivePrincipal drift");
        assertEq(sumRef, pool.pendingReferrals(), "pendingReferrals drift");
    }

    /// v2.2: the referral graph stays acyclic with pass-only uplines, and a pass always qualifies.
    function invariant_passLicenseAndAcyclicTree() public view {
        h.assertNoUnexpected();
        uint256 total = 8 + h.extraLen();
        for (uint256 i; i < total; ++i) {
            address u = i < 8 ? h.users(i) : h.extra(i - 8);
            address up = pool.referrer(u);
            for (uint256 k; up != address(0); ++k) {
                assertTrue(up != u, "referral cycle");
                assertLt(k, total, "upline walk does not end");
                up = pool.referrer(up);
            }
            if (pool.passTier(u) != 0) {
                assertTrue(pool.isQualifiedReferrer(u), "pass holder not qualified");
                assertTrue(pool.canBeUpline(u), "pass holder not an upline");
            }
            if (pool.referrer(u) != address(0)) assertTrue(pool.referrerLocked(pool.referrer(u)), "upline not locked");
        }
    }
}
