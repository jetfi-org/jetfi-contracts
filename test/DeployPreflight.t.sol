// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Deploy} from "../script/Deploy.s.sol";

// Только чтение параметров и preflight. Нет run(), broadcast и создания пула в тестах.
contract DeployPreflightTest is Deploy {
    address constant TOKEN = 0x55d398326f99059fF775485246999027B3197955;
    address constant FIXTURE = address(0x1234);

    // vm.setEnv меняет окружение всего процесса: варианты должны идти последовательно.
    function test_Preflight() public {
        _setEnv();
        _releaseBlockedUntilApproval();
        this.checkFixture();
        _everyConstructorArgumentIsBound();
        _decimalsAndCode();
        _chainCannotBeConfiguredAway();
        vm.setEnv("JETFI_CHAIN_ID", "56");
    }

    function _setEnv() private {
        vm.chainId(56);
        vm.setEnv("JETFI_CHAIN_ID", "56");
        vm.setEnv("JETFI_TOKEN_DECIMALS", "18");
        vm.setEnv("JETFI_TOKEN", vm.toString(TOKEN));
        vm.setEnv("JETFI_FEE_RECIPIENT", vm.toString(FIXTURE));
        vm.setEnv("JETFI_MIN_DEPOSIT", vm.toString(uint256(1e18)));
        vm.setEnv("JETFI_MIN_REF_DEPOSIT", vm.toString(uint256(50e18)));
        vm.setEnv("JETFI_EPOCH1", vm.toString(uint256(250_000e18)));
        vm.setEnv("JETFI_EPOCH2", vm.toString(uint256(1_000_000e18)));
        vm.setEnv("JETFI_RANK_VOLUME", vm.toString(uint256(5_000e18)));
        vm.setEnv("JETFI_PASS_PILOT", vm.toString(uint256(25e18)));
        vm.setEnv("JETFI_PASS_CAPTAIN", vm.toString(uint256(150e18)));
        vm.setEnv("JETFI_PASS_COMMANDER", vm.toString(uint256(1_500e18)));
        vm.etch(TOKEN, hex"601260005260206000f3"); // decimals() = 18
    }

    function checkFixture() external view {
        Params memory approved = _approved();
        approved.feeRecipient = FIXTURE;
        _check(_readEnv(), approved);
    }

    function checkRelease() external view {
        _check(_readEnv(), _approved());
    }

    function _releaseBlockedUntilApproval() private {
        vm.expectRevert("Deploy: feeRecipient not approved");
        this.checkRelease();
    }

    function _chainCannotBeConfiguredAway() private {
        vm.chainId(97);
        vm.setEnv("JETFI_CHAIN_ID", "97");
        vm.expectRevert("Deploy: BSC chain 56 required");
        this.checkFixture();
        vm.chainId(56);
        vm.setEnv("JETFI_CHAIN_ID", "0");
        vm.expectRevert("Deploy: BSC chain 56 required");
        this.checkFixture();
    }

    function _decimalsAndCode() private {
        vm.setEnv("JETFI_TOKEN_DECIMALS", "6");
        vm.expectRevert("Deploy: token decimals mismatch");
        this.checkFixture();
        vm.setEnv("JETFI_TOKEN_DECIMALS", "18");
        vm.etch(TOKEN, hex"600660005260206000f3");
        vm.expectRevert("Deploy: token decimals mismatch");
        this.checkFixture();
        vm.etch(TOKEN, "");
        vm.expectRevert("Deploy: token has no code");
        this.checkFixture();
    }

    function _everyConstructorArgumentIsBound() private {
        vm.etch(address(0x5678), TOKEN.code);
        vm.setEnv("JETFI_TOKEN", vm.toString(address(0x5678)));
        vm.expectRevert("Deploy: BSC-USD required");
        this.checkFixture();
        vm.setEnv("JETFI_TOKEN", vm.toString(TOKEN));
        vm.setEnv("JETFI_FEE_RECIPIENT", vm.toString(address(0x5678)));
        vm.expectRevert("Deploy: unapproved constructor args");
        this.checkFixture();
        vm.setEnv("JETFI_FEE_RECIPIENT", vm.toString(FIXTURE));
        string[8] memory names = [
            "JETFI_MIN_DEPOSIT",
            "JETFI_MIN_REF_DEPOSIT",
            "JETFI_EPOCH1",
            "JETFI_EPOCH2",
            "JETFI_RANK_VOLUME",
            "JETFI_PASS_PILOT",
            "JETFI_PASS_CAPTAIN",
            "JETFI_PASS_COMMANDER"
        ];
        for (uint256 i; i < names.length; ++i) {
            uint256 original = vm.envUint(names[i]);
            vm.setEnv(names[i], vm.toString(original + 1));
            vm.expectRevert("Deploy: unapproved constructor args");
            this.checkFixture();
            vm.setEnv(names[i], vm.toString(original));
        }
    }
}
