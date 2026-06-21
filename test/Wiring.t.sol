// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../src/EscrowVault.sol";
import {ContractRegistry} from "../src/ContractRegistry.sol";
import {DisputeEngine} from "../src/DisputeEngine.sol";
import {ArbiterRegistry} from "../src/ArbiterRegistry.sol";
import {VRT} from "../src/VRT.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {IEscrowVault} from "../src/interfaces/IEscrowVault.sol";
import {IContractRegistry} from "../src/interfaces/IContractRegistry.sol";
import {IArbiterRegistry} from "../src/interfaces/IArbiterRegistry.sol";
import {IVrtVault} from "../src/interfaces/IVrtVault.sol";
import {IVRT} from "../src/interfaces/IVRT.sol";
import {MissionState, MissionType, VoteRegime, VotingMode, Outcome, IdentityKind} from "../src/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockVRFCoordinator} from "./mocks/MockVRFCoordinator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev A VRT stand-in whose mintUsage always reverts — proves the registry's
///      best-effort emission never bricks the core escrow flow.
contract RevertingVRT is IVRT {
    function mintUsage(address, uint256) external pure {
        revert("boom");
    }
}

/// @notice Phase 4 (part 2) — VRT usage emission wired into the live protocol:
///         client on accept (Active), provider on clean delivery, arbiters on verdict.
///         The registry is VRT's sole minter; the engine routes arbiter rewards through it.
contract WiringTest is Test {
    EscrowVault escrow;
    ContractRegistry reg;
    DisputeEngine eng;
    ArbiterRegistry arb;
    VRT vrt;
    VrtVault vrtVault;
    MockVRFCoordinator coord;
    MockERC20 usdc;

    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address dc = makeAddr("defenseClient");
    address dp = makeAddr("defenseProvider");

    bytes32 constant DOMAIN = keccak256("legal");
    uint256 constant ESCROW = 60_000e6; // 60k USDC (6 dec)
    uint64 deadline;
    uint64 constant REVIEW = 7 days;

    // mirror the registry/engine reward bases
    uint256 constant CLIENT_REWARD = ESCROW * 1e9; // 6e22 = 60_000 VRT
    uint256 constant PROVIDER_REWARD = 2e18;
    uint256 constant ARBITER_REWARD = 3e18;

    function setUp() public {
        usdc = new MockERC20();
        escrow = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(escrow)));
        arb = new ArbiterRegistry();
        coord = new MockVRFCoordinator();
        eng = new DisputeEngine(
            IContractRegistry(address(reg)), IArbiterRegistry(address(arb)), address(coord), bytes32(0), 1, 2_500_000, 3
        );
        vrtVault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vrtVault)));

        // wiring: escrow ↔ registry ↔ engine ↔ arbiters, and VRT minter = registry
        escrow.setController(address(reg));
        reg.setDisputeEngine(address(eng));
        arb.setUpdater(address(eng));
        vrtVault.setController(address(vrt));
        vrt.setMinter(address(reg));
        reg.setVrt(address(vrt));

        deadline = uint64(block.timestamp + 30 days);
        usdc.mint(client, ESCROW);
        vm.prank(client);
        usdc.approve(address(escrow), ESCROW);

        _registerArbiter(dc);
        _registerArbiter(dp);
        for (uint256 i; i < 6; i++) {
            _registerArbiter(makeAddr(string(abi.encodePacked("neutral", vm.toString(i)))));
        }
    }

    function _registerArbiter(address a) internal {
        bytes32[] memory d = new bytes32[](1);
        d[0] = DOMAIN;
        vm.prank(a);
        arb.register(IdentityKind.Human, d);
    }

    function _create() internal returns (uint256 id) {
        vm.prank(client);
        id = reg.createMission(
            provider, IERC20(address(usdc)), ESCROW, deadline, REVIEW, MissionType.Legal, bytes32("spec")
        );
    }

    // ── seam guards ───────────────────────────────────────────────────────────

    function test_setVrt_once() public {
        vm.expectRevert(ContractRegistry.VrtAlreadySet.selector);
        reg.setVrt(address(0xBEEF));
    }

    function test_setVrt_onlyDeployer() public {
        ContractRegistry fresh = new ContractRegistry(IEscrowVault(address(escrow)));
        vm.prank(client);
        vm.expectRevert(ContractRegistry.NotDeployer.selector);
        fresh.setVrt(address(vrt));
    }

    function test_mintArbiterReward_onlyEngine() public {
        vm.prank(client);
        vm.expectRevert(ContractRegistry.NotDisputeEngine.selector);
        reg.mintArbiterReward(dc, ARBITER_REWARD);
    }

    // ── happy-path emission ─────────────────────────────────────────────────────

    function test_client_rewardedOnAccept() public {
        uint256 id = _create();
        assertEq(vrt.balanceOf(client), 0, "no reward at createMission");
        vm.prank(provider);
        reg.acceptMission(id);
        assertEq(vrt.balanceOf(client), CLIENT_REWARD, "client rewarded once Active");
    }

    function test_provider_rewardedOnAcceptDelivery() public {
        uint256 id = _create();
        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(provider);
        reg.deliver(id, bytes32("work"));
        assertEq(vrt.balanceOf(provider), 0, "no reward before acceptance");
        vm.prank(client);
        reg.acceptDelivery(id);
        assertEq(vrt.balanceOf(provider), PROVIDER_REWARD, "provider rewarded on accept");
    }

    function test_provider_rewardedOnAutoAccept() public {
        uint256 id = _create();
        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(provider);
        reg.deliver(id, bytes32("work"));
        vm.warp(block.timestamp + REVIEW + 1);
        reg.claimAutoAccept(id); // permissionless
        assertEq(vrt.balanceOf(provider), PROVIDER_REWARD, "provider rewarded on auto-accept");
    }

    function test_arbiters_rewardedOnVerdict() public {
        // panelSize 3 (Approval) → 1 neutral; majority approve → O_min decided.
        uint256 id = _create();
        vm.prank(client);
        eng.setDisputeConfig(
            id, 3, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dc, dp, 5, 2, new Outcome[](0)
        );
        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(client);
        eng.openDispute(id);
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        eng.escalate(id);
        coord.fulfillLatest(4242); // VRF callback seats the neutral

        address[] memory ns = eng.getPanel(id).neutrals;
        assertEq(ns.length, 1, "3-size panel = 2 defense + 1 neutral");

        vm.prank(ns[0]);
        eng.approvalVote(id, true); // sole neutral approves → decided

        assertEq(uint8(_state(id)), uint8(MissionState.Resolved), "verdict resolved escrow");
        assertEq(vrt.balanceOf(dc), ARBITER_REWARD, "defenseClient rewarded");
        assertEq(vrt.balanceOf(dp), ARBITER_REWARD, "defenseProvider rewarded");
        assertEq(vrt.balanceOf(ns[0]), ARBITER_REWARD, "neutral rewarded");
    }

    // ── halving applies through the live path ───────────────────────────────────

    function test_emission_accountedAndHalvingTier() public {
        uint256 id = _create();
        vm.prank(provider);
        reg.acceptMission(id);
        // client got CLIENT_REWARD at tier 0 (< first 20M step), so emitted tracks it.
        assertEq(vrt.emitted(), CLIENT_REWARD);
        assertEq(vrt.totalSupply(), 5_000_000e18 + CLIENT_REWARD); // genesis + usage
    }

    // ── safety: emission must never brick the core flow ─────────────────────────

    function test_revertingMinterDoesNotBrickEscrow() public {
        // A fresh registry + escrow wired to a VRT whose mintUsage always reverts.
        EscrowVault e2 = new EscrowVault(address(this));
        ContractRegistry r2 = new ContractRegistry(IEscrowVault(address(e2)));
        e2.setController(address(r2));
        r2.setVrt(address(new RevertingVRT()));

        usdc.mint(client, ESCROW);
        vm.prank(client);
        usdc.approve(address(e2), ESCROW);
        vm.prank(client);
        uint256 id = r2.createMission(
            provider, IERC20(address(usdc)), ESCROW, deadline, REVIEW, MissionType.Legal, bytes32("spec")
        );
        // acceptMission mints to client — the mint reverts internally but is swallowed.
        vm.prank(provider);
        r2.acceptMission(id); // must NOT revert despite the reverting minter
        (,, MissionState s) = r2.missionParties(id);
        assertEq(uint8(s), uint8(MissionState.Active), "escrow flow survived emission failure");
    }

    function _state(uint256 id) internal view returns (MissionState s) {
        (,, s) = reg.missionParties(id);
    }
}
