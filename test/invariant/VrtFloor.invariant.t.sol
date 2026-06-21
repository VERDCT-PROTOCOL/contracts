// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {VRT} from "../../src/VRT.sol";
import {VrtVault} from "../../src/VrtVault.sol";
import {IVrtVault} from "../../src/interfaces/IVrtVault.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Handler owning VRT + VrtVault (so it can wire controller/minter and mint usage).
///      Drives the three forces on the redemption floor: mint (dilutes), donate (raises),
///      redeem (must leave the floor unchanged for remaining holders, §12). The redeem
///      action captures valuePerVRT before/after and trips `floorBroke` on any decrease.
contract VrtFloorHandler is Test {
    VRT public vrt;
    VrtVault public vault;
    MockERC20 public usdc;

    address[] public actors;
    bool public floorBroke;

    constructor(MockERC20 usdc_) {
        usdc = usdc_;
        vault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vault)));
        vault.setController(address(vrt));
        vrt.setMinter(address(this));
        for (uint256 i; i < 4; i++) {
            actors.push(makeAddr(string(abi.encodePacked("holder", vm.toString(i)))));
        }
        // seed the vault so the floor starts non-zero
        usdc.mint(address(vault), 100_000e6);
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function mintUsage(uint256 seed, uint256 base) external {
        base = bound(base, 1, 10_000e18);
        try vrt.mintUsage(_actor(seed), base) {} catch {} // swallow EmissionExhausted
    }

    function donate(uint256 amount) external {
        amount = bound(amount, 0, 50_000e6);
        usdc.mint(address(vault), amount); // raises value-per-VRT for everyone
    }

    function redeem(uint256 seed, uint256 amount) external {
        address a = _actor(seed);
        uint256 bal = vrt.balanceOf(a);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);

        uint256 floorBefore = vrt.valuePerVRT();
        vm.prank(a);
        vrt.redeem(amount);
        // floor undefined at zero supply (returns 0); only assert while supply remains
        if (vrt.totalSupply() > 0 && vrt.valuePerVRT() < floorBefore) {
            floorBroke = true;
        }
    }
}

/// @notice INVARIANT: redeeming VRT never lowers the per-VRT USDC floor for the holders
///         who stay (§12). Burning shrinks supply and each asset balance proportionally,
///         so value-per-VRT is preserved (rounding favors remaining holders). Mints lower
///         it and donations raise it — both expected — so only the redeem step is policed.
contract VrtFloorInvariant is Test {
    MockERC20 usdc;
    VrtFloorHandler handler;

    function setUp() public {
        usdc = new MockERC20();
        handler = new VrtFloorHandler(usdc);
        targetContract(address(handler));
    }

    function invariant_redeemNeverLowersFloor() public view {
        assertFalse(handler.floorBroke(), "redeem lowered the per-VRT floor");
    }
}
