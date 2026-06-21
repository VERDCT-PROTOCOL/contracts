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
import {MissionState, MissionType, VoteRegime, VotingMode, Outcome, IdentityKind} from "../src/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockVRFCoordinator} from "./mocks/MockVRFCoordinator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Phase 4 (part 3) — protocol take-rate: skim feeBps from PROVIDER payouts
///         (clean delivery + verdicts) into the VrtVault as USDC backing for VRT.
///         Client refunds are never skimmed. This is what makes VRT.redeem() worth
///         anything and unblocks the deferred arbiter-stake economics.
contract FeesTest is Test {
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
    uint256 constant ESCROW = 60_000e6;
    uint16 constant FEE_BPS = 250; // 2.5%
    uint64 deadline;
    uint64 constant REVIEW = 7 days;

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

        escrow.setController(address(reg));
        reg.setDisputeEngine(address(eng));
        arb.setUpdater(address(eng));
        vrtVault.setController(address(vrt));
        vrt.setMinter(address(reg));
        reg.setVrt(address(vrt));
        reg.setFee(FEE_BPS, address(vrtVault)); // wire the take-rate

        deadline = uint64(block.timestamp + 30 days);
        _fundClient();

        _registerArbiter(dc);
        _registerArbiter(dp);
        for (uint256 i; i < 6; i++) {
            _registerArbiter(makeAddr(string(abi.encodePacked("neutral", vm.toString(i)))));
        }
    }

    function _fundClient() internal {
        usdc.mint(client, ESCROW);
        vm.prank(client);
        usdc.approve(address(escrow), ESCROW);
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

    function _activeMission() internal returns (uint256 id) {
        id = _create();
        vm.prank(provider);
        reg.acceptMission(id);
    }

    // ── seam guards ─────────────────────────────────────────────────────────────

    function test_setFee_onlyOwner() public {
        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, client));
        reg.setFee(100, address(vrtVault));
    }

    /// @notice The one live knob is handed to a DAO via two-step ownership transfer; after
    ///         handoff the DAO controls the fee and the old deployer no longer can.
    function test_setFee_governanceHandoff() public {
        address dao = makeAddr("dao");
        reg.transferOwnership(dao); // owner (this) proposes
        vm.prank(dao);
        reg.acceptOwnership(); // two-step: DAO must accept (can't be bricked by a typo)
        assertEq(reg.owner(), dao);

        vm.prank(dao);
        reg.setFee(300, address(vrtVault));
        assertEq(reg.feeBps(), 300);

        // the former deployer/owner can no longer touch the knob
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        reg.setFee(100, address(vrtVault));
    }

    function test_setFee_cappedAntiRug() public {
        uint16 overCap = reg.MAX_FEE_BPS() + 1; // evaluate the getter before arming
        vm.expectRevert(ContractRegistry.BadFee.selector);
        reg.setFee(overCap, address(vrtVault));
    }

    function test_setFee_nonZeroNeedsSink() public {
        vm.expectRevert(ContractRegistry.BadFee.selector);
        reg.setFee(100, address(0));
    }

    // ── skim on clean delivery ──────────────────────────────────────────────────

    function test_fee_skimmedOnAcceptDelivery() public {
        uint256 id = _activeMission();
        vm.prank(provider);
        reg.deliver(id, bytes32("work"));
        vm.prank(client);
        reg.acceptDelivery(id);

        uint256 fee = ESCROW * FEE_BPS / 10_000; // 1_500e6
        assertEq(usdc.balanceOf(provider), ESCROW - fee, "provider nets escrow - fee");
        assertEq(usdc.balanceOf(address(vrtVault)), fee, "fee backs the VRT vault");
        assertEq(escrow.balanceOf(id), 0, "escrow fully drained");
    }

    function test_fee_makesVrtRedeemable() public {
        // Before any fee, the vault is empty ⇒ VRT has no floor.
        assertEq(vrt.valuePerVRT(), 0);

        uint256 id = _activeMission(); // mints client VRT (usage emission)
        vm.prank(provider);
        reg.deliver(id, bytes32("work"));
        vm.prank(client);
        reg.acceptDelivery(id); // skims fee → vault now backed

        assertGt(usdc.balanceOf(address(vrtVault)), 0, "vault backed by fee");
        assertGt(vrt.valuePerVRT(), 0, "VRT now has a real USDC floor");
    }

    // ── skim on a verdict (provider share only) ─────────────────────────────────

    function test_fee_skimmedOnVerdict_providerShareOnly() public {
        // Force a 100%-provider verdict (Approval majority → O_min is 100% CLIENT,
        // so instead drive a Delphi/explicit outcome). Simplest: use default O_max via
        // a custom single-step is overkill — drive Approval REJECT? That cascades to
        // Delphi. Easiest deterministic full-provider payout: settle by mediation is
        // refund-only. We use a verdict that pays the provider in full via Approval is
        // O_min(client). So assert on a 50/50 default-ladder Delphi outcome instead.
        uint256 id = _create();
        vm.prank(client);
        eng.setDisputeConfig(
            id, 3, VoteRegime.Delphi, VotingMode.Standard, DOMAIN, dc, dp, 5, 2, new Outcome[](0)
        );
        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(client);
        eng.openDispute(id);
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        eng.escalate(id);
        coord.fulfillLatest(4242); // VRF callback seats the neutral

        address neutral = eng.getPanel(id).neutrals[0];
        // outcome index 4 = O_max (0 refund, 100% provider) in the default ladder
        uint8 outIdx = 4;
        uint8 mention = 2;
        bytes32 salt = bytes32(uint256(1));
        vm.prank(neutral);
        eng.commitVote(id, keccak256(abi.encode(outIdx, mention, salt)));
        vm.prank(neutral);
        eng.revealVote(id, outIdx, mention, salt); // sole neutral → tally → O_max

        assertEq(uint8(_state(id)), uint8(MissionState.Resolved));
        uint256 fee = ESCROW * FEE_BPS / 10_000;
        assertEq(usdc.balanceOf(provider), ESCROW - fee, "provider verdict payout taxed");
        assertEq(usdc.balanceOf(address(vrtVault)), fee, "verdict fee backs the vault");
        assertEq(usdc.balanceOf(client), 0, "100%-provider verdict: client gets nothing");
    }

    // ── client refunds are NEVER skimmed ────────────────────────────────────────

    function test_fee_notSkimmedOnNonDeliveryRefund() public {
        uint256 id = _activeMission();
        vm.warp(uint256(deadline) + 1);
        reg.claimNonDelivery(id); // permissionless refund to client
        assertEq(usdc.balanceOf(client), ESCROW, "client fully refunded, untaxed");
        assertEq(usdc.balanceOf(address(vrtVault)), 0, "no fee on a refund");
    }

    function test_fee_notSkimmedOnCancel() public {
        uint256 id = _create(); // Signing, never accepted
        vm.prank(client);
        reg.cancelMission(id);
        assertEq(usdc.balanceOf(client), ESCROW, "cancel refunds in full, untaxed");
        assertEq(usdc.balanceOf(address(vrtVault)), 0);
    }

    function _state(uint256 id) internal view returns (MissionState s) {
        (,, s) = reg.missionParties(id);
    }
}
