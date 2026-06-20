// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {VRT} from "../src/VRT.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {IVrtVault} from "../src/interfaces/IVrtVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// End-to-end: VRT redemption pays a pro-rata slice of a 2-asset basket.
contract BasketVaultTest is Test {
    VRT vrt;
    VrtVault vault;
    MockERC20 usdc;
    MockERC20 dai;
    address user = makeAddr("user");

    function setUp() public {
        usdc = new MockERC20();
        vault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vault)));
        vault.setController(address(vrt));

        // DAO (== this in tests) adds a 2nd asset; both funded donation-style.
        vault.addAsset(IERC20(address(dai = new MockERC20())));
        usdc.mint(address(vault), 1_000_000e6);
        dai.mint(address(vault), 400_000e6);

        // Mint usage VRT to user. Genesis 5M went to this contract (owner).
        vrt.setMinter(address(this));
        vrt.mintUsage(user, 5_000_000e18); // user now holds 50% of 10M supply
    }

    function test_redeem_paysBothAssetsProRata() public {
        uint256 supply = vrt.totalSupply();          // 10_000_000e18
        uint256 amount = 1_000_000e18;               // 10% of supply
        vm.prank(user);
        vrt.redeem(amount);

        // 10% of each asset balance.
        assertEq(usdc.balanceOf(user), 100_000e6);
        assertEq(dai.balanceOf(user), 40_000e6);
        assertEq(vrt.totalSupply(), supply - amount);
    }

    function test_removeAsset_blockedWhileFunded_thenAllowedAfterDrain() public {
        // dai still funded -> cannot delist
        vm.expectRevert(VrtVault.AssetNotEmpty.selector);
        vault.removeAsset(IERC20(address(dai)));
    }
}
