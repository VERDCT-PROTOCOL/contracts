// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../../src/EscrowVault.sol";
import {ContractRegistry} from "../../src/ContractRegistry.sol";
import {DisputeEngine} from "../../src/DisputeEngine.sol";
import {ArbiterRegistry} from "../../src/ArbiterRegistry.sol";
import {IEscrowVault} from "../../src/interfaces/IEscrowVault.sol";
import {IContractRegistry} from "../../src/interfaces/IContractRegistry.sol";
import {IArbiterRegistry} from "../../src/interfaces/IArbiterRegistry.sol";
import {
    MissionState, MissionType, VoteRegime, VotingMode, Outcome, IdentityKind, ArbiterStatus
} from "../../src/Types.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockVRFCoordinator} from "../mocks/MockVRFCoordinator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Action handler: each call runs ONE full Approval dispute end-to-end (create →
///      config → accept → openDispute → warp → escalate → unanimous approve → Decided).
///      Because every call drives the dispute to a terminal verdict, BETWEEN calls there
///      should be NO seated arbiters — every registered arbiter must be back to Available.
///      Stake module is intentionally left UNWIRED so this suite isolates STATUS
///      restoration (CR-2) from stake locking.
contract VerdictHandler is Test {
    EscrowVault public escrow;
    ContractRegistry public reg;
    DisputeEngine public eng;
    ArbiterRegistry public arb;
    MockVRFCoordinator public coord;
    MockERC20 public usdc;

    address provider = makeAddr("v_provider");
    address public dc = makeAddr("v_defenseClient");
    address public dp = makeAddr("v_defenseProvider");
    bytes32 constant DOMAIN = keccak256("legal");
    uint256 constant ESCROW = 1_000e6;

    uint256[] public ids;

    constructor() {
        usdc = new MockERC20();
        escrow = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(escrow)));
        arb = new ArbiterRegistry();
        coord = new MockVRFCoordinator();
        eng = new DisputeEngine(
            IContractRegistry(address(reg)), IArbiterRegistry(address(arb)), address(coord), bytes32(0), 1, 2_500_000, 3
        );
        escrow.setController(address(reg));
        reg.setDisputeEngine(address(eng));
        arb.setUpdater(address(eng));
        // stake module deliberately unwired (CR-2 isolation)

        _register(dc);
        _register(dp);
        for (uint256 i; i < 8; i++) {
            _register(makeAddr(string(abi.encodePacked("v_neutral", vm.toString(i)))));
        }
    }

    function _register(address a) internal {
        bytes32[] memory d = new bytes32[](1);
        d[0] = DOMAIN;
        vm.prank(a);
        arb.register(IdentityKind.Human, d);
    }

    function allIds() external view returns (uint256[] memory) {
        return ids;
    }

    /// @notice One complete Approval dispute, voted unanimously approve → O_min verdict.
    function runApprovalDispute(uint256 seed) external {
        // create + fund (handler is the client)
        usdc.mint(address(this), ESCROW);
        usdc.approve(address(escrow), ESCROW);
        uint256 id = reg.createMission(
            provider, IERC20(address(usdc)), ESCROW, uint64(block.timestamp + 30 days), 7 days,
            MissionType.Legal, bytes32("spec")
        );
        ids.push(id);

        // config (client, still Signing), panelSize 3 ⇒ 1 neutral, Approval regime
        eng.setDisputeConfig(id, 3, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dc, dp, 5, 2, new Outcome[](0));

        vm.prank(provider);
        reg.acceptMission(id);

        eng.openDispute(id); // handler == client, a party
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        eng.escalate(id);
        coord.fulfillLatest(seed); // VRF callback seats the neutral

        address[] memory ns = eng.getPanel(id).neutrals;
        for (uint256 i; i < ns.length; i++) {
            vm.prank(ns[i]);
            eng.approvalVote(id, true); // unanimous approve → decide O_min once last votes
        }
    }
}

/// @notice INVARIANTS over the live arbitration system:
///   (1) ROSTER NON-EXHAUSTION (CR-2 regression): between fully-resolved disputes, every
///       registered arbiter is Available. On the un-fixed engine this FAILS — escalate sets
///       panelists Engaged but _unlockPanel restores only stake locks, never status, so the
///       drawable roster drains until escalate reverts protocol-wide. EXPECTED RED until the
///       CR-2 fix lands (restore setStatus(a, Available) in _unlockPanel).
///   (2) Σbps→escrow conservation through verdicts: vault USDC == Σ per-mission balance, so
///       a verdict's three-way split (refund+pay+penalty == 1e4) strands nothing.
contract RosterAndVerdictInvariant is Test {
    VerdictHandler handler;
    ArbiterRegistry arb;
    EscrowVault escrow;
    MockERC20 usdc;

    function setUp() public {
        handler = new VerdictHandler();
        arb = handler.arb();
        escrow = handler.escrow();
        usdc = handler.usdc();
        targetContract(address(handler));
    }

    function invariant_rosterReturnsToAvailable() public view {
        uint256 n = arb.arbiterCount();
        for (uint256 i; i < n; i++) {
            address a = arb.arbiterList(i);
            (, ArbiterStatus status,) = arb.arbiters(a);
            assertTrue(status == ArbiterStatus.Available, "arbiter stuck Engaged after verdict (CR-2)");
        }
    }

    function invariant_escrowConservedThroughVerdicts() public view {
        uint256[] memory ids = handler.allIds();
        uint256 sum;
        for (uint256 i; i < ids.length; i++) {
            sum += escrow.balanceOf(ids[i]);
        }
        assertEq(usdc.balanceOf(address(escrow)), sum, "vault USDC != Sum per-mission escrow");
    }
}
