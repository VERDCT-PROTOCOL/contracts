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
import {
    MissionState, MissionType, VoteRegime, VotingMode, Outcome, IdentityKind, DisputePhase
} from "../src/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice CR-1 regression: panel-capture mitigations — synchronous draw (no VRF),
///         party-exclusion on the defense slots.
contract CR1PanelCaptureTest is Test {
    EscrowVault vault;
    ContractRegistry reg;
    DisputeEngine eng;
    ArbiterRegistry arb;
    MockERC20 token;

    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address dc = makeAddr("dc");
    address dp = makeAddr("dp");
    bytes32 constant DOMAIN = keccak256("legal");
    uint256 constant ESCROW = 10_000e6;
    uint64 deadline;

    function setUp() public {
        vault = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(vault)));
        arb = new ArbiterRegistry();
        eng = new DisputeEngine(
            IContractRegistry(address(reg)), IArbiterRegistry(address(arb))
        );
        vault.setController(address(reg));
        reg.setDisputeEngine(address(eng));
        arb.setUpdater(address(eng));

        token = new MockERC20();
        token.mint(client, ESCROW);
        deadline = uint64(block.timestamp + 30 days);
        vm.prank(client);
        token.approve(address(vault), ESCROW);

        _register(dc);
        _register(dp);
        for (uint256 i; i < 4; i++) {
            _register(makeAddr(string(abi.encodePacked("n", vm.toString(i)))));
        }
    }

    function _register(address a) internal {
        bytes32[] memory d = new bytes32[](1);
        d[0] = DOMAIN;
        vm.prank(a);
        arb.register(IdentityKind.Human, d);
    }

    function _signing() internal returns (uint256 id) {
        vm.prank(client);
        id = reg.createMission(provider, IERC20(address(token)), ESCROW, deadline, 7 days, MissionType.Legal, "spec");
    }

    // ── party-exclusion: a mission party may not be a defense arbiter ────────────

    function test_defenseCannotBeClient() public {
        uint256 id = _signing();
        vm.prank(client);
        vm.expectRevert(DisputeEngine.BadConfig.selector);
        eng.setDisputeConfig(id, 3, VoteRegime.Approval, VotingMode.Standard, DOMAIN, client, dp, 5, 2, new Outcome[](0));
    }

    function test_defenseCannotBeProvider() public {
        uint256 id = _signing();
        vm.prank(client);
        vm.expectRevert(DisputeEngine.BadConfig.selector);
        eng.setDisputeConfig(id, 3, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dc, provider, 5, 2, new Outcome[](0));
    }

    // ── synchronous draw: escalate seats the panel immediately ──────────────────

    function test_escalateSeatsPanelSynchronously() public {
        uint256 id = _signing();
        vm.prank(client);
        eng.setDisputeConfig(id, 3, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dc, dp, 5, 2, new Outcome[](0));
        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(client);
        eng.openDispute(id);
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        eng.escalate(id);

        // escalate is synchronous: panel is seated immediately, no VRF callback needed
        assertEq(uint8(eng.phase(id)), uint8(DisputePhase.Panel));
        assertEq(eng.getPanel(id).neutrals.length, 1); // panelSize 3 = 2 defense + 1 neutral
    }
}
