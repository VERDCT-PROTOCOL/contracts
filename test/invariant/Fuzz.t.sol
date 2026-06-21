// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../../src/EscrowVault.sol";
import {ContractRegistry} from "../../src/ContractRegistry.sol";
import {DisputeEngine} from "../../src/DisputeEngine.sol";
import {ArbiterRegistry} from "../../src/ArbiterRegistry.sol";
import {ArbiterStake} from "../../src/ArbiterStake.sol";
import {VRT} from "../../src/VRT.sol";
import {VrtVault} from "../../src/VrtVault.sol";
import {IEscrowVault} from "../../src/interfaces/IEscrowVault.sol";
import {IContractRegistry} from "../../src/interfaces/IContractRegistry.sol";
import {IArbiterRegistry} from "../../src/interfaces/IArbiterRegistry.sol";
import {IVrtVault} from "../../src/interfaces/IVrtVault.sol";
import {
    MissionState, MissionType, VoteRegime, VotingMode, Outcome, IdentityKind, ArbiterStatus
} from "../../src/Types.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockVRFCoordinator} from "../mocks/MockVRFCoordinator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice FUZZ: ArbiterRegistry.drawPanel gas vs roster size (ME-7 / unbounded growth).
///         _candidates is O(n) over the whole roster; this characterizes the gas ceiling so
///         a future cap (or VRF migration) has a baseline. The test deliberately impersonates
///         the updater to call drawPanel directly.
contract DrawPanelGasFuzz is Test {
    ArbiterRegistry arb;
    bytes32 constant DOMAIN = keccak256("legal");

    function setUp() public {
        arb = new ArbiterRegistry();
        arb.setUpdater(address(this)); // this == updater, can drawPanel
    }

    function testFuzz_drawPanel_gasBounded(uint16 rosterSize) public {
        uint256 n = bound(rosterSize, 3, 400);
        bytes32[] memory d = new bytes32[](1);
        d[0] = DOMAIN;
        for (uint256 i; i < n; i++) {
            address a = address(uint160(0x1000 + i));
            vm.prank(a);
            arb.register(IdentityKind.Human, d);
        }
        address[] memory excludes = new address[](0);

        uint256 g0 = gasleft();
        address[] memory chosen = arb.drawPanel(DOMAIN, 3, uint256(keccak256("seed")), excludes);
        uint256 used = g0 - gasleft();

        assertEq(chosen.length, 3, "drew 3 neutrals");
        // O(n) draw stays well under an Arbitrum block even at 400 arbiters — but it IS
        // unbounded: this is the documented ceiling, not a guarantee for arbitrary n.
        assertLt(used, 30_000_000, "drawPanel gas exceeded 30M");
    }
}

/// @notice FUZZ: DisputeEngine._slashAbstainers split + conservation (HI-3 / slice 6).
///         Drives a real escalated Approval panel (5 → 3 neutrals) with stake WIRED; one
///         neutral votes, two abstain, then resetForAbstention slashes. Asserts: total
///         capital (Σ stake + sink USDC) is conserved across the slash, and each abstainer
///         loses exactly floor(stake/2). Fuzzes the common stake level.
contract SlashAbstainersFuzz is Test {
    EscrowVault escrow;
    ContractRegistry reg;
    DisputeEngine eng;
    ArbiterRegistry arb;
    ArbiterStake stake;
    VrtVault sink; // the slash sink (a plain USDC holder)
    MockVRFCoordinator coord;
    MockERC20 usdc;

    address client = makeAddr("f_client");
    address provider = makeAddr("f_provider");
    address dc = makeAddr("f_dc");
    address dp = makeAddr("f_dp");
    bytes32 constant DOMAIN = keccak256("legal");
    uint256 constant ESCROW = 1_000e6;

    address[] neutrals; // 8 registered candidate neutrals

    function setUp() public {
        usdc = new MockERC20();
        escrow = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(escrow)));
        arb = new ArbiterRegistry();
        coord = new MockVRFCoordinator();
        eng = new DisputeEngine(
            IContractRegistry(address(reg)), IArbiterRegistry(address(arb)), address(coord), bytes32(0), 1, 2_500_000, 3
        );
        stake = new ArbiterStake(IERC20(address(usdc)));
        sink = new VrtVault(address(this), IERC20(address(usdc)));

        escrow.setController(address(reg));
        reg.setDisputeEngine(address(eng));
        arb.setUpdater(address(eng));
        stake.setSlasher(address(eng));
        stake.setSink(address(sink));
        eng.setStake(address(stake));
        arb.setStakeModule(address(stake));
    }

    function _register(address a) internal {
        bytes32[] memory d = new bytes32[](1);
        d[0] = DOMAIN;
        vm.prank(a);
        arb.register(IdentityKind.Human, d);
    }

    function _fund(address a, uint256 amt) internal {
        usdc.mint(a, amt);
        vm.startPrank(a);
        usdc.approve(address(stake), amt);
        stake.deposit(amt);
        vm.stopPrank();
    }

    function _sumStake(address[] memory all) internal view returns (uint256 s) {
        for (uint256 i; i < all.length; i++) s += stake.stakeOf(all[i]);
    }

    function testFuzz_slashAbstainers_conservesAndHalves(uint256 stakeAmt) public {
        stakeAmt = bound(stakeAmt, stake.MIN_STAKE(), 1_000_000e6);

        // stake THEN register: with the stake module wired, register() itself gates on
        // >= MIN_STAKE, so funds must land first. dc, dp, + 8 neutrals (3 seated + redraw spare).
        _fund(dc, stakeAmt);
        _fund(dp, stakeAmt);
        _register(dc);
        _register(dp);
        for (uint256 i; i < 8; i++) {
            address a = address(uint160(0x2000 + i));
            neutrals.push(a);
            _fund(a, stakeAmt);
            _register(a);
        }

        // mission → config (panelSize 5 ⇒ 3 neutrals) → dispute → escalate
        usdc.mint(client, ESCROW);
        vm.prank(client);
        usdc.approve(address(escrow), ESCROW);
        vm.prank(client);
        uint256 id = reg.createMission(
            provider, IERC20(address(usdc)), ESCROW, uint64(block.timestamp + 30 days), 7 days,
            MissionType.Legal, bytes32("spec")
        );
        vm.prank(client);
        eng.setDisputeConfig(id, 5, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dc, dp, 5, 3, new Outcome[](0));
        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(client);
        eng.openDispute(id);
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        eng.escalate(id);
        coord.fulfillLatest(12345); // VRF callback seats the 3 neutrals

        address[] memory seated = eng.getPanel(id).neutrals;
        assertEq(seated.length, 3, "5-panel = 2 defense + 3 neutrals");

        // one neutral votes (diligent), two abstain
        vm.prank(seated[0]);
        eng.approvalVote(id, true);

        // build the full set of stake-holders for the conservation snapshot
        address[] memory all = new address[](10);
        all[0] = dc;
        all[1] = dp;
        for (uint256 i; i < 8; i++) all[2 + i] = neutrals[i];

        uint256 abst1 = stake.stakeOf(seated[1]);
        uint256 abst2 = stake.stakeOf(seated[2]);
        uint256 capitalBefore = _sumStake(all) + usdc.balanceOf(address(sink));

        // window lapses ⇒ slash the two abstainers (slash is synchronous, pre-callback)
        vm.warp(block.timestamp + eng.VOTE_WINDOW() + 1);
        eng.resetForAbstention(id);
        coord.fulfillLatest(999); // VRF redraw (no stake movement)

        uint256 capitalAfter = _sumStake(all) + usdc.balanceOf(address(sink));
        assertEq(capitalAfter, capitalBefore, "slash leaked/created capital");
        assertEq(stake.stakeOf(seated[1]), abst1 - abst1 / 2, "abstainer1 not halved");
        assertEq(stake.stakeOf(seated[2]), abst2 - abst2 / 2, "abstainer2 not halved");
    }
}

/// @notice FUZZ: VrtVault.redeemShare pro-rata correctness (ME-2 / floor preservation).
///         Fuzzes vault balance, supply, and redeem amount; asserts the payout equals
///         floor(balance*amount/supply), never exceeds balance, and leaves the floor intact.
contract RedeemShareFuzz is Test {
    VRT vrt;
    VrtVault vault;
    MockERC20 usdc;
    address holder = makeAddr("rs_holder");

    function setUp() public {
        usdc = new MockERC20();
        vault = new VrtVault(address(this), IERC20(address(usdc)));
        vrt = new VRT(address(this), IERC20(address(usdc)), IVrtVault(address(vault)));
        vault.setController(address(vrt));
        vrt.setMinter(address(this));
    }

    function testFuzz_redeemShare_proRata(uint256 vaultBal, uint256 mintAmt, uint256 redeemAmt) public {
        // genesis (5M) is already minted to address(this); add a fuzzed usage mint to holder
        mintAmt = bound(mintAmt, 1e18, 50_000_000e18); // within EMISSION_CAP (95M)
        vrt.mintUsage(holder, mintAmt);
        vaultBal = bound(vaultBal, 0, 100_000_000e6);
        usdc.mint(address(vault), vaultBal);

        uint256 hbal = vrt.balanceOf(holder);
        redeemAmt = bound(redeemAmt, 1, hbal);

        uint256 supply = vrt.totalSupply();
        uint256 expectPay = usdc.balanceOf(address(vault)) * redeemAmt / supply;
        uint256 floorBefore = vrt.valuePerVRT();

        vm.prank(holder);
        vrt.redeem(redeemAmt);

        assertEq(usdc.balanceOf(holder), expectPay, "payout != floor(bal*amt/supply)");
        assertLe(expectPay, vaultBal, "paid more than the vault held");
        // floor preserved for the remaining holders (supply stays >= genesis > 0)
        assertGe(vrt.valuePerVRT(), floorBefore, "redeem lowered the floor");
    }
}
