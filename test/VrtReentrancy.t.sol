// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {VRT} from "../src/VRT.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {IVrtVault} from "../src/interfaces/IVrtVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// Malicious USDC that re-enters VRT.redeem when the vault pays out.
/// The nonReentrant guard aborts the re-entry; the HI-2 per-asset try/catch then skips
/// that failed leg so the re-entry yields nothing (and can't brick honest redemptions).
contract ReentrantUSDC is ERC20 {
    VRT public vrt;
    bool internal entered;

    constructor() ERC20("Re USD", "rUSD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setVrt(VRT v) external {
        vrt = v;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        // payout from the vault -> attempt a re-entrant redeem exactly once
        if (address(vrt) != address(0) && !entered && from == address(vrt.vault())) {
            entered = true;
            vrt.redeem(1e18);
        }
    }
}

contract VrtReentrancyTest is Test {
    VRT vrt;
    VrtVault vault;
    ReentrantUSDC usdc;
    address attacker = makeAddr("attacker");

    function setUp() public {
        usdc = new ReentrantUSDC();
        vault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vault)));
        vault.setController(address(vrt));
        usdc.setVrt(vrt);
        vrt.setMinter(address(this));
        vrt.mintUsage(attacker, 10e18);
        usdc.mint(address(vault), 1_000e6);
    }

    function test_redeem_reentrancy_blocked() public {
        // The malicious USDC re-enters VRT.redeem on payout; nonReentrant aborts the
        // re-entry. After the HI-2 per-asset try/catch, that reverted leg is SKIPPED rather
        // than bricking the whole redeem — but the re-entry still gains nothing: the vault
        // pays out zero and the attacker receives zero (no double-spend).
        uint256 vaultBefore = usdc.balanceOf(address(vault));
        vm.prank(attacker);
        vrt.redeem(2e18); // completes; the reentrant USDC leg fails closed (PayFailed)
        assertEq(usdc.balanceOf(address(vault)), vaultBefore, "vault drained despite blocked re-entry");
        assertEq(usdc.balanceOf(attacker), 0, "attacker received a payout via re-entry");
        assertEq(vrt.balanceOf(attacker), 8e18, "VRT burned (10 - 2)");
    }
}
