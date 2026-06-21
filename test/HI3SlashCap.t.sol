// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ArbiterStake} from "../src/ArbiterStake.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice HI-3 regression: cumulative slashing across concurrent seats is capped at 50%
///         of stake-at-lock, so co-targeting an arbiter in multiple disputes can't compound
///         past the intended single penalty (was 50%+50% of a shrinking base = 75%). Drives
///         ArbiterStake directly with the test as deployer+slasher (as the engine would).
contract HI3SlashCapTest is Test {
    ArbiterStake stake;
    MockERC20 usdc;
    address arb = makeAddr("arb");
    address sink = makeAddr("sink");

    function setUp() public {
        usdc = new MockERC20();
        stake = new ArbiterStake(IERC20(address(usdc))); // this == deployer
        stake.setSlasher(address(this)); // this == slasher
        stake.setSink(sink);
        usdc.mint(arb, 100e6);
        vm.startPrank(arb);
        usdc.approve(address(stake), 100e6);
        stake.deposit(100e6);
        vm.stopPrank();
    }

    function test_concurrentSlashesCappedAtHalf() public {
        // seated on TWO concurrent disputes
        stake.lock(arb);
        stake.lock(arb);

        // dispute A full abstention slash = budget = 50% of stake-at-lock
        uint256 budgetA = stake.slashable(arb);
        assertEq(budgetA, 50e6, "first budget != 50% of base");
        stake.payoutToSink(arb, budgetA);
        assertEq(stake.stakeOf(arb), 50e6, "first slash took 50%");

        // dispute B: budget exhausted ⇒ 0 (no compounding to 75%)
        assertEq(stake.slashable(arb), 0, "concurrent second slash not capped");
    }

    function test_budgetResetsAfterFullUnlock() public {
        stake.lock(arb);
        stake.payoutToSink(arb, stake.slashable(arb)); // -50e6 ⇒ 50e6 left
        stake.unlock(arb); // locks → 0, budget cleared

        stake.lock(arb); // fresh lock period snapshots the new (reduced) base
        assertEq(stake.slashable(arb), 25e6, "budget did not reset to new base/2");
    }

    function test_unlockedHasNoBudget() public view {
        assertEq(stake.slashable(arb), 0, "unlocked arbiter should not be slashable");
    }
}
