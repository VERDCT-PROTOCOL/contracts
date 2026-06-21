// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ArbiterStake} from "../../src/ArbiterStake.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Handler that is BOTH deployer and slasher of the ArbiterStake module, so it can
///      drive every privileged path (lock/unlock/moveStake/payoutToSink) alongside the
///      user paths (deposit/withdraw). State-aware: respects the lock gate on withdraw and
///      caps amounts to live balances so calls are productive, not just reverting.
contract StakeHandler is Test {
    ArbiterStake public stake;
    MockERC20 public usdc;
    address public sink = makeAddr("stakeSink");

    address[] public actors;

    // ghosts for the flow-conservation invariant
    uint256 public totalDeposited;
    uint256 public totalWithdrawn;
    uint256 public totalSunk;

    constructor(MockERC20 usdc_) {
        usdc = usdc_;
        stake = new ArbiterStake(IERC20(address(usdc))); // handler == deployer
        stake.setSlasher(address(this)); // handler == slasher
        stake.setSink(sink);
        for (uint256 i; i < 5; i++) {
            actors.push(makeAddr(string(abi.encodePacked("arb", vm.toString(i)))));
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function deposit(uint256 seed, uint256 amount) external {
        address a = _actor(seed);
        amount = bound(amount, 0, 1_000_000e6);
        usdc.mint(a, amount);
        vm.startPrank(a);
        usdc.approve(address(stake), amount);
        stake.deposit(amount);
        vm.stopPrank();
        totalDeposited += amount;
    }

    function withdraw(uint256 seed, uint256 amount) external {
        address a = _actor(seed);
        if (stake.locks(a) != 0) return; // locked ⇒ withdraw would revert
        uint256 bal = stake.stakeOf(a);
        if (bal == 0) return;
        amount = bound(amount, 0, bal);
        vm.prank(a);
        stake.withdraw(amount);
        totalWithdrawn += amount;
    }

    function lock(uint256 seed) external {
        stake.lock(_actor(seed));
    }

    function unlock(uint256 seed) external {
        address a = _actor(seed);
        if (stake.locks(a) == 0) return;
        stake.unlock(a);
    }

    function moveStake(uint256 fromSeed, uint256 toSeed, uint256 amount) external {
        address from = _actor(fromSeed);
        address to = _actor(toSeed);
        uint256 bal = stake.stakeOf(from);
        if (bal == 0) return;
        amount = bound(amount, 0, bal);
        stake.moveStake(from, to, amount); // capital stays in pool
    }

    function payoutToSink(uint256 seed, uint256 amount) external {
        address a = _actor(seed);
        uint256 bal = stake.stakeOf(a);
        if (bal == 0) return;
        amount = bound(amount, 0, bal);
        stake.payoutToSink(a, amount);
        totalSunk += amount;
    }
}

/// @notice INVARIANTS for the arbiter stake pool:
///         (1) physical USDC held == Σ stakeOf  — moveStake keeps capital in the pool;
///             deposit/withdraw/payoutToSink move both legs together. No leak, no phantom.
///         (2) flow conservation: deposited == Σ stakeOf + withdrawn + sunk.
contract StakeConservationInvariant is Test {
    MockERC20 usdc;
    StakeHandler handler;
    ArbiterStake stake;

    function setUp() public {
        usdc = new MockERC20();
        handler = new StakeHandler(usdc);
        stake = handler.stake();
        targetContract(address(handler));
    }

    function _sumStake() internal view returns (uint256 s) {
        uint256 n = handler.actorCount();
        for (uint256 i; i < n; i++) {
            s += stake.stakeOf(handler.actorAt(i));
        }
    }

    function invariant_physicalEqualsAccounting() public view {
        assertEq(usdc.balanceOf(address(stake)), _sumStake(), "stake USDC != Sum stakeOf");
    }

    function invariant_flowConservation() public view {
        // deposited in == held + withdrawn out + slashed→sink
        assertEq(
            handler.totalDeposited(),
            _sumStake() + handler.totalWithdrawn() + handler.totalSunk(),
            "in != held + out + sink"
        );
    }
}
