// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {VRT} from "../src/VRT.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {IVrtVault} from "../src/interfaces/IVrtVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract VRTTest is Test {
    VRT vrt;
    VrtVault vault;
    MockERC20 usdc;
    address minter = makeAddr("minter");
    address alice = makeAddr("alice");

    function setUp() public {
        usdc = new MockERC20();
        vault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vault)));
        vault.setController(address(vrt));
    }

    function _fundVault(uint256 amount) internal {
        usdc.mint(address(vault), amount);
    }

    // --- metadata + minter seam ---

    function test_metadata() public view {
        assertEq(vrt.name(), "VERDCT");
        assertEq(vrt.symbol(), "VRT");
        assertEq(vrt.decimals(), 18);
        assertEq(vrt.totalSupply(), 0);
        assertEq(vrt.EMISSION_CAP(), 40_000_000e18);
        assertEq(vrt.HALVING_STEP(), 20_000_000e18);
    }

    function test_setMinter_once() public {
        vrt.setMinter(minter);
        assertEq(vrt.minter(), minter);
        vm.expectRevert(VRT.MinterAlreadySet.selector);
        vrt.setMinter(alice);
    }

    function test_setMinter_onlyOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        vrt.setMinter(minter);
    }

    function test_setMinter_zero() public {
        vm.expectRevert(VRT.ZeroMinter.selector);
        vrt.setMinter(address(0));
    }

    // --- emission + halving ---

    function test_mintUsage_onlyMinter() public {
        vrt.setMinter(minter);
        vm.prank(alice);
        vm.expectRevert(VRT.NotMinter.selector);
        vrt.mintUsage(alice, 1e18);
    }

    function test_mintUsage_tier0_fullRate() public {
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 100e18);
        assertEq(vrt.balanceOf(alice), 100e18); // tier 0: base >> 0
        assertEq(vrt.emitted(), 100e18);
        assertEq(vrt.totalSupply(), 100e18);
    }

    function test_mintUsage_halves_atTierBoundary() public {
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 20_000_000e18); // tier 0 -> emits 20M
        assertEq(vrt.emitted(), 20_000_000e18);
        vm.prank(minter);
        vrt.mintUsage(alice, 100e18); // tier 1: 100 >> 1
        assertEq(vrt.balanceOf(alice), 20_000_000e18 + 50e18);
    }

    function test_mintUsage_clipsAtCap() public {
        vrt.setMinter(minter);
        vm.startPrank(minter);
        vrt.mintUsage(alice, 20_000_000e18); // emitted 20M, tier now 1
        vrt.mintUsage(alice, 40_000_000e18); // 40M >> 1 = 20M -> emitted 40M (cap)
        assertEq(vrt.emitted(), 40_000_000e18);
        vm.expectRevert(VRT.EmissionExhausted.selector);
        vrt.mintUsage(alice, 1e18);
        vm.stopPrank();
    }

    // --- redeem + floor invariant ---

    function test_redeem_proRata() public {
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 1_000e18); // alice holds whole supply
        _fundVault(100_000e6);

        vm.prank(alice);
        vrt.redeem(400e18); // 40% of supply
        assertEq(usdc.balanceOf(alice), 40_000e6);
        assertEq(vrt.totalSupply(), 600e18);
        assertEq(vrt.balanceOf(alice), 600e18);
    }

    function test_redeem_preservesFloor() public {
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 1_000e18);
        _fundVault(100_000e6);
        uint256 before = vrt.valuePerVRT();
        vm.prank(alice);
        vrt.redeem(400e18);
        assertEq(vrt.valuePerVRT(), before); // floor unchanged by an exit
    }

    function test_valuePerVRT_zeroSupply() public view {
        assertEq(vrt.valuePerVRT(), 0);
    }

    function test_donation_raisesValue() public {
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 1_000e18);
        _fundVault(100_000e6);
        uint256 before = vrt.valuePerVRT();
        _fundVault(50_000e6); // unsolicited donation
        assertGt(vrt.valuePerVRT(), before);
    }
}
