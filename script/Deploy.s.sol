// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../contracts/JetFiPool.sol";

/// @notice BNB Chain mainnet only. The dry run and the broadcast go through the same checks.
contract Deploy is Script {
    struct Params {
        address token;
        address feeRecipient;
        uint256 minDeposit;
        uint256 minRefDeposit;
        uint256 epoch1Threshold;
        uint256 epoch2Threshold;
        uint256 rankVolume;
        uint256 pilotPrice;
        uint256 captainPrice;
        uint256 commanderPrice;
    }

    // Independent release list, never generated from .env; check-deployment.sh reads the same list.
    // The zero fee recipient blocks the deploy until the whole list is approved (JF-01).
    function _approved() internal pure returns (Params memory) {
        return Params({
            token: 0x55d398326f99059fF775485246999027B3197955,
            feeRecipient: 0x0000000000000000000000000000000000000000,
            minDeposit: 1e18,
            minRefDeposit: 50e18,
            epoch1Threshold: 250_000e18,
            epoch2Threshold: 1_000_000e18,
            rankVolume: 5_000e18,
            pilotPrice: 25e18,
            captainPrice: 150e18,
            commanderPrice: 1_500e18
        });
    }

    function _check(Params memory p, Params memory approved) internal view {
        require(block.chainid == 56 && vm.envUint("JETFI_CHAIN_ID") == 56, "Deploy: BSC chain 56 required");
        require(p.token == 0x55d398326f99059fF775485246999027B3197955, "Deploy: BSC-USD required");
        require(approved.feeRecipient != address(0), "Deploy: feeRecipient not approved");
        require(keccak256(abi.encode(p)) == keccak256(abi.encode(approved)), "Deploy: unapproved constructor args");
        require(p.token.code.length != 0, "Deploy: token has no code");
        (bool ok, bytes memory ret) = p.token.staticcall(abi.encodeWithSignature("decimals()"));
        require(
            vm.envUint("JETFI_TOKEN_DECIMALS") == 18 && ok && ret.length == 32 && abi.decode(ret, (uint256)) == 18,
            "Deploy: token decimals mismatch"
        );
        require(p.minDeposit != 0 && p.minRefDeposit >= p.minDeposit, "Deploy: invalid minimum deposits");
        require(p.epoch1Threshold != 0 && p.epoch2Threshold > p.epoch1Threshold, "Deploy: invalid epochs");
        require(p.rankVolume >= p.minRefDeposit, "Deploy: invalid rank volume");
        require(
            p.pilotPrice != 0 && p.captainPrice > p.pilotPrice && p.commanderPrice > p.captainPrice,
            "Deploy: invalid pass prices"
        );
    }

    function _readEnv() internal view returns (Params memory p) {
        p.token = vm.envAddress("JETFI_TOKEN");
        p.feeRecipient = vm.envAddress("JETFI_FEE_RECIPIENT");
        p.minDeposit = vm.envUint("JETFI_MIN_DEPOSIT");
        p.minRefDeposit = vm.envUint("JETFI_MIN_REF_DEPOSIT");
        p.epoch1Threshold = vm.envUint("JETFI_EPOCH1");
        p.epoch2Threshold = vm.envUint("JETFI_EPOCH2");
        p.rankVolume = vm.envUint("JETFI_RANK_VOLUME");
        p.pilotPrice = vm.envUint("JETFI_PASS_PILOT");
        p.captainPrice = vm.envUint("JETFI_PASS_CAPTAIN");
        p.commanderPrice = vm.envUint("JETFI_PASS_COMMANDER");
    }

    function run() external returns (JetFiPool pool) {
        Params memory p = _readEnv();
        _check(p, _approved());

        console.log("chainId      ", block.chainid);
        console.log("token        ", p.token);
        console.log("feeRecipient ", p.feeRecipient, p.feeRecipient.code.length != 0 ? "(contract)" : "(EOA)");
        console.log("minDeposit   ", p.minDeposit);
        console.log("minRefDeposit", p.minRefDeposit);
        console.log("epoch1       ", p.epoch1Threshold);
        console.log("epoch2       ", p.epoch2Threshold);
        console.log("rankVolume   ", p.rankVolume);
        console.log("passes       ", p.pilotPrice, p.captainPrice, p.commanderPrice);

        vm.startBroadcast();
        pool = new JetFiPool(
            p.token,
            p.feeRecipient,
            p.minDeposit,
            p.minRefDeposit,
            p.epoch1Threshold,
            p.epoch2Threshold,
            p.rankVolume,
            p.pilotPrice,
            p.captainPrice,
            p.commanderPrice
        );
        vm.stopBroadcast();

        console.log("POOL", address(pool));
        console.log("TOKEN", p.token);
        console.log("FEE_RECIPIENT", p.feeRecipient);
    }
}
