// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {JetFiPool} from "../contracts/JetFiPool.sol";

/// Одно действие — один метод пула. Составные сценарии учитывают каждый вызов отдельно.
enum Action {
    Deposit, Claim, Reinvest, Exit, WithdrawPrincipal, WithdrawReferral, ReinvestReferral,
    Afterburner, Express, Poke, Fees, Pass, Gift, PokeMany
}

abstract contract InvariantActions is Test {
    struct Counts {
        uint256 attempts;
        uint256 successes;
        uint256 expected;
        uint256 unexpected;
    }

    mapping(Action => Counts) public stats;
    mapping(Action => mapping(bytes4 => uint256)) public expectedBySelector;
    uint256 public unexpectedTotal;
    Action private firstAction;
    bytes private firstReason;

    error UnexpectedRevert(Action action, bytes reason);
    error MissingSuccess(string action);

    function _ok(Action action) internal {
        Counts storage c = stats[action];
        c.attempts++;
        c.successes++;
    }

    function _reject(Action action, bytes memory reason) internal {
        // Все разрешённые ошибки без аргументов. Пустой ответ, Panic, Error и битые данные запрещены.
        if (reason.length != 4 || !_expected(action, bytes4(reason))) {
            _unexpected(action, reason);
            return;
        }
        stats[action].attempts++;
        stats[action].expected++;
        expectedBySelector[action][bytes4(reason)]++;
    }

    function _rejectDeposit(address upline, bytes memory reason) internal {
        // Сумма уже ограничена снизу. Без указания аплайна ошибок привязки быть не может.
        if (upline == address(0)) _unexpected(Action.Deposit, reason);
        else _reject(Action.Deposit, reason);
    }

    function _unexpected(Action action, bytes memory reason) private {
        stats[action].attempts++;
        stats[action].unexpected++;
        if (unexpectedTotal++ == 0) {
            firstAction = action;
            firstReason = reason;
        }
    }

    // Не откатываем счётчики внутри handler: даже при fail_on_revert=false падает сам инвариант.
    function assertNoUnexpected() public view {
        if (unexpectedTotal != 0) revert UnexpectedRevert(firstAction, firstReason);
    }

    function _expected(Action a, bytes4 e) private pure returns (bool) {
        bool inactive = e == JetFiPool.Inactive.selector;
        bool illiquid = e == JetFiPool.NoLiquidity.selector;
        if (a == Action.Deposit) return e == JetFiPool.BadReferrer.selector || e == JetFiPool.UplineAlreadyFixed.selector;
        if (a == Action.Claim) {
            return inactive || illiquid || e == JetFiPool.NoEarnings.selector || e == JetFiPool.ClaimCooldown.selector;
        }
        if (a == Action.Reinvest) {
            return inactive || illiquid || e == JetFiPool.NoEarnings.selector || e == JetFiPool.NoRoomToReinvest.selector;
        }
        if (a == Action.Exit) {
            return inactive || e == JetFiPool.ExitWindowClosed.selector || e == JetFiPool.ExitForfeited.selector
                || e == JetFiPool.NothingToExit.selector || e == JetFiPool.ExitLimit.selector;
        }
        if (a == Action.WithdrawPrincipal) {
            return inactive || illiquid || e == JetFiPool.NothingToWithdraw.selector || e == JetFiPool.WithdrawCooldown.selector
                || e == JetFiPool.StillLocked.selector || e == JetFiPool.BodyBudgetExhausted.selector;
        }
        if (a == Action.WithdrawReferral) return e == JetFiPool.NoReferralBalance.selector;
        if (a == Action.ReinvestReferral) return e == JetFiPool.NoReferralBalance.selector || e == JetFiPool.BelowMinimum.selector;
        if (a == Action.Afterburner) return inactive || e == JetFiPool.NotEarning.selector || e == JetFiPool.PerkCooldown.selector;
        if (a == Action.Express) return inactive || e == JetFiPool.NotEarning.selector;
        if (a == Action.Poke) return inactive;
        if (a == Action.Fees) return e == JetFiPool.NoFees.selector;
        if (a == Action.Pass || a == Action.Gift) return e == JetFiPool.BadPassTier.selector;
        return false; // pokeMany: размер списка фиксирован и заведомо меньше лимита.
    }

    // Счётчики относятся к одной последовательности Foundry, не к сумме всех runs.
    // Успех каждого метода обязателен в воспроизводимом сценарии, а не в каждом коротком fuzz-run.
    function reportActions(bool withPassAndBatch, bool requireSuccess) external view {
        assertNoUnexpected();
        string[14] memory names = [
            "deposit", "claim", "reinvest", "exit", "withdrawPrincipalChecked", "withdrawReferral", "reinvestReferral",
            "buyAfterburner", "buyExpress", "poke", "withdrawFees", "buyPass", "buyPassFor", "pokeMany"
        ];
        console2.log("action: attempts / successes / expected / unexpected");
        uint256 count = withPassAndBatch ? names.length : uint256(Action.Pass);
        for (uint256 i; i < count; ++i) {
            Counts memory c = stats[Action(i)];
            assertEq(c.attempts, c.successes + c.expected + c.unexpected, names[i]);
            console2.log(string.concat(names[i], ": ", vm.toString(c.attempts)), c.successes, c.expected, c.unexpected);
            if (requireSuccess && c.successes == 0) revert MissingSuccess(names[i]);
        }
    }
}
