// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../src/EscrowVault.sol";
import {VRT} from "../src/VRT.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {IVrtVault} from "../src/interfaces/IVrtVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice HI-5 regression: EscrowVault and VRT use Ownable2Step, so the DAO handoff is a
///         two-step transfer+accept — a fat-fingered target is recoverable (ownership only
///         moves on acceptOwnership), unlike the prior one-shot plain Ownable.
contract HI5Ownable2StepTest is Test {
    EscrowVault escrow;
    VRT vrt;
    VrtVault vrtVault;
    MockERC20 usdc;

    address dao = makeAddr("dao");
    address wrong = makeAddr("wrongTarget");

    function setUp() public {
        usdc = new MockERC20();
        escrow = new EscrowVault(address(this));
        vrtVault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vrtVault)));
    }

    function test_escrowVault_twoStepHandoff() public {
        // a wrong target does NOT take ownership immediately (recoverable)
        escrow.transferOwnership(wrong);
        assertEq(escrow.owner(), address(this), "ownership moved on transfer (one-shot)");
        assertEq(escrow.pendingOwner(), wrong, "pending not set");

        // overwrite with the correct target, then accept
        escrow.transferOwnership(dao);
        assertEq(escrow.pendingOwner(), dao);
        vm.prank(dao);
        escrow.acceptOwnership();
        assertEq(escrow.owner(), dao, "handoff did not complete");
    }

    function test_vrt_twoStepHandoff() public {
        vrt.transferOwnership(wrong);
        assertEq(vrt.owner(), address(this), "VRT ownership moved on transfer (one-shot)");
        vrt.transferOwnership(dao); // recover from the fat-finger
        vm.prank(dao);
        vrt.acceptOwnership();
        assertEq(vrt.owner(), dao, "VRT handoff did not complete");
    }

    function test_nonPendingCannotAccept() public {
        escrow.transferOwnership(dao);
        vm.prank(wrong);
        vm.expectRevert(); // OwnableUnauthorizedAccount
        escrow.acceptOwnership();
    }
}
