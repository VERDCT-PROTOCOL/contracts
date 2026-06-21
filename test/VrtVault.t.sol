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

    function test_redeemShare_paysProRataAcrossAssets() public {
        MockERC20 dai = new MockERC20();
        vault.addAsset(IERC20(address(dai)));
        dai.mint(address(vault), 500_000e6);
        vault.setController(controller);

        // redeem 10% (vrtAmount=1, vrtSupply=10) -> 10% of every asset
        vm.prank(controller);
        vault.redeemShare(alice, 1, 10);

        assertEq(usdc.balanceOf(alice), 100_000e6); // 10% of 1_000_000e6
        assertEq(dai.balanceOf(alice), 50_000e6);   // 10% of 500_000e6
    }

    function test_redeemShare_onlyController() public {
        vault.setController(controller);
        vm.prank(alice);
        vm.expectRevert(VrtVault.NotController.selector);
        vault.redeemShare(alice, 1, 10);
    }

    /// @notice ME-2: redeeming more than the supplied total supply would pay out >100%
    ///         pro-rata (draining the basket). Guarded even though the controller can't
    ///         legitimately reach it (it passes pre-burn supply ≥ the burned amount).
    function test_redeemShare_revertsAboveSupply() public {
        vault.setController(controller);
        vm.prank(controller);
        vm.expectRevert(VrtVault.BadShare.selector);
        vault.redeemShare(alice, 11, 10); // vrtAmount > vrtSupply
    }

    function test_addAsset_listsAndFlags() public {
        MockERC20 dai = new MockERC20();
        vault.addAsset(IERC20(address(dai)));
        assertTrue(vault.isAsset(address(dai)));
        assertEq(vault.assets(1), address(dai)); // index 0 == usdc (seeded)
    }

    function test_usdcSeededAtIndexZero() public view {
        assertEq(vault.assets(0), address(usdc));
        assertTrue(vault.isAsset(address(usdc)));
    }

    function test_addAsset_onlyOwner() public {
        MockERC20 dai = new MockERC20();
        vm.prank(alice);
        vm.expectRevert();
        vault.addAsset(IERC20(address(dai)));
    }

    function test_addAsset_rejectsZeroAndDuplicate() public {
        vm.expectRevert(VrtVault.ZeroAsset.selector);
        vault.addAsset(IERC20(address(0)));
        vm.expectRevert(VrtVault.AssetAlreadyListed.selector);
        vault.addAsset(IERC20(address(usdc))); // already seeded
    }

    function test_removeAsset_revertsOnNonZeroBalance() public {
        // usdc has 1_000_000e6 from setUp
        vm.expectRevert(VrtVault.AssetNotEmpty.selector);
        vault.removeAsset(IERC20(address(usdc)));
    }

    function test_removeAsset_succeedsAtZeroBalance() public {
        MockERC20 dai = new MockERC20();
        vault.addAsset(IERC20(address(dai)));        // zero balance
        vault.removeAsset(IERC20(address(dai)));
        assertFalse(vault.isAsset(address(dai)));
    }

    function test_removeAsset_revertsIfNotListed() public {
        MockERC20 dai = new MockERC20();
        vm.expectRevert(VrtVault.AssetNotListed.selector);
        vault.removeAsset(IERC20(address(dai)));
    }

    function test_removeAsset_nonLastIndex_keepsSurvivorsIndexed() public {
        // Registry: [usdc(0), dai(1), weth(2)]. Remove dai (non-last index)
        // and confirm weth gets swapped into slot 1 with consistent bookkeeping.
        MockERC20 dai = new MockERC20();
        MockERC20 weth = new MockERC20();
        vault.addAsset(IERC20(address(dai))); // index 1, unfunded
        vault.addAsset(IERC20(address(weth))); // index 2, unfunded

        vault.removeAsset(IERC20(address(dai)));

        assertEq(vault.assets(0), address(usdc));
        assertEq(vault.assets(1), address(weth)); // swapped from last slot
        vm.expectRevert(); // index 2 no longer exists -> out-of-bounds array access
        vault.assets(2);

        assertTrue(vault.isAsset(address(usdc)));
        assertTrue(vault.isAsset(address(weth)));
        assertFalse(vault.isAsset(address(dai)));
    }

    function test_redeemShare_revertsOnZeroSupply() public {
        vault.setController(controller);
        vm.prank(controller);
        vm.expectRevert(VrtVault.ZeroSupply.selector);
        vault.redeemShare(alice, 1, 0);
    }
}
