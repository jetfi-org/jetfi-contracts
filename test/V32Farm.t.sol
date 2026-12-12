// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/JetFiPool.sol";
import {TestToken} from "./JetFiPool.t.sol";

/// v3.2 adversarial case (self-referral ladder): one operator runs 28
/// wallets of $2-6k, each the upline of the next, some with passes (mainnet prices), reinvests every
/// day for 30 days (referral paid out of the 10% reinvest fee), then withdraws the matured body,
/// claims what is left and cashes every referral credit (10% tax). Compared with the same money
/// without the ladder and with an honest single position. Deep pool (rate 2.5% all along), epoch 0.
contract V32FarmTest is Test {
    uint256 internal constant N = 28;
    uint256 internal constant PILOT = 25e18;
    uint256 internal constant CAPTAIN = 150e18;
    uint256 internal constant COMMANDER = 1_500e18;

    TestToken internal coin;
    JetFiPool internal pool;
    address internal team = makeAddr("team");
    address internal lp = makeAddr("lp");
    uint256 internal t;

    struct Result {
        int256 net;          // tokens out - tokens in, pass costs included
        uint256 deposited;
        uint256 passCost;
        uint256 reinvested;  // gross
        uint256 refFromDeposits;
        uint256 refFromReinvests;
        uint256 days_;       // until every body and earning is out
    }

    function _amount(uint256 i) internal pure returns (uint256) {
        return (2_000 + (uint256(keccak256(abi.encode("ladder", i))) % 4_001)) * 1e18; // $2,000..6,000
    }

    function _tier(uint256 i) internal pure returns (uint8) {
        if (i % 7 == 3) return 3; // Commander
        if (i % 5 == 1) return 2; // Captain
        if (i % 3 == 0) return 1; // Pilot
        return 0;
    }

    function _fresh() internal {
        t = 20_000 days + 1 hours; // each run starts on the same clock, before the pool is deployed
        vm.warp(t);
        coin = new TestToken();
        // mainnet-like parameters, epoch thresholds out of reach: every tranche gets the 150% cap
        pool = new JetFiPool(address(coin), team, 1e18, 50e18, 1e30, 2e30, 5_000e18, PILOT, CAPTAIN, COMMANDER);
        coin.mint(lp, 2_000_000e18);
        vm.startPrank(lp);
        coin.approve(address(pool), type(uint256).max);
        pool.deposit(2_000_000e18, address(0)); // deep pool, never claims
        vm.stopPrank();
    }

    function _wallet(uint256 i, uint256 funds) internal returns (address w) {
        w = makeAddr(string(abi.encodePacked("farm", vm.toString(i))));
        coin.mint(w, funds);
        vm.prank(w);
        coin.approve(address(pool), type(uint256).max);
    }

    /// ladder: wallets chained as uplines with passes; else independent wallets without passes.
    /// reinvest: daily reinvest for 30 days, else daily claims. single: one wallet with the sum.
    function _run(bool ladder, bool reinvest, bool single) internal returns (Result memory r) {
        _fresh();
        uint256 n = single ? 1 : N;
        address[] memory w = new address[](n);
        uint256[] memory start = new uint256[](n);
        uint256 total;
        for (uint256 i; i < N; ++i) total += _amount(i);
        for (uint256 i; i < n; ++i) {
            uint256 a = single ? total : _amount(i);
            uint8 tier = ladder ? _tier(i) : 0;
            uint256 price = tier == 3 ? COMMANDER : tier == 2 ? CAPTAIN : tier == 1 ? PILOT : 0;
            w[i] = _wallet(i, a + price);
            start[i] = a + price;
            r.passCost += price;
            r.deposited += a;
            if (tier != 0) { vm.prank(w[i]); pool.buyPass(tier); }
            vm.prank(w[i]);
            pool.deposit(a, ladder && i != 0 ? w[i - 1] : address(0));
        }
        for (uint256 i; i < n; ++i) r.refFromDeposits += pool.referralBalance(w[i]);

        for (uint256 d; d < 30; ++d) {
            t += 1 days; vm.warp(t);
            for (uint256 i; i < n; ++i) {
                vm.prank(w[i]);
                if (reinvest) pool.reinvest(); else pool.claim();
            }
        }
        for (uint256 i; i < n; ++i) r.reinvested += pool.getPosition(w[i]).reinvested;
        uint256 refs;
        for (uint256 i; i < n; ++i) refs += pool.referralBalance(w[i]);
        r.refFromReinvests = refs - r.refFromDeposits;

        // the body matured on day 30: withdraw it (daily budget), claim the rest, cash the referral
        bool open = true;
        while (open) {
            open = false;
            for (uint256 i; i < n; ++i) {
                if (!pool.getPosition(w[i]).active) continue;
                open = true;
                if (pool.principalOf(w[i]) != 0) { vm.prank(w[i]); try pool.withdrawPrincipal() {} catch {} }
                if (!pool.getPosition(w[i]).active) continue;
                vm.prank(w[i]);
                try pool.claim() {} catch {}
            }
            t += 1 days; vm.warp(t);
            ++r.days_;
            require(r.days_ < 400, "stuck");
        }
        for (uint256 i; i < n; ++i) {
            if (pool.referralBalance(w[i]) != 0) { vm.prank(w[i]); pool.withdrawReferral(); }
            r.net += int256(coin.balanceOf(w[i])) - int256(start[i]);
        }
    }

    function _log(string memory name, Result memory r) internal pure {
        console2.log(name);
        console2.log("  net (wei, pass cost included)", r.net);
        console2.log("  deposited / pass cost", r.deposited, r.passCost);
        console2.log("  reinvested / ref from deposits / ref from reinvests", r.reinvested, r.refFromDeposits, r.refFromReinvests);
    }

    function test_LadderFarmReinvestIsNetNegative() public {
        Result memory farm = _run(true, true, false);       // the ladder farm, daily reinvest
        Result memory plain = _run(false, true, false);     // same wallets and money, no ladder, no passes
        Result memory honest = _run(false, false, true);    // one honest wallet, daily claims, same total
        Result memory farmClaim = _run(true, false, false); // the ladder, but claiming daily instead
        _log("farm (ladder + passes, daily reinvest, body at day 30)", farm);
        _log("same wallets, no ladder, daily reinvest", plain);
        _log("honest single position, daily claims, body at day 30", honest);
        _log("ladder, daily claims instead of reinvest", farmClaim);

        // 1. The farm loses money in absolute terms.
        assertLt(farm.net, 0);
        // 2. It ends below an honest single position with the same money...
        assertLt(farm.net, honest.net);
        // ...and below the same ladder that simply claims: reinvesting through it never pays.
        assertLt(farm.net, farmClaim.net);
        // 3. The referral the ladder gets back from its own reinvests is <= 5% of them, while the
        //    reinvest fee is 10%: the reinvest leg alone is net negative by >= 5%.
        assertLe(farm.refFromReinvests, farm.reinvested * 500 / 10_000);
        assertGt(farm.refFromReinvests, 0);
        // 4. The ladder's whole edge over the same wallets without it is its referral credits after
        //    the 10% withdraw tax minus the passes: bounded by 14.4% of deposits + 4.5% of reinvests.
        int256 edge = farm.net - plain.net;
        assertLe(edge, int256((farm.deposited * 1_440 + farm.reinvested * 450) / 10_000));
    }
}
