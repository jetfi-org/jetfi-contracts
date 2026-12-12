// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// 18-decimals token, like BSC-USD on BNB Chain.
contract Usdt18 is TestToken {
    function decimals() external pure returns (uint8) { return 18; }
}

/// The other suites deploy with passes 50/250/1000; mainnet deploys with the planned constructor
/// values below (passes 25/150/1500). This suite runs pass prices and the 50/50 split, rank,
/// referral rates by pass tier, epoch thresholds and one full deposit -> claim -> exit flow with
/// exactly those values.
contract MainnetParamsTest is Test {
    uint256 internal constant MIN_DEPOSIT = 1e18;          // 1 USDT
    uint256 internal constant MIN_REF_DEPOSIT = 50e18;     // 50 USDT
    uint256 internal constant EPOCH1 = 250_000e18;         // 250,000 USDT
    uint256 internal constant EPOCH2 = 1_000_000e18;       // 1,000,000 USDT
    uint256 internal constant RANK_VOLUME = 5_000e18;      // 5,000 USDT
    uint256 internal constant PILOT = 25e18;               // 25 USDT
    uint256 internal constant CAPTAIN = 150e18;            // 150 USDT
    uint256 internal constant COMMANDER = 1_500e18;        // 1,500 USDT

    Usdt18 internal coin;
    JetFiPool internal pool;
    address internal team = makeAddr("team");
    uint256 internal t;

    function setUp() public {
        coin = new Usdt18();
        pool = new JetFiPool(
            address(coin), team, MIN_DEPOSIT, MIN_REF_DEPOSIT, EPOCH1, EPOCH2, RANK_VOLUME, PILOT, CAPTAIN, COMMANDER
        );
        t = 20_000 days + 1 hours; // 01:00 UTC
        vm.warp(t);
    }

    function _warp(uint256 dt) internal { t += dt; vm.warp(t); }

    function _user(string memory name) internal returns (address u) {
        u = makeAddr(name);
        coin.mint(u, 2_000_000e18);
        vm.prank(u);
        coin.approve(address(pool), type(uint256).max);
    }

    function _deposit(address u, uint256 amount, address upline) internal {
        vm.prank(u);
        pool.deposit(amount, upline);
    }

    function _reservesBacked() internal view {
        assertGe(coin.balanceOf(address(pool)), pool.pendingFees() + pool.pendingReferrals());
        assertEq(coin.balanceOf(address(pool)), pool.pendingFees() + pool.pendingReferrals() + pool.freeBalance());
    }

    function test_ConstructorValuesAndMinimum() public {
        assertEq(coin.decimals(), 18);
        assertEq(address(pool.token()), address(coin));
        assertEq(pool.feeRecipient(), team);
        assertEq(pool.minDeposit(), 1e18);
        assertEq(pool.minRefDeposit(), 50e18);
        assertEq(pool.epoch1Threshold(), 250_000e18);
        assertEq(pool.epoch2Threshold(), 1_000_000e18);
        assertEq(pool.rankVolume(), 5_000e18);
        assertEq(pool.passPrice(0), 0);
        assertEq(pool.passPrice(1), 25e18);
        assertEq(pool.passPrice(2), 150e18);
        assertEq(pool.passPrice(3), 1_500e18);
        vm.expectRevert(JetFiPool.BadPassTier.selector);
        pool.passPrice(4);
        assertEq(pool.epoch(), 0);
        assertEq(pool.dailyRateBps(), 250);

        address a = _user("a");
        vm.prank(a);
        vm.expectRevert(JetFiPool.BelowMinimum.selector);
        pool.deposit(1e18 - 1, address(0));
        _deposit(a, 1e18, address(0)); // 1 USDT is enough to open a position
        assertEq(pool.maxPayout(a), 1.5e18); // 150% ROI cap; the body is outside it
    }

    /// 25 / 150 / 1,500: purchase, upgrades pay the difference, gifts charge the payer; every payment
    /// is split exactly 50/50 between the pool's free balance and the team reserve.
    function test_PassPricesUpgradesGiftsAndSplit() public {
        address lp = _user("lp");
        _deposit(lp, 1_000e18, address(0)); // a pool to measure free balance against
        address a = _user("a");
        address b = _user("b");
        address giver = _user("giver");
        address r = _user("recipient");
        uint256 fees0 = pool.pendingFees();
        uint256 free0 = pool.freeBalance();
        uint256 life0 = pool.lifetimeDeposits();

        // a: Pilot, then Captain, then Commander. Paid in total = the Commander price.
        uint256[3] memory cost = [uint256(25e18), 125e18, 1_350e18];
        uint256 a0 = coin.balanceOf(a);
        for (uint8 tier = 1; tier <= 3; ++tier) {
            uint256 c = cost[tier - 1];
            uint256 fees = pool.pendingFees();
            uint256 free = pool.freeBalance();
            vm.expectEmit(true, false, false, true, address(pool));
            emit JetFiPool.PassPurchased(a, tier, c, c / 2, c / 2);
            vm.prank(a);
            pool.buyPass(tier);
            assertEq(pool.passTier(a), tier);
            assertEq(pool.pendingFees() - fees, c / 2);
            assertEq(pool.freeBalance() - free, c / 2);
        }
        assertEq(a0 - coin.balanceOf(a), 1_500e18);
        assertEq(cost[0] / 2, 12.5e18); // odd USDT amounts split without rounding (18 decimals)

        // b: Commander straight away, same 1,500 total.
        uint256 b0 = coin.balanceOf(b);
        vm.prank(b);
        pool.buyPass(3);
        assertEq(b0 - coin.balanceOf(b), 1_500e18);

        // Gift: the payer is charged, the recipient's balance does not move.
        uint256 g0 = coin.balanceOf(giver);
        uint256 r0 = coin.balanceOf(r);
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.PassPurchased(r, 2, 150e18, 75e18, 75e18);
        vm.expectEmit(true, true, false, true, address(pool));
        emit JetFiPool.PassGifted(r, giver, 2, 150e18);
        vm.prank(giver);
        pool.buyPassFor(r, 2);
        vm.prank(giver);
        pool.buyPassFor(r, 3); // gifted upgrade: the difference only
        assertEq(g0 - coin.balanceOf(giver), 1_500e18);
        assertEq(coin.balanceOf(r), r0);
        assertEq(pool.passTier(r), 3);
        assertFalse(pool.getPosition(r).active); // a pass is not a position

        // 3 x 1,500 paid: half to the team, half to the pool; not a deposit.
        assertEq(pool.pendingFees() - fees0, 2_250e18);
        assertEq(pool.freeBalance() - free0, 2_250e18);
        assertEq(pool.lifetimeDeposits(), life0);
        assertEq(pool.referralBalance(a) + pool.referralBalance(b) + pool.referralBalance(r), 0);

        // No downgrades, no re-buys, no unknown tiers.
        for (uint8 tier; tier <= 4; ++tier) {
            vm.prank(a);
            vm.expectRevert(JetFiPool.BadPassTier.selector);
            pool.buyPass(tier);
        }
        vm.prank(giver);
        vm.expectRevert(JetFiPool.BadPassTier.selector);
        pool.buyPassFor(r, 2);
        _reservesBacked();
    }

    /// Rank opens levels 3-5 at exactly 5,000 of first-line volume (or with any pass) and closes
    /// again when an exit takes volume back below it.
    function test_RankAtFiveThousandFirstLineVolume() public {
        address lp = _user("lp");
        _deposit(lp, 200_000e18, address(0)); // exits below fit the daily budget
        address leader = _user("leader");
        _deposit(leader, 50e18, address(0));
        address x = _user("x");
        address y = _user("y");
        _deposit(x, 4_000e18, leader);
        _deposit(y, 999e18, leader);
        assertEq(pool.firstLineVolume(leader), 4_999e18);
        assertFalse(pool.rankUnlocked(leader));
        assertEq(pool.referralBps(leader, 3), 0);
        _deposit(y, 1e18, address(0)); // 1 USDT minimum top-up reaches 5,000
        assertEq(pool.firstLineVolume(leader), 5_000e18);
        assertTrue(pool.rankUnlocked(leader));
        assertEq(pool.referralBps(leader, 3), 150);
        assertEq(pool.referralBps(leader, 4), 100);
        assertEq(pool.referralBps(leader, 5), 50);

        vm.prank(y);
        pool.exit(); // y's 1,000 leaves the team volume
        assertEq(pool.firstLineVolume(leader), 4_000e18);
        assertFalse(pool.rankUnlocked(leader));
        assertEq(pool.referralBps(leader, 3), 0);

        vm.prank(leader);
        pool.buyPass(1); // a 25 USDT Pilot pass opens levels 3-5 without the volume
        assertTrue(pool.rankUnlocked(leader));
        assertEq(pool.referralBps(leader, 5), 50);
    }

    /// Referral rates on a 1,000 deposit through a 5-level chain: 6/3 without rank; with Pilot (or
    /// rank) 1.5/1/0.5 on levels 3-5; Captain 8% and Commander 10% on level 1 only. Total <= 16%.
    function test_ReferralRatesByPassTier() public {
        address[5] memory c; // c[4] is L1 of the depositor, c[0] is L5
        for (uint256 i; i < 5; ++i) {
            c[i] = _user(string(abi.encodePacked("chain", vm.toString(i))));
            _deposit(c[i], 50e18, i == 0 ? address(0) : c[i - 1]); // exactly minRefDeposit: qualified
            assertTrue(pool.isQualifiedReferrer(c[i]));
        }
        address d = _user("depositor");

        uint256[5] memory b0;
        for (uint256 i; i < 5; ++i) b0[i] = pool.referralBalance(c[i]);
        _deposit(d, 1_000e18, c[4]);
        uint256[5] memory want = [uint256(0), 0, 0, 30e18, 60e18]; // no rank, no pass: L1 6%, L2 3%
        for (uint256 i; i < 5; ++i) assertEq(pool.referralBalance(c[i]) - b0[i], want[i]);

        // L1 Commander, L2 Captain (its pass raises only its own L1 rate), L3 Pilot, L4 Pilot,
        // L5 no pass but ranked by first-line volume.
        vm.prank(c[4]);
        pool.buyPass(3);
        vm.prank(c[3]);
        pool.buyPass(2);
        vm.prank(c[2]);
        pool.buyPass(1);
        vm.prank(c[1]);
        pool.buyPass(1);
        address v = _user("volume");
        _deposit(v, 4_950e18, c[0]); // c[0]: 50 (c[1]) + 4,950 = 5,000
        assertTrue(pool.rankUnlocked(c[0]));
        assertEq(pool.passTier(c[0]), 0);

        assertEq(pool.referralBps(c[4], 1), 1_000);
        assertEq(pool.referralBps(c[3], 1), 800);
        assertEq(pool.referralBps(c[3], 2), 300);
        assertEq(pool.referralBps(c[2], 1), 600);
        assertEq(pool.referralBps(c[2], 3), 150);
        assertEq(pool.referralBps(c[1], 4), 100);
        assertEq(pool.referralBps(c[0], 5), 50);

        for (uint256 i; i < 5; ++i) b0[i] = pool.referralBalance(c[i]);
        uint256 reserved = pool.pendingReferrals();
        _deposit(d, 1_000e18, address(0));
        want = [uint256(5e18), 10e18, 15e18, 30e18, 100e18]; // 0.5 / 1 / 1.5 / 3 / 10 = 16%
        for (uint256 i; i < 5; ++i) assertEq(pool.referralBalance(c[i]) - b0[i], want[i]);
        assertEq(pool.pendingReferrals() - reserved, 160e18);

        // Captain on level 1: 8%.
        address e = _user("e");
        uint256 c3 = pool.referralBalance(c[3]);
        _deposit(e, 1_000e18, c[3]);
        assertEq(pool.referralBalance(c[3]) - c3, 80e18);
        _reservesBacked();
    }

    /// minRefDeposit 50: a 49 USDT position can be chosen as upline but earns nothing; a 1 USDT
    /// top-up to 50 qualifies it. A pass holder without a position qualifies too.
    function test_MinRefDepositFifty() public {
        address up = _user("up");
        _deposit(up, 49e18, address(0));
        assertTrue(pool.canBeUpline(up));
        assertFalse(pool.isQualifiedReferrer(up));
        address a = _user("a");
        _deposit(a, 1_000e18, up);
        assertEq(pool.referralBalance(up), 0);
        _deposit(up, 1e18, address(0));
        assertTrue(pool.isQualifiedReferrer(up));
        _deposit(a, 1_000e18, address(0));
        assertEq(pool.referralBalance(up), 60e18);

        address partner = _user("partner");
        vm.prank(partner);
        pool.buyPass(1);
        assertTrue(pool.canBeUpline(partner));
        assertTrue(pool.isQualifiedReferrer(partner));
        address b = _user("b");
        _deposit(b, 1_000e18, partner);
        assertEq(pool.referralBalance(partner), 60e18);
    }

    /// Epochs switch at exactly 250,000 and 1,000,000 of net deposits: 150% / 120% / 90%.
    function test_EpochThresholdsExact() public {
        address a = _user("a");
        address b = _user("b");
        address c = _user("c");
        address d = _user("d");
        _deposit(a, 249_999e18, address(0));
        assertEq(pool.epoch(), 0);
        assertEq(pool.maxPayout(a), 374_998.5e18);
        _deposit(b, 1e18, address(0)); // reaches 250,000: this deposit already gets 120%
        assertEq(pool.epoch(), 1);
        assertEq(pool.maxPayout(b), 1.2e18);
        _deposit(c, 749_999e18, address(0));
        assertEq(pool.epoch(), 1);
        assertEq(pool.maxPayout(c), 899_998.8e18);
        _deposit(d, 1e18, address(0)); // reaches 1,000,000: 90%
        assertEq(pool.epoch(), 2);
        assertEq(pool.maxPayout(d), 0.9e18);
    }

    /// One full cycle with the mainnet values: deposit with an upline -> claim -> exit inside the
    /// 7-day window, then the upline withdraws its referral credit and the team collects its fees.
    function test_FullFlowDepositClaimExit() public {
        address lp = _user("lp");
        address up = _user("up");
        address alice = _user("alice");
        _deposit(lp, 100_000e18, address(0)); // liquidity: full rate, exit fits the budget
        _deposit(up, 100e18, address(0));
        uint256 aliceStart = coin.balanceOf(alice);
        uint256 fees0 = pool.pendingFees();

        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.Deposited(alice, 1_000e18, 50e18, 0);
        _deposit(alice, 1_000e18, up);
        assertEq(pool.pendingFees() - fees0, 50e18); // 5% entry fee
        assertEq(pool.referralBalance(up), 60e18); // 6% L1
        assertEq(pool.firstLineVolume(up), 1_000e18);
        assertEq(pool.maxPayout(alice), 1_500e18);
        assertEq(pool.cachedDailyRateBps(), 250);

        _warp(2 days);
        assertEq(pool.pendingEarnings(alice), 50e18); // 2 x 2.5% of 1,000
        fees0 = pool.pendingFees();
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.Claimed(alice, 50e18, 45e18, false);
        vm.prank(alice);
        pool.claim(); // 5% team + 5% stays in the pool
        assertEq(pool.pendingFees() - fees0, 2.5e18);

        _warp(1 days); // 25 more accrued: unclaimed earnings are forfeited by exit
        uint256 life0 = pool.lifetimeDeposits();
        fees0 = pool.pendingFees();
        // refund = 1,000 fresh - 50 claimed gross = 950; 10% team, 20% pool; 665 <= 800 - 45 cash cap.
        vm.expectEmit(true, false, false, true, address(pool));
        emit JetFiPool.Exited(alice, 950e18, 665e18, 95e18, 190e18);
        vm.prank(alice);
        pool.exit();
        assertFalse(pool.getPosition(alice).active);
        assertEq(pool.pendingFees() - fees0, 95e18);
        assertEq(life0 - pool.lifetimeDeposits(), 950e18);
        assertEq(pool.firstLineVolume(up), 50e18);
        assertEq(coin.balanceOf(alice) + 1_000e18 - aliceStart, 45e18 + 665e18); // lost 290 of 1,000

        uint256 up0 = coin.balanceOf(up);
        vm.prank(up);
        pool.withdrawReferral(); // 10% tax: 5% team, 5% pool
        assertEq(coin.balanceOf(up) - up0, 54e18);
        assertEq(pool.referralBalance(up), 0);
        assertEq(pool.pendingReferrals(), 0);

        // Team: 5% of 101,100 deposits + 2.5 claim fee + 95 exit fee + 3 referral tax.
        uint256 expectedFees = 5_055e18 + 2.5e18 + 95e18 + 3e18;
        assertEq(pool.pendingFees(), expectedFees);
        pool.withdrawFees();
        assertEq(coin.balanceOf(team), expectedFees);
        assertEq(pool.pendingFees(), 0);
        _reservesBacked();
    }
}
