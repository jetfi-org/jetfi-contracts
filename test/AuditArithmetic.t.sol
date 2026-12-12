// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {JetFiPool} from "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

contract AuditArithmeticTest is Test {
    TestToken private coin;
    JetFiPool private pool;
    address private alice = makeAddr("alice");
    address private lp = makeAddr("lp");
    address private mover = makeAddr("mover");

    function setUp() public {
        vm.warp(20_000 days);
        coin = new TestToken();
        pool = new JetFiPool(
            address(coin), makeAddr("team"), 1e18, 50e18, 250_000e18, 1_000_000e18, 5_000e18, 50e18, 250e18, 1_000e18
        );
        address[3] memory users = [alice, lp, mover];
        for (uint256 i; i < users.length; ++i) {
            coin.mint(users[i], 1_000_000e18);
            vm.prank(users[i]);
            coin.approve(address(pool), type(uint256).max);
        }
    }

    function _deposit(address user, uint256 amount) private {
        vm.prank(user);
        pool.deposit(amount, address(0));
    }

    // JF-04. Один снимок, один кошелёк. Сравниваем исполнение, не только котировки.
    struct Result {
        uint256 principal;
        uint256 baseCap;
        uint256 capLeft;
        uint256 laterEarnings;
    }

    function _runOrder(bool reinvestFirst, uint8 epoch, uint256 gross) private returns (Result memory r) {
        JetFiPool.Position memory before_ = pool.getPosition(alice);
        uint256 active = pool.totalActivePrincipal();
        uint256 time = vm.getBlockTimestamp();
        assertEq(pool.epoch(), epoch);
        for (uint256 i; i < 2; ++i) {
            if ((i == 0) == reinvestFirst) {
                assertGt(pool.freeBalance(), gross);
                assertEq(pool.pendingEarnings(alice), gross);
                vm.prank(alice);
                pool.reinvest();
            } else {
                _deposit(alice, 1_000e18);
            }
            // Обе операции обновляют эпоху ДО назначения лимита транша.
            assertEq(pool.epoch(), epoch);
            assertEq(pool.lastCheckpoint(), time);
        }
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertEq(p.reinvested - before_.reinvested, gross);
        assertEq(p.paid - before_.paid, gross);
        assertEq(p.accrued, 0);
        assertEq(p.freshDeposited - before_.freshDeposited, 1_000e18);
        assertEq(pool.totalActivePrincipal(), active - before_.principal + p.principal);
        assertEq(p.capLeft, p.baseCap - p.paid);
        assertEq(pool.cachedDailyRateBps(), 250);
        skip(4 days);
        r = Result(p.principal, p.baseCap, p.capLeft, pool.pendingEarnings(alice));
        assertEq(r.laterEarnings, p.principal / 10);
    }

    function _bothOrders(uint8 epoch, uint256 gross) private returns (Result memory rt, Result memory tr) {
        uint256 snap = vm.snapshotState();
        rt = _runOrder(true, epoch, gross);
        assertTrue(vm.revertToStateAndDelete(snap));
        tr = _runOrder(false, epoch, gross);
        assertEq(rt.baseCap, tr.baseCap);
        assertEq(rt.capLeft, tr.capLeft);
    }

    function test_JF04_RollbackNoOrderBonus() public {
        _deposit(lp, 245_000e18);
        _deposit(mover, 5_000e18);
        _deposit(alice, 1_000e18);
        assertEq(pool.epoch(), 1);
        assertEq(pool.maxPayout(alice), 1_200e18);
        vm.prank(mover);
        pool.exit();
        assertEq(pool.epoch(), 0);
        skip(20 days);

        // Старый лимит 120%, новые 150%. Раньше ограничение знаменателя добавляло 30 токенов капитала.
        (Result memory rt, Result memory tr) = _bothOrders(0, 500e18);
        assertEq(tr.baseCap, 3_375e18);
        assertEq(tr.principal, 1_450e18 + uint256(1_000e18) * 700 / 1_200);
        assertEq(rt.principal, tr.principal - 1);
        assertEq(rt.laterEarnings, tr.laterEarnings);
    }

    function test_JF04_ForwardEpochExactRounding() public {
        _deposit(lp, 245_000e18);
        _deposit(alice, 1_000e18);
        assertEq(pool.epoch(), 0);
        skip(12 days);
        _deposit(mover, 5_000e18);

        // 300 gross → 270 net. Округление знаменателя вверх, затем principal вниз.
        (Result memory rt, Result memory tr) = _bothOrders(1, 300e18);
        assertEq(tr.baseCap, 3_024e18);
        assertEq(tr.principal, 2_070e18);
        assertEq(rt.principal, tr.principal - 1);
        assertEq(rt.laterEarnings, tr.laterEarnings - 1);
    }

    function test_JF04_PartialWithdrawalWithQueueAndLockedBody() public {
        _deposit(lp, 10_000e18);
        _deposit(alice, 1_000e18);
        skip(30 days);
        _deposit(alice, 1_000e18);
        skip(4 days);
        vm.prank(alice);
        pool.withdrawPrincipal();

        // Выбыли из работы все созревшие 1 000, хотя выплачено только 570 gross.
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertEq(p.principalWithdrawn, 570e18);
        assertEq(p.bodyQueued, 430e18);
        assertEq(p.lockedBody, 1_000e18);
        assertEq(p.principal, 750e18);
        assertEq(p.capLeft, 1_125e18);
        assertEq(p.accrued, 900e18);
        assertEq(p.baseCap - p.accrued, 1_050e18);

        (Result memory rt, Result memory tr) = _bothOrders(0, 900e18);
        assertEq(tr.baseCap, 4_665e18);
        assertEq(tr.principal, 2_510e18);
        assertEq(rt.principal, tr.principal);
        assertEq(rt.laterEarnings, tr.laterEarnings);
    }

    // JF-08. Комиссии округляются порознь. Потолок учитывает чистые клеймы, база — валовые.
    function _checkExit(bool capped) private {
        JetFiPool.Position memory p = pool.getPosition(alice);
        uint256 r = p.freshDeposited + p.reinvested - p.claimed;
        uint256 raw = r - r / 10 - r / 5;
        uint256 ceiling = p.freshDeposited * 4 / 5;
        uint256 room = ceiling > p.claimedNet ? ceiling - p.claimedNet : 0;
        assertEq(raw > room, capped);
        uint256 net = capped ? room : raw;
        uint256 team = capped ? net / 7 : r / 10;
        uint256 balance = coin.balanceOf(alice);
        uint256 fees = pool.pendingFees();
        uint256 free = pool.freeBalance();
        uint256 turnover = pool.lifetimeDeposits();
        vm.prank(alice);
        pool.exit();
        assertEq(coin.balanceOf(alice) - balance, net);
        assertEq(pool.pendingFees() - fees, team);
        assertEq(free - pool.freeBalance(), net + team);
        assertEq(pool.exitUsedToday(), net + team);
        assertEq(turnover - pool.lifetimeDeposits(), r);
        assertLe(p.claimedNet + net, ceiling);
    }

    function test_JF08_AllRefundResidues() public {
        _deposit(lp, 100_000e18);
        for (uint256 i; i < 10; ++i) {
            uint256 snap = vm.snapshotState();
            // При i = 9 получатель получает на 2 минимальные единицы больше floor(7r/10).
            _deposit(alice, 1_000e18 + i);
            _checkExit(false);
            assertTrue(vm.revertToStateAndDelete(snap));
        }
    }

    function testFuzz_JF08_ClaimAndReinvestWithSeparateCeiling(uint256 fresh, bool capped) public {
        _deposit(lp, 100_000e18);
        _deposit(alice, bound(fresh, 100e18, 2_000e18));
        skip(capped ? 6 days : 2 days);
        vm.prank(alice);
        pool.reinvest();
        skip(1 days);
        vm.prank(alice);
        pool.claim();
        JetFiPool.Position memory p = pool.getPosition(alice);
        assertGt(p.reinvested, 0);
        assertGt(p.claimed, p.claimedNet);
        assertGt(p.claimedNet, 0);
        _checkExit(capped);
    }
}
