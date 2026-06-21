// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {VRT} from "../src/VRT.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {IVrtVault} from "../src/interfaces/IVrtVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Token that reverts on every outbound transfer (paused/blacklisting stand-in).
contract RevertingERC20 is ERC20 {
    constructor() ERC20("Bad", "BAD") {}

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert("paused");
        super._update(from, to, value);
    }
}

/// @notice HI-2 regression: a reverting basket asset must not brick VRT redemptions, and
///         the DAO must be able to retire it even though removeAsset's zero-balance rule
///         can never be met (the asset can't be transferred out).
contract HI2BasketDoSTest is Test {
    VRT vrt;
    VrtVault vault;
    MockERC20 usdc;
    RevertingERC20 bad;
    address holder = makeAddr("holder");

    function setUp() public {
        usdc = new MockERC20();
        vault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vault)));
        vault.setController(address(vrt));
        vrt.setMinter(address(this));

        usdc.mint(address(vault), 1_000_000e6);
        vrt.mintUsage(holder, 1_000_000e18);

        bad = new RevertingERC20();
        vault.addAsset(IERC20(address(bad)));
        bad.mint(address(vault), 500e18); // funded but un-transferable
    }

    function test_redeemSkipsRevertingAssetAndPaysUsdc() public {
        uint256 supply = vrt.totalSupply();
        uint256 expectUsdc = usdc.balanceOf(address(vault)) * 100_000e18 / supply;

        vm.prank(holder);
        vrt.redeem(100_000e18); // must NOT revert despite the paused basket asset

        assertEq(usdc.balanceOf(holder), expectUsdc, "USDC leg not paid");
        assertEq(bad.balanceOf(holder), 0, "reverting asset silently skipped");
    }

    function test_removeAssetCannotRetireRevertingAsset() public {
        // balance is nonzero AND can't be transferred out ⇒ removeAsset is stuck forever
        vm.expectRevert(VrtVault.AssetNotEmpty.selector);
        vault.removeAsset(IERC20(address(bad)));
    }

    function test_emergencyRemoveRetiresIt() public {
        vault.emergencyRemoveAsset(IERC20(address(bad)));
        assertFalse(vault.isAsset(address(bad)), "still listed");
        // redeem still works (and now doesn't even attempt the bad asset)
        vm.prank(holder);
        vrt.redeem(1e18); // no revert
    }

    function test_basketSizeCapped() public {
        // index 0 USDC + bad already listed; fill to MAX_ASSETS, then the next add reverts
        while (_len() < vault.MAX_ASSETS()) {
            vault.addAsset(IERC20(address(new MockERC20())));
        }
        // deploy BEFORE arming expectRevert (a `new` is an external call that would consume it)
        MockERC20 extra = new MockERC20();
        vm.expectRevert(VrtVault.TooManyAssets.selector);
        vault.addAsset(IERC20(address(extra)));
    }

    function _len() internal view returns (uint256 n) {
        while (true) {
            try vault.assets(n) returns (address) {
                n++;
            } catch {
                break;
            }
        }
    }
}
