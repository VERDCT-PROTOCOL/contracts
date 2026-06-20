// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract VrtVaultTest is Test {
    VrtVault vault;
    MockERC20 usdc;
    address controller = makeAddr("controller");
    address alice = makeAddr("alice");

    function setUp() public {
        usdc = new MockERC20();
        vault = new VrtVault(address(this), IERC20(address(usdc)));
        usdc.mint(address(vault), 1_000_000e6);
    }

    function test_setController_once() public {
        vault.setController(controller);
        assertEq(vault.controller(), controller);
        vm.expectRevert(VrtVault.ControllerAlreadySet.selector);
        vault.setController(alice);
    }

    function test_setController_onlyOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        vault.setController(controller);
    }

    function test_setController_zero() public {
        vm.expectRevert(VrtVault.ZeroController.selector);
        vault.setController(address(0));
    }

    function test_pay_onlyController() public {
        vault.setController(controller);
        vm.prank(alice);
        vm.expectRevert(VrtVault.NotController.selector);
        vault.pay(alice, 1e6);
    }

    function test_pay_transfersUsdc() public {
        vault.setController(controller);
        vm.prank(controller);
        vault.pay(alice, 100_000e6);
        assertEq(usdc.balanceOf(alice), 100_000e6);
        assertEq(usdc.balanceOf(address(vault)), 900_000e6);
    }
}
