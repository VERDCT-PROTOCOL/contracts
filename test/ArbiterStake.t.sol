// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ArbiterStake} from "../src/ArbiterStake.sol";
import {ArbiterRegistry} from "../src/ArbiterRegistry.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IArbiterStake} from "../src/interfaces/IArbiterStake.sol";
import {IdentityKind, ArbiterStatus} from "../src/Types.sol";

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

contract ArbiterStakeRegistryTest is Test {
    ArbiterStake stake;
    ArbiterRegistry reg;
    MockERC20 usdc;
    address engine = address(0xE);
    bytes32 constant DOMAIN = bytes32("web");
    address alice = address(0xA1);

    function setUp() public {
        usdc = new MockERC20();
        stake = new ArbiterStake(IERC20(address(usdc)));
        reg = new ArbiterRegistry();
        stake.setSlasher(engine);
        stake.setSink(address(0x5));
        reg.setStakeModule(address(stake));
        reg.setUpdater(engine);
        usdc.mint(alice, 1000e6);
        vm.prank(alice);
        usdc.approve(address(stake), type(uint256).max);
    }

    function _domains() internal pure returns (bytes32[] memory d) {
        d = new bytes32[](1);
        d[0] = DOMAIN;
    }

    function test_registerBlockedWithoutStake() public {
        vm.prank(alice);
        vm.expectRevert(ArbiterRegistry.InsufficientStake.selector);
        reg.register(IdentityKind.Human, _domains());
    }

    function test_registerSucceedsWithStake() public {
        vm.prank(alice);
        stake.deposit(100e6);
        vm.prank(alice);
        reg.register(IdentityKind.Human, _domains());
        assertTrue(reg.isRegistered(alice));
    }

    function test_drawSkipsUnderStakedAfterSlash() public {
        // alice registers with exactly MIN_STAKE, then is slashed below floor
        vm.prank(alice);
        stake.deposit(100e6);
        vm.prank(alice);
        reg.register(IdentityKind.Human, _domains());
        vm.prank(engine);
        stake.payoutToSink(alice, 1); // now 99.999999 USDC < MIN_STAKE
        address[] memory none = new address[](0);
        vm.prank(engine);
        vm.expectRevert(ArbiterRegistry.InsufficientArbiters.selector);
        reg.drawPanel(DOMAIN, 1, 1, none);
    }
}
