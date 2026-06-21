// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../src/EscrowVault.sol";
import {ContractRegistry} from "../src/ContractRegistry.sol";
import {DisputeEngine} from "../src/DisputeEngine.sol";
import {ArbiterRegistry} from "../src/ArbiterRegistry.sol";
import {IEscrowVault} from "../src/interfaces/IEscrowVault.sol";
import {IContractRegistry} from "../src/interfaces/IContractRegistry.sol";
import {IArbiterRegistry} from "../src/interfaces/IArbiterRegistry.sol";
import {MissionState, MissionType, Outcome} from "../src/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockVRFCoordinator} from "./mocks/MockVRFCoordinator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Phase 2 v1 — bilateral mediation (spec §6.3/§6.4). No arbiters.
contract Phase2Test is Test {
    EscrowVault vault;
    ContractRegistry reg;
    DisputeEngine eng;
    ArbiterRegistry arb;
    MockERC20 token;

    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address stranger = makeAddr("stranger");

    uint256 constant ESCROW = 50_000e6;
    uint64 deadline;
    uint64 constant REVIEW = 7 days;

    function setUp() public {
        vault = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(vault)));
        arb = new ArbiterRegistry();
        eng = new DisputeEngine(
            IContractRegistry(address(reg)),
            IArbiterRegistry(address(arb)),
            address(new MockVRFCoordinator()), // mediation-only suite never draws a panel
            bytes32(0),
            1,
            2_500_000,
            3
        );
        vault.setController(address(reg));
        reg.setDisputeEngine(address(eng)); // deployer (this test) wires the engine
        arb.setUpdater(address(eng)); // engine is the arbiter registry's updater

        token = new MockERC20();
        token.mint(client, ESCROW);
        deadline = uint64(block.timestamp + 30 days);
        vm.prank(client);
        token.approve(address(vault), ESCROW);
    }

    function _activeMission() internal returns (uint256 id) {
        vm.prank(client);
        id = reg.createMission(provider, IERC20(address(token)), ESCROW, deadline, REVIEW, MissionType.Research, bytes32("spec"));
        vm.prank(provider);
        reg.acceptMission(id);
    }

    function _disputed() internal returns (uint256 id) {
        id = _activeMission();
        vm.prank(client);
        eng.openDispute(id);
    }

    function _state(uint256 id) internal view returns (MissionState s) {
        (,, s) = reg.missionParties(id);
    }

    // ── Happy path: open → propose → counterparty accepts → escrow split ──────
    function test_mediation_split_5050() public {
        uint256 id = _disputed();
        assertEq(uint8(_state(id)), uint8(MissionState.Disputed));

        vm.prank(provider);
        eng.proposeSettlement(id, 5000); // client refunded 50%
        vm.prank(client); // counterparty co-signs
        eng.acceptSettlement(id);

        assertEq(token.balanceOf(client), ESCROW / 2);
        assertEq(token.balanceOf(provider), ESCROW / 2);
        assertEq(vault.balanceOf(id), 0); // no dust stranded
        assertEq(uint8(_state(id)), uint8(MissionState.Resolved));
    }

    function test_mediation_fullRefund() public {
        uint256 id = _disputed();
        vm.prank(client);
        eng.proposeSettlement(id, 10_000); // O_min: all to client
        vm.prank(provider);
        eng.acceptSettlement(id);
        assertEq(token.balanceOf(client), ESCROW);
        assertEq(token.balanceOf(provider), 0);
        assertEq(vault.balanceOf(id), 0);
    }

    function test_mediation_fullPay() public {
        uint256 id = _disputed();
        vm.prank(client);
        eng.proposeSettlement(id, 0); // O_max: all to provider
        vm.prank(provider);
        eng.acceptSettlement(id);
        assertEq(token.balanceOf(provider), ESCROW);
        assertEq(token.balanceOf(client), 0);
    }

    // ── Can open a dispute from Delivered too ─────────────────────────────────
    function test_openFromDelivered() public {
        uint256 id = _activeMission();
        vm.prank(provider);
        reg.deliver(id, bytes32("file"));
        vm.prank(provider);
        eng.openDispute(id);
        assertEq(uint8(_state(id)), uint8(MissionState.Disputed));
    }

    // ── A dispute supersedes acceptDelivery (no double-spend window) ──────────
    function test_disputeBlocksAcceptDelivery() public {
        uint256 id = _activeMission();
        vm.prank(provider);
        reg.deliver(id, bytes32("file"));
        vm.prank(client);
        eng.openDispute(id);
        vm.prank(client);
        vm.expectRevert(ContractRegistry.WrongState.selector);
        reg.acceptDelivery(id);
    }

    function test_mediationDeadlineRecorded() public {
        uint256 id = _disputed();
        assertEq(eng.mediationDeadline(id), uint64(block.timestamp) + eng.MEDIATION_WINDOW());
    }

    // ── Access control & state guards ─────────────────────────────────────────
    function test_strangerCannotOpen() public {
        uint256 id = _activeMission();
        vm.prank(stranger);
        vm.expectRevert(DisputeEngine.NotParty.selector);
        eng.openDispute(id);
    }

    function test_cannotOpenFromSigning() public {
        vm.prank(client);
        uint256 id = reg.createMission(provider, IERC20(address(token)), ESCROW, deadline, REVIEW, MissionType.Research, bytes32("spec"));
        vm.prank(client);
        vm.expectRevert(DisputeEngine.WrongState.selector);
        eng.openDispute(id); // still Signing
    }

    function test_strangerCannotPropose() public {
        uint256 id = _disputed();
        vm.prank(stranger);
        vm.expectRevert(DisputeEngine.NotParty.selector);
        eng.proposeSettlement(id, 5000);
    }

    function test_proposerCannotSelfAccept() public {
        uint256 id = _disputed();
        vm.prank(client);
        eng.proposeSettlement(id, 3000);
        vm.prank(client);
        vm.expectRevert(DisputeEngine.NotCounterparty.selector);
        eng.acceptSettlement(id);
    }

    function test_acceptWithNoProposalReverts() public {
        uint256 id = _disputed();
        vm.prank(provider);
        vm.expectRevert(DisputeEngine.NoSettlement.selector);
        eng.acceptSettlement(id);
    }

    function test_proposeBadBpsReverts() public {
        uint256 id = _disputed();
        vm.prank(client);
        vm.expectRevert(DisputeEngine.InvalidBps.selector);
        eng.proposeSettlement(id, 10_001);
    }

    // ── The registry seam is gated to the engine only ────────────────────────
    function test_markDisputedOnlyEngine() public {
        uint256 id = _activeMission();
        vm.prank(stranger);
        vm.expectRevert(ContractRegistry.NotDisputeEngine.selector);
        reg.markDisputed(id);
    }

    function test_resolveDisputeOnlyEngine() public {
        uint256 id = _disputed();
        vm.prank(stranger);
        vm.expectRevert(ContractRegistry.NotDisputeEngine.selector);
        reg.resolveDispute(id, Outcome({refundClientBps: 5000, payProviderBps: 5000, providerPenaltyBps: 0}));
    }

    function test_disputeEngineSetOnce() public {
        vm.expectRevert(ContractRegistry.DisputeEngineAlreadySet.selector);
        reg.setDisputeEngine(stranger);
    }

    function test_setDisputeEngineOnlyDeployer() public {
        // fresh registry with no engine wired; stranger must not be able to wire it
        ContractRegistry reg2 = new ContractRegistry(IEscrowVault(address(vault)));
        vm.prank(stranger);
        vm.expectRevert(ContractRegistry.NotDeployer.selector);
        reg2.setDisputeEngine(stranger);
    }

    // ── Latest proposal overwrites ────────────────────────────────────────────
    function test_latestProposalWins() public {
        uint256 id = _disputed();
        vm.prank(client);
        eng.proposeSettlement(id, 2000);
        vm.prank(provider); // provider counter-offers
        eng.proposeSettlement(id, 8000);
        vm.prank(client); // client accepts provider's counter
        eng.acceptSettlement(id);
        assertEq(token.balanceOf(client), (ESCROW * 8000) / 10_000);
        assertEq(token.balanceOf(provider), ESCROW - (ESCROW * 8000) / 10_000);
    }
}
