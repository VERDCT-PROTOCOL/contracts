// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../src/EscrowVault.sol";
import {ContractRegistry} from "../src/ContractRegistry.sol";
import {ArbiterRegistry} from "../src/ArbiterRegistry.sol";
import {DisputeEngine} from "../src/DisputeEngine.sol";
import {ArbiterStake} from "../src/ArbiterStake.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockVRFCoordinator} from "./mocks/MockVRFCoordinator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IEscrowVault} from "../src/interfaces/IEscrowVault.sol";
import {IContractRegistry} from "../src/interfaces/IContractRegistry.sol";
import {IArbiterRegistry} from "../src/interfaces/IArbiterRegistry.sol";
import {
    IdentityKind, MissionState, MissionType, Outcome, VoteRegime, VotingMode
} from "../src/Types.sol";

/// @notice Phase 2.x slice 6 (3/5) — integration setUp shared by Tasks 3–5: a staked
///         arbiter pool, the stake module wired into both the registry (registration
///         gate) and the engine (lock/unlock policy), driven through escalation.
contract StakeFallbackTest is Test {
    EscrowVault vault;
    ContractRegistry reg;
    ArbiterRegistry arb;
    DisputeEngine eng;
    ArbiterStake stake;
    MockVRFCoordinator coord;
    MockERC20 usdc;

    address client = address(0xC1);
    address provider = address(0x9);
    bytes32 constant DOMAIN = bytes32("web");

    // a pool of arbiters
    address dC = address(0xD0); // defense client
    address dP = address(0xD1); // defense provider
    address[] neutralsPool;

    function setUp() public {
        usdc = new MockERC20();
        vault = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(vault)));
        arb = new ArbiterRegistry();
        coord = new MockVRFCoordinator();
        eng = new DisputeEngine(
            IContractRegistry(address(reg)), IArbiterRegistry(address(arb)), address(coord), bytes32(0), 1, 2_500_000, 3
        );
        stake = new ArbiterStake(IERC20(address(usdc)));

        vault.setController(address(reg));
        reg.setDisputeEngine(address(eng));
        arb.setUpdater(address(eng));
        // slice-6 wiring
        stake.setSlasher(address(eng));
        stake.setSink(address(0x5));
        arb.setStakeModule(address(stake));
        eng.setStake(address(stake));

        // fund + register a small arbiter pool, all staked at MIN_STAKE
        for (uint160 i = 0; i < 9; i++) {
            neutralsPool.push(address(0x1000 + i));
        }
        _registerArbiter(dC);
        _registerArbiter(dP);
        for (uint256 i = 0; i < neutralsPool.length; i++) _registerArbiter(neutralsPool[i]);
    }

    function _registerArbiter(address a) internal {
        usdc.mint(a, 1000e6);
        vm.startPrank(a);
        usdc.approve(address(stake), type(uint256).max);
        stake.deposit(100e6);
        bytes32[] memory d = new bytes32[](1);
        d[0] = DOMAIN;
        arb.register(IdentityKind.Human, d);
        vm.stopPrank();
    }

    function test_setStakeIsSetOnce() public {
        vm.expectRevert(DisputeEngine.StakeAlreadySet.selector);
        eng.setStake(address(stake));
    }

    function test_setStakeOnlyDeployer() public {
        ArbiterStake s2 = new ArbiterStake(IERC20(address(usdc)));
        vm.prank(address(0xBAD));
        vm.expectRevert(DisputeEngine.NotDeployer.selector);
        eng.setStake(address(s2));
    }

    // drives a mission to an open Approval ballot with a seated panel; returns id
    function _escalated() internal returns (uint256 id) {
        usdc.mint(client, 1000e6);
        vm.prank(client);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(client);
        id = reg.createMission(
            provider,
            IERC20(address(usdc)),
            100e6,
            uint64(block.timestamp + 30 days),
            7 days,
            MissionType.Legal,
            bytes32("spec")
        );

        Outcome[] memory empty = new Outcome[](0);
        vm.prank(client);
        eng.setDisputeConfig(id, 3, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dC, dP, 5, 2, empty);

        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(client);
        eng.openDispute(id);
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        eng.escalate(id);
        coord.fulfillLatest(1); // VRF callback seats the neutrals
    }

    function test_seatedArbitersAreLocked() public {
        uint256 id = _escalated();
        // a seated neutral cannot withdraw
        address seated = eng.getPanel(id).neutrals[0];
        vm.prank(seated);
        vm.expectRevert(ArbiterStake.Locked.selector);
        stake.withdraw(1);
        // defense is locked too
        vm.prank(dC);
        vm.expectRevert(ArbiterStake.Locked.selector);
        stake.withdraw(1);
    }

    // drives a mission to an open Approval ballot with a 5-seat panel (5 → 3 neutrals)
    function _escalated5() internal returns (uint256 id) {
        return _escalated5Max(2);
    }

    // same, with a caller-chosen maxResets (degraded-fallback trigger)
    function _escalated5Max(uint8 maxResets) internal returns (uint256 id) {
        usdc.mint(client, 1000e6);
        vm.prank(client);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(client);
        id = reg.createMission(
            provider,
            IERC20(address(usdc)),
            100e6,
            uint64(block.timestamp + 30 days),
            7 days,
            MissionType.Legal,
            bytes32("spec")
        );

        Outcome[] memory empty = new Outcome[](0);
        vm.prank(client);
        eng.setDisputeConfig(id, 5, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dC, dP, 5, maxResets, empty);

        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(client);
        eng.openDispute(id);
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        eng.escalate(id);
        coord.fulfillLatest(1); // VRF callback seats the neutrals
    }

    function _phase(uint256 id) internal view returns (uint8) {
        return uint8(eng.phase(id));
    }

    function test_abstainerSlashedSplitToDiligentAndSink() public {
        uint256 id = _escalated5();
        address[] memory ns = eng.getPanel(id).neutrals; // 3 neutrals
        // two vote, one abstains
        vm.prank(ns[0]);
        eng.approvalVote(id, true);
        vm.prank(ns[1]);
        eng.approvalVote(id, true);
        // ns[2] abstains; window lapses

        uint256 sinkUsdcBefore = usdc.balanceOf(address(0x5));
        uint256 absStakeBefore = stake.stakeOf(ns[2]);
        uint256 dil0Before = stake.stakeOf(ns[0]);
        uint256 dil1Before = stake.stakeOf(ns[1]);

        vm.warp(block.timestamp + eng.VOTE_WINDOW() + 1);
        vm.prank(client);
        eng.resetForAbstention(id); // slash is synchronous; redraw on the VRF callback
        coord.fulfillLatest(99);

        uint256 slashed = absStakeBefore / 2; // 50e6
        uint256 honest = (slashed * 5000) / 10000; // 25e6 split among 2 diligent
        uint256 per = honest / 2; // 12.5e6 each

        assertEq(stake.stakeOf(ns[2]), absStakeBefore - slashed);
        assertEq(stake.stakeOf(ns[0]), dil0Before + per);
        assertEq(stake.stakeOf(ns[1]), dil1Before + per);
        // sink gets sinkShare + honest dust
        assertEq(usdc.balanceOf(address(0x5)), sinkUsdcBefore + (slashed - per * 2));
    }

    function test_allAbstainAllToSink() public {
        uint256 id = _escalated5();
        address[] memory ns = eng.getPanel(id).neutrals; // 3 neutrals, none vote
        uint256 sinkBefore = usdc.balanceOf(address(0x5));
        uint256 expect;
        for (uint256 i; i < ns.length; i++) {
            expect += stake.stakeOf(ns[i]) / 2;
        }
        vm.warp(block.timestamp + eng.VOTE_WINDOW() + 1);
        vm.prank(client);
        eng.resetForAbstention(id);
        coord.fulfillLatest(7);
        assertEq(usdc.balanceOf(address(0x5)), sinkBefore + expect);
    }

    // ── Task 5: degraded fallback at maxResets ───────────────────────────────────

    function test_degradedResolveAtMaxResets() public {
        uint256 id = _escalated5Max(1); // one reset allowed, then degrade

        uint256 clientBefore = usdc.balanceOf(client);
        uint256 provBefore = usdc.balanceOf(provider);

        // reset #1 (all abstain) → resets becomes 1, panel redrawn
        vm.warp(block.timestamp + eng.VOTE_WINDOW() + 1);
        vm.prank(client);
        eng.resetForAbstention(id); // reset #1 is non-degraded ⇒ VRF redraw
        coord.fulfillLatest(2);
        assertEq(eng.resets(id), 1);
        assertTrue(_phase(id) != 3); // not yet Decided (Approval re-seats Panel phase)

        // reset #2 (all abstain again) → cap reached → degraded resolve to median rung
        vm.warp(block.timestamp + eng.VOTE_WINDOW() + 1);
        vm.prank(client);
        eng.resetForAbstention(id); // reset #2: cap reached ⇒ degraded resolve, no VRF draw

        assertEq(_phase(id), uint8(3)); // DisputePhase.Decided
        // default ladder median = 50/50 → both parties receive a leg of the escrow
        assertGt(usdc.balanceOf(client), clientBefore);
        assertGt(usdc.balanceOf(provider), provBefore);
        // a previously-seated arbiter can now withdraw (locks released)
        address seated = eng.getPanel(id).neutrals[0];
        vm.prank(seated);
        stake.withdraw(1); // does not revert
    }

    function test_resetRelocksReplacements() public {
        uint256 id = _escalated5(); // maxResets 2 → first reset redraws, no degrade
        address[] memory before = eng.getPanel(id).neutrals; // 3, none vote → all replaced
        vm.warp(block.timestamp + eng.VOTE_WINDOW() + 1);
        vm.prank(client);
        eng.resetForAbstention(id); // non-degraded ⇒ VRF redraw hands locks to replacements
        coord.fulfillLatest(5);
        address[] memory after_ = eng.getPanel(id).neutrals;

        // a leaver (replaced) is unlocked and may withdraw …
        for (uint256 i; i < before.length; i++) {
            bool stillSeated;
            for (uint256 j; j < after_.length; j++) {
                if (before[i] == after_[j]) stillSeated = true;
            }
            if (!stillSeated) {
                vm.prank(before[i]);
                stake.withdraw(1); // unlocked
                break;
            }
        }
        // … a replacement is now locked and may not.
        vm.prank(after_[0]);
        vm.expectRevert(ArbiterStake.Locked.selector);
        stake.withdraw(1);
    }
}
