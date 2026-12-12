// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {Action, InvariantActions} from "./InvariantActions.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// Stateful suite focused on the payout limits: 12 wallets (dust to whale), referral reserves,
/// warps across UTC midnights, claims / exits / express / afterburner / reinvest / top-ups, and
/// (v3) body withdrawals after the 30-day lock. Every successful claim, exit, body withdrawal and
/// (v3.2) reinvest is checked against the rule recomputed from the pre-state; v3.2 body buckets are
/// tracked by a ghost (locked bucket, unlockAt, queue).
contract LimitsHandler is InvariantActions {
    JetFiPool public pool;
    TestToken public coin;
    uint256 internal constant N = 12;
    uint256 internal constant BPS = 10_000;
    address[N] public users;
    uint256 public tnow;

    // ghosts
    mapping(address => uint256) public cycle;          // cycle counter per wallet
    mapping(address => uint256) public cycleCash;      // gross cash claimed in the current cycle
    mapping(address => uint256) public lastClaimTs;
    mapping(address => uint256) public lastClaimCycle;
    mapping(uint256 => uint256) public exitDayUsed;    // UTC day => exit outflow
    mapping(uint256 => uint256) public expressDayUsed; // UTC day => express extra
    uint256 public violations;
    uint256 public lastCode;
    // v3 body ghosts (per wallet, current cycle)
    mapping(address => uint256) public lastTopUp;      // last deposit / referral reinvest
    mapping(address => uint256) public bodyIn;         // fresh deposits + reinvested referral
    mapping(address => uint256) public bodyOut;        // gross body withdrawn
    mapping(address => uint256) public lastBodyTs;     // last withdrawPrincipal that paid
    // v3.2 bucket ghosts (per wallet, current cycle)
    mapping(address => uint256) public gLocked;        // locked bucket
    mapping(address => uint256) public gUnlock;        // its unlock time
    mapping(address => uint256) public gQueued;        // queued body not yet paid
    mapping(address => uint256) public gReinv;         // gross reinvested
    uint256 public nQueueOnly; uint256 public nReinvest; uint256 public nReinvestRef; uint256 public nTopUpQueued;
    uint256 public nBody; uint256 public nBodyPartial; uint256 public nBodyClosed; uint256 public nLocked;
    // v3.1 shared body budget: UTC day => budget fixed at its first body withdrawal, gross paid that day
    mapping(uint256 => uint256) public bodyDayBudget;
    mapping(uint256 => uint256) public bodyDayUsed;
    mapping(uint256 => bool) public bodyDayOpen;
    uint256 public nBodyBudgetCut; uint256 public nBodyExhausted; uint256 public nClaimsBudgetOut;

    // stats
    uint256 public nClaims; uint256 public nPartial; uint256 public nExpressExtra; uint256 public nExits;
    uint256 public nExitLimit; uint256 public nMidnights; uint256 public nCrossCycle; uint256 public nCompleted;

    constructor(JetFiPool p, TestToken c) {
        pool = p;
        coin = c;
        tnow = vm.getBlockTimestamp();
        for (uint256 i; i < N; ++i) {
            users[i] = address(uint160(0x7000 + i));
            coin.mint(users[i], 1e32);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
    }

    function _u(uint256 s) internal view returns (address) { return users[s % N]; }
    function _fail(uint256 code) internal { violations++; lastCode = code; }
    function _active(address u) internal view returns (bool) { return pool.getPosition(u).active; }
    function _paid(address u) internal view returns (uint256) { return pool.getPosition(u).paid; }
    function _baseCap(address u) internal view returns (uint256) { return pool.getPosition(u).baseCap; }
    function _today() internal view returns (uint256) { return tnow / 1 days; }

    // ── time ──
    function warp(uint32 dt) external {
        uint256 d0 = _today();
        tnow += bound(dt, 1, 30 hours);
        vm.warp(tnow);
        if (_today() != d0) nMidnights++;
    }
    function warpLong(uint32 dt) external {
        uint256 d0 = _today();
        tnow += bound(dt, 1 days, 20 days);
        vm.warp(tnow);
        if (_today() != d0) nMidnights++;
    }
    /// jump to a few seconds before or after the next UTC midnight
    function warpMidnight(uint16 s, bool before) external {
        uint256 m = (_today() + 1) * 1 days;
        uint256 off = bound(s, 0, 90);
        uint256 t = before ? m - 1 - off : m + off;
        if (t <= tnow) t = m + off;
        uint256 d0 = _today();
        tnow = t;
        vm.warp(tnow);
        if (_today() != d0) nMidnights++;
    }

    // ── actions ──
    function deposit(uint256 s, uint96 a, uint256 up) external {
        address u = _u(s);
        uint256 amt = s % 3 == 0 ? bound(a, 1e18, 500_000e18) : bound(a, 1e18, 5_000e18);
        address upl = up % 3 == 0 ? address(0) : _u(up);
        bool was = _active(u);
        bool queued = was && pool.getPosition(u).bodyQueued != 0;
        vm.prank(u);
        try pool.deposit(amt, upl) {
            _ok(Action.Deposit);
            if (queued) nTopUpQueued++; // v3.2: new money is welcome while a queue is paid out
            if (!was) _newCycle(u);
            _topUp(u, amt);
        } catch (bytes memory err) { _rejectDeposit(upl, err); }
    }

    function _newCycle(address u) internal {
        cycle[u]++;
        cycleCash[u] = 0;
        bodyIn[u] = 0;
        bodyOut[u] = 0;
        lastBodyTs[u] = 0;
        gLocked[u] = 0;
        gUnlock[u] = 0;
        gQueued[u] = 0;
        gReinv[u] = 0;
    }

    /// v3.2: a top-up joins the still-locked body; matured body stays outside the bucket.
    function _topUp(address u, uint256 amt) internal {
        bodyIn[u] += amt;
        lastTopUp[u] = tnow;
        gLocked[u] = tnow < gUnlock[u] ? gLocked[u] + amt : amt;
        gUnlock[u] = tnow + 30 days;
        JetFiPool.Position memory p = pool.getPosition(u);
        if (p.unlockAt != tnow + 30 days) _fail(21);  // the top-up restarts the lock of its bucket
        if (p.lockedBody != gLocked[u]) _fail(38);    // and only of the still-locked body
    }

    function _gLockedNow(address u) internal view returns (uint256) { return tnow < gUnlock[u] ? gLocked[u] : 0; }

    function withdrawBodyB(uint256 s) external { _withdrawBody(_u(s)); }
    function withdrawBody(uint256 s) external { _withdrawBody(_u(s)); }

    /// v3: body withdrawal, checked against the exact rule recomputed from the pre-state.
    /// v3.2: the call queues the whole matured body (ghost buckets), shrinks the position pro rata
    /// (exact principal; cap never inflated) and pays min(queue, 5% of free, budget left).
    function _withdrawBody(address u) internal {
        JetFiPool.Position memory p0 = pool.getPosition(u);
        uint256 body = pool.principalOf(u);
        uint256 free = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 tap0 = pool.totalActivePrincipal();
        uint256 life0 = pool.lifetimeDeposits();
        uint256 pend = pool.pendingEarnings(u);
        uint256 b = coin.balanceOf(u);
        uint256 today = _today();
        uint256 earning = body - p0.bodyQueued;
        uint256 matured = p0.active ? earning - _gLockedNow(u) : 0;
        // what is left of today's shared budget: fixed at the day's first paying body withdrawal
        uint256 left = bodyDayOpen[today] ? bodyDayBudget[today] - bodyDayUsed[today] : free * 500 / BPS;
        if (pool.bodyBudgetToday() != left) _fail(33);
        vm.prank(u);
        try pool.withdrawPrincipalChecked(0, type(uint256).max, type(uint256).max, true) {
            _ok(Action.WithdrawPrincipal);
            nBody++;
            JetFiPool.Position memory p1 = pool.getPosition(u);
            uint256 queue = p0.bodyQueued + matured;
            uint256 limit = free * 500 / BPS;
            uint256 expect = queue < limit ? queue : limit;
            if (expect != 0 && !bodyDayOpen[today]) { bodyDayOpen[today] = true; bodyDayBudget[today] = limit; }
            uint256 gross = body - pool.principalOf(u);
            uint256 net = coin.balanceOf(u) - b;
            if (expect > left) { expect = left; nBodyBudgetCut++; }
            if (gross != expect) _fail(22);                                   // min(queue, 5% of free, budget left)
            if (gross == 0) { nQueueOnly++; if (matured == 0) _fail(39); }  // pays 0 only when it queued
            bodyDayUsed[today] += gross;
            if (bodyDayUsed[today] > bodyDayBudget[today] && gross != 0) _fail(34); // the day's budget is never exceeded
            if (gross < queue) nBodyPartial++;
            uint256 fee = gross * 500 / BPS;
            uint256 kept = gross * 1000 / BPS;
            if (net != gross - fee - kept) _fail(23);                         // 15% fee, >= 85% to the user
            if (pool.pendingFees() - fees0 != fee) _fail(24);                 // 5% to the team, reserved
            if (free - pool.freeBalance() != net + fee) _fail(25);            // the pool keeps the other 10%
            if (matured != 0 && tnow < lastTopUp[u] + 30 days && _gLockedNow(u) == 0) _fail(26); // matured only by the lock
            if (lastBodyTs[u] != 0 && tnow < lastBodyTs[u] + 1 days) _fail(27); // once a day per position
            if (pool.lifetimeDeposits() != life0) _fail(28);                  // epochs do not step back
            // pro rata: principal x (earning - matured) / earning, out of the denominator unless capped
            uint256 keptP = matured == 0 ? p0.principal : p0.principal * (earning - matured) / earning;
            uint256 dTap = tap0 - pool.totalActivePrincipal();
            if (p1.active && p1.principal != keptP) _fail(29);
            if (p0.capped ? dTap != 0 : (dTap != p0.principal - keptP && dTap != p0.principal)) _fail(29); // (all of it if it caps)
            if (p1.active) {
                // caps never inflate: earned unchanged, cap and remaining cap per earning body never grow
                uint256 left0 = p0.baseCap - p0.paid - pend;
                uint256 pend1 = pool.pendingEarnings(u); // settled only when something was queued
                uint256 left1 = p1.baseCap - p1.paid - pend1;
                uint256 e1 = earning - matured;
                if (p1.baseCap > p0.baseCap) _fail(40);
                if (p1.paid + pend1 != p0.paid + pend) _fail(41);
                if (left1 * earning > left0 * e1) _fail(42);
                if (p1.lockedBody != p0.lockedBody) _fail(43);                // the locked bucket is untouched
            }
            gQueued[u] = queue - gross;
            if (gross != 0) lastBodyTs[u] = tnow;
            bodyOut[u] += gross;
            if (!_active(u)) {
                nBodyClosed++;
                if (gross != body || pend != 0) _fail(30); // closes only with the body out and nothing accrued
            }
        } catch (bytes memory err) {
            _reject(Action.WithdrawPrincipal, err);
            if (bytes4(err) == JetFiPool.StillLocked.selector) {
                nLocked++;
                if (matured != 0 || p0.bodyQueued != 0) _fail(31); // locked only while nothing matured or queued
            }
            if (bytes4(err) == JetFiPool.BodyBudgetExhausted.selector) {
                nBodyExhausted++;
                if (left != 0 || matured != 0) _fail(35); // reverts only with nothing left today and nothing to queue
            }
        }
    }

    function claimB(uint256 s) external { _claim(_u(s)); }
    function claimC(uint256 s) external { _claim(_u(s)); }
    function claim(uint256 s) external { _claim(_u(s)); }

    function _claim(address u) internal {
        uint256 free = pool.freeBalance();
        uint256 share = pool.expressShareBps(u);
        uint256 pend = pool.pendingEarnings(u);
        uint256 today = _today();
        uint256 used = pool.expressDay() == today ? pool.expressUsedToday() : 0;
        uint256 paid0 = _paid(u);
        uint256 b = coin.balanceOf(u);
        uint256 bodyLeft0 = pool.bodyBudgetLeft(); // stored: the view also moves with free balance before the day's first body call
        uint64 bodyDay0 = pool.bodyDay();
        vm.prank(u);
        try pool.claim() {
            _ok(Action.Claim);
            nClaims++;
            // v3.1: claims neither use nor wait for the body budget (the exact amount is checked below)
            if (pool.bodyBudgetLeft() != bodyLeft0 || pool.bodyDay() != bodyDay0) _fail(36);
            if (bodyLeft0 == 0 && bodyDay0 == today) nClaimsBudgetOut++;
            uint256 gross = _paid(u) - paid0;
            uint256 net = coin.balanceOf(u) - b;
            uint256 normal = free * 500 / BPS;
            uint256 boosted = free * (500 + 500 * share / BPS) / BPS;
            uint256 budget = (free + used) * 2000 / BPS;
            uint256 left = budget > used ? budget - used : 0;
            uint256 extraCap = boosted - normal < left ? boosted - normal : left;
            // per claim <= allowed limit (exactly min(own accrued, 5% + allowed extra))
            uint256 expect = pend < normal + (share == 0 ? 0 : extraCap) ? pend : normal + (share == 0 ? 0 : extraCap);
            if (gross != expect) _fail(1);
            if (gross > free * 1000 / BPS) _fail(2);
            if (gross < pend) nPartial++;
            if (net == 0 || net > gross) _fail(3);
            // express extra <= 20% daily budget, ghost == contract counter
            if (gross > normal) {
                nExpressExtra++;
                expressDayUsed[today] += gross - normal;
                if (gross - normal > left) _fail(4);
            }
            if (pool.expressDay() == today && pool.expressUsedToday() != expressDayUsed[today]) _fail(5);
            // v2.2: cooldown per wallet, across cycles too: >= 24h - 12h * share
            uint256 cd = 1 days - (12 hours * share) / BPS;
            if (lastClaimTs[u] != 0) {
                if (tnow < lastClaimTs[u] + cd) _fail(6);
                if (lastClaimCycle[u] != cycle[u]) nCrossCycle++; // claim in a new cycle, cooldown still held
            }
            if (pool.lastClaimAt(u) != tnow) _fail(6);
            if (!_active(u) && bodyIn[u] != bodyOut[u]) _fail(32); // closes only after the body is out
            lastClaimTs[u] = tnow;
            lastClaimCycle[u] = cycle[u];
            // cumulative cash per cycle <= cashPayoutCap (baseCap)
            cycleCash[u] += gross;
            if (cycleCash[u] > _baseCap(u)) _fail(7);
            if (!_active(u)) nCompleted++;
        } catch (bytes memory err) {
            _reject(Action.Claim, err);
            if (bytes4(err) == JetFiPool.BodyBudgetExhausted.selector) _fail(37);
        }
    }

    /// every wallet tries to pull its body in the same second (hammers the shared body budget)
    function bodyRush(uint256 s) external {
        for (uint256 i; i < N; ++i) _withdrawBody(_u(s % N + i));
        _claim(_u(s)); // and a claim right after the budget is gone
    }

    function exitB(uint256 s) external { _exit(_u(s)); }
    function exit(uint256 s) external { _exit(_u(s)); }

    function _exit(address u) internal {
        uint256 free = pool.freeBalance();
        uint256 today = _today();
        uint256 used = pool.exitDay() == today ? pool.exitUsedToday() : 0;
        uint256 fees0 = pool.pendingFees();
        uint256 b = coin.balanceOf(u);
        vm.prank(u);
        try pool.exit() {
            _ok(Action.Exit);
            nExits++;
            uint256 outflow = coin.balanceOf(u) - b + pool.pendingFees() - fees0;
            if (used + outflow > (free + used) * 500 / BPS) _fail(8);
            exitDayUsed[today] += outflow;
            if (pool.exitUsedToday() != exitDayUsed[today]) _fail(9);
            if (exitDayUsed[today] > (pool.freeBalance() + exitDayUsed[today]) * 500 / BPS) _fail(10);
            if (free - pool.freeBalance() != outflow) _fail(11); // exit takes exactly its outflow from free
            _newCycle(u);
        } catch (bytes memory err) {
            _reject(Action.Exit, err);
            if (bytes4(err) == JetFiPool.ExitLimit.selector) nExitLimit++;
        }
    }

    /// brand-new wallet: deposit and exit at once (hammers the shared exit budget)
    uint256 public nExtra;
    function roundTrip(uint96 a) external {
        if (nExtra >= 200) return;
        address u = address(uint160(0x9000 + nExtra++));
        coin.mint(u, 1e30);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
        uint256 amt = bound(a, 1e18, 60_000e18);
        vm.prank(u);
        try pool.deposit(amt, address(0)) {
            _ok(Action.Deposit);
            _newCycle(u);
            _topUp(u, amt);
        } catch (bytes memory err) { _rejectDeposit(address(0), err); return; }
        _exit(u);
    }

    /// v3: brand-new wallet deposits, waits out the lock (claiming daily), then withdraws the body
    /// day by day: hammers the per-position limit and the lock boundary.
    uint256 public nTrip;
    function lockTrip(uint96 a, uint8 extraDays) external {
        if (nTrip >= 40) return;
        address u = address(uint160(0xB000 + nTrip++));
        trips.push(u);
        coin.mint(u, 1e30);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
        uint256 amt = bound(a, 1e18, 200_000e18);
        vm.prank(u);
        try pool.deposit(amt, address(0)) {
            _ok(Action.Deposit);
            _newCycle(u);
            _topUp(u, amt);
        } catch (bytes memory err) { _rejectDeposit(address(0), err); return; }
        tnow += 30 days - 1;
        vm.warp(tnow);
        _withdrawBody(u); // one second early: StillLocked
        tnow += 1;
        vm.warp(tnow);
        uint256 n = bound(extraDays, 1, 6);
        for (uint256 i; i < n; ++i) {
            _withdrawBody(u);
            _withdrawBody(u); // same day: WithdrawCooldown
            _claim(u);
            tnow += 1 days;
            vm.warp(tnow);
        }
    }
    address[] public trips;
    function tripsLen() external view returns (uint256) { return trips.length; }
    /// buy (or renew) express and claim right away
    function expressClaim(uint256 s) external {
        address u = _u(s);
        vm.prank(u);
        try pool.buyExpress() { _ok(Action.Express); }
        catch (bytes memory err) { _reject(Action.Express, err); }
        _claim(u);
    }

    /// every wallet buys express and claims in the same second (hammers the express budget)
    function expressBurst(uint256 s) external {
        for (uint256 i; i < N; ++i) {
            address u = _u(s % N + i);
            vm.prank(u);
            try pool.buyExpress() { _ok(Action.Express); }
            catch (bytes memory err) { _reject(Action.Express, err); }
            _claim(u);
        }
    }

    function express(uint256 s) external {
        vm.prank(_u(s));
        try pool.buyExpress() { _ok(Action.Express); }
        catch (bytes memory err) { _reject(Action.Express, err); }
    }
    function afterburner(uint256 s) external {
        vm.prank(_u(s));
        try pool.buyAfterburner() { _ok(Action.Afterburner); }
        catch (bytes memory err) { _reject(Action.Afterburner, err); }
    }
    function reinvestB(uint256 s) external { _reinvest(_u(s)); }
    function reinvest(uint256 s) external { _reinvest(_u(s)); }

    /// v3.2: reinvest takes exactly min(accrued, room under 3x earning body / 0.9, free); team fee
    /// exactly 5%, referral <= 5% (< the 10% fee), the cap grows by net x epoch cap only, no rescale.
    function _reinvest(address u) internal {
        JetFiPool.Position memory p0 = pool.getPosition(u);
        uint256 pend = pool.pendingEarnings(u);
        uint256 free = pool.freeBalance();
        uint256 fees0 = pool.pendingFees();
        uint256 refs0 = pool.pendingReferrals();
        uint256 life0 = pool.lifetimeDeposits();
        uint256 earningBody = pool.principalOf(u) - p0.bodyQueued;
        bool capped = p0.capped || p0.paid + pend >= p0.baseCap;
        uint256 principal = capped ? 0 : p0.principal;
        uint256 ceiling = earningBody * 3;
        vm.prank(u);
        try pool.reinvest() {
            _ok(Action.Reinvest);
            nReinvest++;
            JetFiPool.Position memory p1 = pool.getPosition(u);
            uint256 amount = p1.reinvested - p0.reinvested;
            uint256 expect = ceiling > principal ? (ceiling - principal) * BPS / (BPS - 1000) : 0;
            if (expect > pend) expect = pend;
            if (expect > free) expect = free;
            if (amount != expect || amount == 0) _fail(44);
            uint256 net = amount - amount * 1000 / BPS;
            uint256 team = pool.pendingFees() - fees0;
            uint256 refs = pool.pendingReferrals() - refs0;
            if (refs != 0) nReinvestRef++;
            if (team != amount * 500 / BPS) _fail(45);
            if (refs * BPS > amount * 500) _fail(46);                          // <= 5%: strictly below the fee
            if (free - pool.freeBalance() != team + refs) _fail(47);           // the rest of the fee stays free
            if (pool.lifetimeDeposits() - life0 != amount) _fail(48);         // turnover for epochs
            if (p1.principal != principal + net) _fail(49);                    // no rescale; capped part dropped
            if (p1.baseCap != p0.baseCap + net * pool.capBps(pool.epoch()) / BPS) _fail(50);
            if (p1.paid + p1.accrued != p0.paid + pend) _fail(51);
            if (p1.principal > earningBody * 3) _fail(52);
            if (pool.principalOf(u) != bodyIn[u] - bodyOut[u]) _fail(53);    // reinvest is not body
            gReinv[u] += amount;
        } catch (bytes memory err) { _reject(Action.Reinvest, err); }
    }
    function wref(uint256 s) external {
        vm.prank(_u(s));
        try pool.withdrawReferral() { _ok(Action.WithdrawReferral); }
        catch (bytes memory err) { _reject(Action.WithdrawReferral, err); }
    }
    function rref(uint256 s) external {
        address u = _u(s);
        bool was = _active(u);
        uint256 amt = pool.referralBalance(u);
        vm.prank(u);
        try pool.reinvestReferral() {
            _ok(Action.ReinvestReferral);
            if (!was) _newCycle(u);
            _topUp(u, amt);
        } catch (bytes memory err) { _reject(Action.ReinvestReferral, err); }
    }
    function fees() external {
        try pool.withdrawFees() { _ok(Action.Fees); }
        catch (bytes memory err) { _reject(Action.Fees, err); }
    }
    function poke(uint256 s) external {
        try pool.poke(_u(s)) { _ok(Action.Poke); }
        catch (bytes memory err) { _reject(Action.Poke, err); }
    }
}

contract LimitsInvariant is Test {
    TestToken internal coin;
    JetFiPool internal pool;
    LimitsHandler internal h;

    function setUp() public {
        vm.warp(1_800_000_000);
        coin = new TestToken();
        pool = new JetFiPool(address(coin), address(0xFEE), 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18);
        h = new LimitsHandler(pool, coin);
        targetContract(address(h));
    }

    function test_actionCoverage() public {
        h.deposit(1, 1_000e18, 0);
        h.deposit(0, 100_000e18, 1);
        h.rref(1);
        h.deposit(3, 10_000e18, 1);
        h.wref(1);
        h.roundTrip(100e18);
        h.roundTrip(60_000e18);
        h.withdrawBody(0); // StillLocked
        h.afterburner(3);
        h.warpLong(20 days);
        h.reinvest(3);
        h.expressClaim(0);
        h.warpLong(10 days);
        h.poke(0);
        h.withdrawBody(0); // крупная позиция выбирает весь бюджет
        h.withdrawBody(3); // только очередь, с явным согласием на нулевую выплату
        h.withdrawBody(3); // больше нечего поставить в очередь: BodyBudgetExhausted
        h.claim(0);
        h.deposit(3, 100e18, 0);
        h.fees();
        invariant_limits();
        h.reportActions(false, true);
        assertGt(h.nExitLimit(), 0, "exit limit");
        assertGt(h.nReinvestRef(), 0, "reinvest referral");
        assertGt(h.nExpressExtra(), 0, "express extra");
        assertGt(h.nPartial(), 0, "partial claim");
        assertGt(h.nLocked(), 0, "lock");
        assertGt(h.nBodyPartial(), 0, "partial body");
        assertGt(h.nBodyBudgetCut(), 0, "daily budget");
        assertGt(h.nQueueOnly(), 0, "queue only");
        assertGt(h.nBodyExhausted(), 0, "budget exhausted");
        assertGt(h.nClaimsBudgetOut(), 0, "claim after budget exhausted");
        assertGt(h.nTopUpQueued(), 0, "top-up while queued");
    }

    function invariant_limits() public view {
        h.assertNoUnexpected();
        assertEq(h.lastCode(), 0, "handler violation code");
        uint256 bal = coin.balanceOf(address(pool));
        assertLe(pool.pendingFees() + pool.pendingReferrals(), bal, "reserves > balance");
        assertEq(bal, pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance(), "accounting identity");
        uint256 today = block.timestamp / 1 days;
        if (pool.exitDay() == today) assertEq(pool.exitUsedToday(), h.exitDayUsed(today), "exit budget desync");
        if (pool.expressDay() == today) assertEq(pool.expressUsedToday(), h.expressDayUsed(today), "express budget desync");
        if (pool.bodyDay() == today) {
            assertEq(pool.bodyBudgetLeft(), h.bodyDayBudget(today) - h.bodyDayUsed(today), "body budget desync");
            assertLe(h.bodyDayUsed(today), h.bodyDayBudget(today), "body budget exceeded");
        }
        uint256 sumActive;
        uint256 total = 12 + h.tripsLen();
        for (uint256 i; i < total; ++i) {
            address u = i < 12 ? h.users(i) : h.trips(i - 12);
            JetFiPool.Position memory p = pool.getPosition(u);
            if (!p.active) {
                assertEq(pool.principalOf(u), 0, "body left in a closed cycle");
                assertEq(pool.pendingEarnings(u), 0, "earnings left in a closed cycle");
                continue;
            }
            if (!p.capped) sumActive += p.principal;
            if (i < 12) {
                assertLe(p.claimed, pool.cashPayoutCap(u), "cash > cashPayoutCap");
                assertEq(p.claimed, h.cycleCash(u), "cycle cash ghost");
            }
            // v3 body: ghost of what went in and out and the lock; v3.2 buckets and reinvest
            assertLe(p.principalWithdrawn, p.freshDeposited + p.refReinvested, "body overdrawn");
            assertEq(pool.principalOf(u), h.bodyIn(u) - h.bodyOut(u), "body ghost");
            assertEq(pool.principalOf(u), p.freshDeposited + p.refReinvested - p.principalWithdrawn, "body identity");
            assertEq(p.unlockAt, h.lastTopUp(u) + 30 days, "unlockAt ghost");
            assertEq(p.unlockAt, h.gUnlock(u), "bucket unlock ghost");
            assertEq(p.lockedBody, h.gLocked(u), "locked bucket ghost");
            assertEq(p.bodyQueued, h.gQueued(u), "queue ghost");
            assertEq(p.reinvested, h.gReinv(u), "reinvested ghost");
            (uint256 locked, uint256 matured, uint256 queued,) = pool.bodyBuckets(u);
            assertEq(locked + matured + queued, pool.principalOf(u), "buckets != body");
            assertEq(queued, p.bodyQueued, "queued view");
            uint256 earningBody = pool.principalOf(u) - p.bodyQueued;
            if (block.timestamp < p.unlockAt) {
                assertEq(locked, p.lockedBody, "locked view");
                assertLe(p.lockedBody, earningBody, "locked bucket > earning body");
            } else {
                assertEq(locked, 0, "matured bucket still locked");
            }
            assertLe(p.principal, earningBody * 3, "earning principal > 3x earning body");
            if (earningBody == 0) assertEq(p.principal, 0, "earns without a body");
            assertLe(p.paid + p.accrued, p.baseCap, "over cap");
            if (!p.capped) assertLe(p.baseCap - p.paid - p.accrued, p.capLeft, "remaining cap > capLeft");
            if (pool.passTier(u) == 0 && earningBody < pool.minRefDeposit()) {
                assertFalse(pool.isQualifiedReferrer(u), "qualifies without an earning body");
            }
        }
        // roundTrip wallets that could not exit stay active: count their principal too
        for (uint256 i; i < h.nExtra(); ++i) {
            JetFiPool.Position memory p = pool.getPosition(address(uint160(0x9000 + i)));
            if (p.active && !p.capped) sumActive += p.principal;
        }
        assertEq(sumActive, pool.totalActivePrincipal(), "totalActivePrincipal drift");
    }

    function afterInvariant() public view {
        h.reportActions(false, false);
        console2.log("claims", h.nClaims(), "partial", h.nPartial());
        console2.log("express extra claims", h.nExpressExtra(), "completed", h.nCompleted());
        console2.log("exits", h.nExits(), "ExitLimit reverts", h.nExitLimit());
        console2.log("midnights", h.nMidnights(), "claims in a new cycle (cooldown held)", h.nCrossCycle());
        console2.log("body withdrawals", h.nBody(), "partial", h.nBodyPartial());
        console2.log("cycles closed by the body", h.nBodyClosed(), "StillLocked", h.nLocked());
        console2.log("body cut by the daily budget", h.nBodyBudgetCut(), "BodyBudgetExhausted", h.nBodyExhausted());
        console2.log("claims with the body budget used up", h.nClaimsBudgetOut());
        console2.log("queue-only body calls", h.nQueueOnly(), "top-ups while queued", h.nTopUpQueued());
        console2.log("reinvests", h.nReinvest(), "with referral", h.nReinvestRef());
    }
}
