// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ArbiterStake} from "../src/ArbiterStake.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract ArbiterStakeTest is Test {
    ArbiterStake stake;
    MockERC20 usdc;
    address engine = address(0xE);
    address sink = address(0x5);
    address alice = address(0xA1);
    address bob = address(0xB0);

    function setUp() public {
        usdc = new MockERC20();
        stake = new ArbiterStake(IERC20(address(usdc)));
        stake.setSlasher(engine);
        stake.setSink(sink);
        usdc.mint(alice, 1000e6);
        usdc.mint(bob, 1000e6);
        vm.prank(alice);
        usdc.approve(address(stake), type(uint256).max);
        vm.prank(bob);
        usdc.approve(address(stake), type(uint256).max);
    }

    function _deposit(address who, uint256 amt) internal {
        vm.prank(who);
        stake.deposit(amt);
    }

    function test_depositCreditsStake() public {
        _deposit(alice, 200e6);
        assertEq(stake.stakeOf(alice), 200e6);
        assertEq(usdc.balanceOf(address(stake)), 200e6);
    }

    function test_withdrawReturnsUsdc() public {
        _deposit(alice, 200e6);
        uint256 before = usdc.balanceOf(alice);
        vm.prank(alice);
        stake.withdraw(50e6);
        assertEq(stake.stakeOf(alice), 150e6);
        assertEq(usdc.balanceOf(alice), before + 50e6);
    }

    function test_withdrawBlockedWhileLocked() public {
        _deposit(alice, 200e6);
        vm.prank(engine);
        stake.lock(alice);
        vm.prank(alice);
        vm.expectRevert(ArbiterStake.Locked.selector);
        stake.withdraw(1);
    }

    function test_lockCountAcrossTwoDisputes() public {
        _deposit(alice, 200e6);
        vm.startPrank(engine);
        stake.lock(alice);
        stake.lock(alice); // seated on a 2nd dispute
        stake.unlock(alice); // 1st resolves
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(ArbiterStake.Locked.selector); // still locked by the 2nd
        stake.withdraw(1);
        vm.prank(engine);
        stake.unlock(alice);
        vm.prank(alice);
        stake.withdraw(1); // now frees
        assertEq(stake.stakeOf(alice), 200e6 - 1);
    }

    function test_onlySlasherCanLock() public {
        vm.expectRevert(ArbiterStake.NotSlasher.selector);
        stake.lock(alice);
    }

    function test_moveStakeCreditsRecipient() public {
        _deposit(alice, 200e6);
        _deposit(bob, 200e6);
        vm.prank(engine);
        stake.moveStake(alice, bob, 50e6);
        assertEq(stake.stakeOf(alice), 150e6);
        assertEq(stake.stakeOf(bob), 250e6);
    }

    function test_payoutToSinkTransfersUsdc() public {
        _deposit(alice, 200e6);
        vm.prank(engine);
        stake.payoutToSink(alice, 30e6);
        assertEq(stake.stakeOf(alice), 170e6);
        assertEq(usdc.balanceOf(sink), 30e6);
    }

    function test_unlockFromZeroReverts() public {
        vm.prank(engine);
        vm.expectRevert(ArbiterStake.NotLocked.selector);
        stake.unlock(alice);
    }
}
