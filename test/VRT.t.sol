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
        assertEq(vrt.EMISSION_CAP(), 95_000_000e18);
        assertEq(vrt.HALVING_STEP(), 47_500_000e18);
    }

    // --- genesis premint (creator's 5%) ---

    function test_genesis_premint() public view {
        // owner_ (the deploying test contract) holds the 5M genesis; emitted untouched.
        assertEq(vrt.GENESIS(), 5_000_000e18);
        assertEq(vrt.totalSupply(), 5_000_000e18);
        assertEq(vrt.balanceOf(address(this)), 5_000_000e18);
        assertEq(vrt.emitted(), 0);
        // genesis (5M) + usage cap (95M) == 100M fixed supply
        assertEq(vrt.GENESIS() + vrt.EMISSION_CAP(), 100_000_000e18);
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
        assertEq(vrt.totalSupply(), 5_000_000e18 + 100e18); // genesis + usage
    }

    function test_mintUsage_halves_atTierBoundary() public {
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 47_500_000e18); // tier 0 -> emits 47.5M (= HALVING_STEP)
        assertEq(vrt.emitted(), 47_500_000e18);
        vm.prank(minter);
        vrt.mintUsage(alice, 100e18); // tier 1: 100 >> 1
        assertEq(vrt.balanceOf(alice), 47_500_000e18 + 50e18);
    }

    function test_mintUsage_clipsAtCap() public {
        vrt.setMinter(minter);
        vm.startPrank(minter);
        vrt.mintUsage(alice, 47_500_000e18); // emitted 47.5M, tier now 1
        vrt.mintUsage(alice, 95_000_000e18); // 95M >> 1 = 47.5M -> emitted 95M (cap)
        assertEq(vrt.emitted(), 95_000_000e18);
        vm.expectRevert(VRT.EmissionExhausted.selector);
        vrt.mintUsage(alice, 1e18);
        vm.stopPrank();
    }

    // --- redeem + floor invariant ---

    function test_redeem_proRata() public {
        vrt.redeem(vrt.balanceOf(address(this))); // creator burns genesis vs empty vault (0 payout)
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 1_000e18); // alice now holds whole supply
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

    function test_valuePerVRT_zeroSupply() public {
        vrt.redeem(vrt.balanceOf(address(this))); // burn genesis -> supply 0
        assertEq(vrt.totalSupply(), 0);
        assertEq(vrt.valuePerVRT(), 0); // supply==0 guard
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

    // --- ERC20Votes (Aragon TokenVoting governance token) ---

    function test_votes_genesisHolderAutoDelegated() public view {
        // The genesis holder is self-delegated in the constructor, so the 5% premint is
        // votable immediately without an extra delegate() call.
        assertEq(vrt.delegates(address(this)), address(this));
        assertEq(vrt.getVotes(address(this)), 5_000_000e18);
    }

    function test_votes_usageHolderMustDelegate() public {
        vrt.setMinter(minter);
        vm.prank(minter);
        vrt.mintUsage(alice, 1_000e18);
        assertEq(vrt.getVotes(alice), 0); // minted but not yet delegated -> no voting power
        vm.prank(alice);
        vrt.delegate(alice);
        assertEq(vrt.getVotes(alice), 1_000e18); // self-delegation activates it
    }
}
