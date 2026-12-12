// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {JetFiPool} from "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

contract AcceptanceMathTest is Test {
    JetFiPool private pool;
    address private user = makeAddr("user");
    address private lp = makeAddr("lp");
    address private mover = makeAddr("mover");

    // Эталон строится из входных сумм и времени, без котировок и чтения позиции.
    // left — ещё не заработано; scale — знаменатель при следующем доливе.
    struct Model {
        uint256 capital;
        uint256 left;
        uint256 scale;
        uint256 paid;
        uint256 accrued;
    }

    function setUp() public {
        vm.warp(20_000 days);
        TestToken token = new TestToken();
        pool = new JetFiPool(
            address(token), makeAddr("team"), 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18
        );
        address[3] memory users = [user, lp, mover];
        for (uint256 i; i < users.length; ++i) {
            token.mint(users[i], 1_000_000e18);
            vm.prank(users[i]);
            token.approve(address(pool), type(uint256).max);
        }
    }

    function _deposit(address who, uint256 amount) private {
        vm.prank(who);
        pool.deposit(amount, address(0));
    }

    function _ceil(uint256 a, uint256 b) private pure returns (uint256) {
        return a / b + (a % b == 0 ? 0 : 1);
    }

    // Вычитаем выбывшую долю, округлённую вверх, вместо округления остатка вниз.
    function _keep(uint256 value, uint256 removed, uint256 total) private pure returns (uint256) {
        return value - _ceil(value * removed, total);
    }

    function _cap(uint256 amount, uint8 epoch) private pure returns (uint256) {
        return amount * (15 - 3 * epoch) / 10;
    }

    function _check(Model memory m, uint256 otherCapital, uint8 epoch) private view {
        JetFiPool.Position memory p = pool.getPosition(user);
        assertEq(pool.epoch(), epoch);
        assertTrue(p.active && !p.capped);
        assertEq(p.principal, m.capital, "principal");
        assertEq(pool.totalActivePrincipal(), otherCapital + m.capital, "totalActivePrincipal");
        assertEq(p.paid, m.paid, "paid");
        assertEq(p.accrued, m.accrued, "accrued");
        assertEq(p.baseCap - p.paid - p.accrued, m.left, "remaining");
        assertEq(p.capLeft, m.scale, "capLeft");
        assertLe(m.left, m.scale);
    }

    // При 2,5% в сутки три часа дают ровно 1/320 без округления индекса.
    function _earn(Model memory m, uint256 ticks) private {
        assertEq(pool.cachedDailyRateBps(), 250);
        skip(ticks * 3 hours);
        uint256 earned = m.capital * ticks / 320;
        assertLt(earned, m.left);
        m.left -= earned;
        m.accrued += earned;
        assertEq(pool.pendingEarnings(user), m.accrued);
    }

    function _topUp(Model memory m, uint256 amount, uint8 epoch, uint256 other) private {
        if (m.capital != 0) m.capital = _keep(m.capital, m.scale - m.left, m.scale);
        m.capital += amount;
        m.left += _cap(amount, epoch);
        m.scale = m.left;
        _deposit(user, amount);
        _check(m, other, epoch);
    }

    function _reinvest(Model memory m, uint256 gross, uint8 epoch, uint256 other) private {
        uint256 net = _ceil(9 * gross, 10);
        uint256 target = _keep(m.capital, m.scale - m.left, m.scale) + net;
        uint256 added = _cap(net, epoch);
        m.capital += net;
        m.left += added;
        m.accrued -= gross;
        m.paid += gross;

        // Исходная шкала S подходит ровно при target*S <= N < (target+1)*S.
        // Вне интервала нужен минимальный целый S с target*S >= N.
        uint256 n = m.capital * m.left;
        m.scale += added;
        if (n < target * m.scale || n >= (target + 1) * m.scale) {
            m.scale = _ceil(n, target);
        }
        vm.prank(user);
        pool.reinvest();
        _check(m, other, epoch);
    }

    function _orders(uint256 a, uint256 b, uint256 t, uint8 from, uint8 to) private {
        uint256 fresh = bound(a, 1e18, 3_000e18);
        uint256 extra = bound(b, 1e18, 2_000e18);
        uint256 ticks = bound(t, 1, 287);
        // Запас 8 000 больше суммы обоих взносов и реинвеста даже при 287/320.
        uint256 background = (from == 2 || to == 2 ? 1_000_000e18 : 250_000e18) - 8_000e18;
        _deposit(lp, background);
        if (from > to) {
            _deposit(mover, 8_000e18);
            background += 8_000e18;
        }
        Model memory m;
        _topUp(m, fresh, from, background);
        if (from > to) {
            vm.prank(mover);
            pool.exit();
            background -= 8_000e18;
        } else if (from < to) {
            _deposit(mover, 8_000e18);
            background += 8_000e18;
        }
        _check(m, background, to);
        _earn(m, ticks);
        uint256 gross = m.accrued;
        uint256 oldScale = m.scale;
        uint256 oldLeft = m.left;
        uint256 snap = vm.snapshotState();

        _reinvest(m, gross, to, background);
        uint256 nominal = oldScale + _cap(_ceil(9 * gross, 10), to);
        if (from < to) assertLt(m.scale, nominal);
        if (from > to) assertGt(m.scale, nominal);
        _topUp(m, extra, to, background);
        _earn(m, 1);

        // Снимок откатывает состояние EVM, но не память эталона.
        assertTrue(vm.revertToStateAndDelete(snap));
        Model memory reverse = Model(fresh, oldLeft, oldScale, 0, gross);
        _topUp(reverse, extra, to, background);
        _reinvest(reverse, gross, to, background);
        assertEq(reverse.left, m.left + m.accrued);
        assertEq(reverse.scale, m.scale);
        assertLe(m.capital, reverse.capital);
        _earn(reverse, 1);
    }

    function testFuzz_Forward01(uint256 a, uint256 b, uint256 t) public {
        _orders(a, b, t, 0, 1);
    }

    function testFuzz_Forward12(uint256 a, uint256 b, uint256 t) public {
        _orders(a, b, t, 1, 2);
    }

    function testFuzz_Rollback10(uint256 a, uint256 b, uint256 t) public {
        _orders(a, b, t, 1, 0);
    }

    function testFuzz_Rollback21(uint256 a, uint256 b, uint256 t) public {
        _orders(a, b, t, 2, 1);
    }

    function testFuzz_SameEpochRounding(uint256 a, uint256 b, uint256 t) public {
        _orders(a, b, t, 0, 0);
    }

    function testFuzz_ProportionalWithdrawal(uint256 a, uint256 b, uint256 t, uint256 u) public {
        uint256 mature = bound(a, 1e18, 4_000e18);
        uint256 locked = bound(b, 1e18, 4_000e18);
        uint256 first = bound(t, 1, 32);
        uint256 other = 10_000e18;
        _deposit(lp, other);
        Model memory m;
        _topUp(m, mature, 0, other);
        _earn(m, first);
        _reinvest(m, m.accrued, 0, other);
        _earn(m, 240 - first);
        _topUp(m, locked, 0, other);
        _earn(m, bound(u, 1, 72));

        // Из работы выходит всё созревшее тело, а не только выплаченная часть.
        // Реинвест участвует в капитале, но не в знаменателе доли тела.
        uint256 body = mature + locked;
        m.capital = _keep(m.capital, mature, body);
        m.left = _keep(m.left, mature, body);
        m.scale = _keep(m.scale, mature, body);
        uint256 budget = pool.freeBalance() / 20;
        uint256 paidOut = mature < budget ? mature : budget;
        vm.prank(user);
        pool.withdrawPrincipal();
        _check(m, other, 0);
        JetFiPool.Position memory p = pool.getPosition(user);
        assertEq(p.principalWithdrawn, paidOut);
        assertEq(p.bodyQueued, mature - paidOut);
        assertEq(p.lockedBody, locked);

        // При малом остатке тела часть начислений не помещается под потолок 3x.
        uint256 limit = (3 * locked - m.capital) * 10 / 9;
        _reinvest(m, m.accrued < limit ? m.accrued : limit, 0, other);
        _topUp(m, mature, 0, other);
        _earn(m, 1);
    }
}
