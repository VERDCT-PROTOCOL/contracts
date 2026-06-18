// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../src/EscrowVault.sol";
import {ContractRegistry} from "../src/ContractRegistry.sol";
import {IEscrowVault} from "../src/interfaces/IEscrowVault.sol";
import {MissionState, MissionType} from "../src/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract Phase1Test is Test {
    EscrowVault vault;
    ContractRegistry reg;
    MockERC20 token;

    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address stranger = makeAddr("stranger");

    uint256 constant ESCROW = 50_000e6; // 50k "USDC"
    uint64 deadline;
    uint64 constant REVIEW = 7 days;

    function setUp() public {
        vault = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(vault)));
        vault.setController(address(reg));

        token = new MockERC20();
        token.mint(client, ESCROW);
        deadline = uint64(block.timestamp + 30 days);

        vm.prank(client);
        token.approve(address(vault), ESCROW); // client approves the VAULT
    }

    function _create() internal returns (uint256 id) {
        vm.prank(client);
        id = reg.createMission(provider, IERC20(address(token)), ESCROW, deadline, REVIEW, MissionType.Research, bytes32("spec"));
    }

    function _activeMission() internal returns (uint256 id) {
        id = _create();
        vm.prank(provider);
        reg.acceptMission(id);
    }

    // ── Scenario 2: deliver → client accepts → provider paid ──────────────────
    function test_S2_acceptDelivery() public {
        uint256 id = _activeMission();
        vm.prank(provider);
        reg.deliver(id, bytes32("file"));

        vm.prank(client);
        reg.acceptDelivery(id);

        assertEq(token.balanceOf(provider), ESCROW);
        assertEq(vault.balanceOf(id), 0);
        (, MissionState state,,,,,,,,,,) = reg.missions(id);
        assertEq(uint8(state), uint8(MissionState.Resolved));
    }

    // ── Scenario 2 (timer): auto-accept after review window ───────────────────
    function test_S2_autoAccept() public {
        uint256 id = _activeMission();
        vm.prank(provider);
        reg.deliver(id, bytes32("file"));

        vm.expectRevert(ContractRegistry.ReviewWindowOpen.selector);
        reg.claimAutoAccept(id);

        vm.warp(block.timestamp + REVIEW + 1);
        reg.claimAutoAccept(id); // permissionless
        assertEq(token.balanceOf(provider), ESCROW);
    }

    // ── Scenario 1: deadline passes, no delivery → client refunded ────────────
    function test_S1_nonDelivery() public {
        uint256 id = _activeMission();

        vm.expectRevert(ContractRegistry.DeadlineNotReached.selector);
        reg.claimNonDelivery(id);

        vm.warp(uint256(deadline) + 1);
        reg.claimNonDelivery(id); // permissionless
        assertEq(token.balanceOf(client), ESCROW);
        (, MissionState state,,,,,,,,,,) = reg.missions(id);
        assertEq(uint8(state), uint8(MissionState.Failed));
    }

    // ── Client cancels an unaccepted offer → refunded ─────────────────────────
    function test_cancelBeforeAccept() public {
        uint256 id = _create();
        assertEq(vault.balanceOf(id), ESCROW);
        vm.prank(client);
        reg.cancelMission(id);
        assertEq(token.balanceOf(client), ESCROW);
    }

    // ── Access control ────────────────────────────────────────────────────────
    function test_onlyProviderAccepts() public {
        uint256 id = _create();
        vm.prank(stranger);
        vm.expectRevert(ContractRegistry.NotProvider.selector);
        reg.acceptMission(id);
    }

    function test_onlyClientAcceptsDelivery() public {
        uint256 id = _activeMission();
        vm.prank(provider);
        reg.deliver(id, bytes32("file"));
        vm.prank(stranger);
        vm.expectRevert(ContractRegistry.NotClient.selector);
        reg.acceptDelivery(id);
    }

    function test_cannotDeliverBeforeActive() public {
        uint256 id = _create(); // still Signing
        vm.prank(provider);
        vm.expectRevert(ContractRegistry.WrongState.selector);
        reg.deliver(id, bytes32("file"));
    }

    // ── Vault is gated to the controller only ─────────────────────────────────
    function test_vaultReleaseOnlyController() public {
        uint256 id = _activeMission();
        vm.prank(stranger);
        vm.expectRevert(EscrowVault.NotController.selector);
        vault.release(id, stranger, ESCROW);
    }

    function test_controllerSetOnce() public {
        vm.expectRevert(EscrowVault.ControllerAlreadySet.selector);
        vault.setController(stranger);
    }

    // ── Scenario 5: mutual extension ──────────────────────────────────────────
    function test_extension_mutualRevisionReturnsToActive() public {
        uint256 id = _activeMission();
        vm.prank(provider);
        reg.deliver(id, bytes32("file")); // Delivered

        uint64 newDeadline = uint64(block.timestamp + 60 days);
        vm.prank(provider); // provider asks for more time
        reg.proposeExtension(id, newDeadline, 14 days);
        vm.prank(client); // counterparty co-signs
        reg.acceptExtension(id);

        (, MissionState state,,,,, uint64 dl,,,, bytes32 dhash, uint32 count) = reg.missions(id);
        assertEq(uint8(state), uint8(MissionState.Active)); // back to active for revision
        assertEq(dl, newDeadline);
        assertEq(dhash, bytes32(0)); // deliverable cleared
        assertEq(count, 1);
        assertEq(vault.balanceOf(id), ESCROW); // escrow untouched
    }

    function test_extension_proposerCannotSelfAccept() public {
        uint256 id = _activeMission();
        vm.prank(client);
        reg.proposeExtension(id, uint64(block.timestamp + 60 days), REVIEW);
        vm.prank(client);
        vm.expectRevert(ContractRegistry.NotCounterparty.selector);
        reg.acceptExtension(id);
    }

    function test_extension_strangerCannotPropose() public {
        uint256 id = _activeMission();
        vm.prank(stranger);
        vm.expectRevert(ContractRegistry.NotParty.selector);
        reg.proposeExtension(id, uint64(block.timestamp + 60 days), REVIEW);
    }

    function test_extension_noProposalReverts() public {
        uint256 id = _activeMission();
        vm.prank(client);
        vm.expectRevert(ContractRegistry.NoProposal.selector);
        reg.acceptExtension(id);
    }

    function test_extension_pastDeadlineReverts() public {
        uint256 id = _activeMission();
        vm.prank(client);
        vm.expectRevert(ContractRegistry.DeadlineInPast.selector);
        reg.proposeExtension(id, uint64(block.timestamp), REVIEW);
    }
}
