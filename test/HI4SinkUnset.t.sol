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
import {IdentityKind, MissionType, Outcome, VoteRegime, VotingMode} from "../src/Types.sol";

/// @notice HI-4 regression: stake module wired but its SINK left unset must NOT freeze a
///         dispute. _slashAbstainers degrades to reputation-only (was: payoutToSink reverts
///         ZeroSink → reset reverts → escrow frozen forever).
contract HI4SinkUnsetTest is Test {
    EscrowVault vault;
    ContractRegistry reg;
    ArbiterRegistry arb;
    DisputeEngine eng;
    ArbiterStake stake;
    MockVRFCoordinator coord;
    MockERC20 usdc;

    address client = address(0xC1);
    address provider = address(0x9);
    address dC = address(0xD0);
    address dP = address(0xD1);
    bytes32 constant DOMAIN = bytes32("web");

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
        stake.setSlasher(address(eng));
        // DELIBERATELY NOT calling stake.setSink(...) — the HI-4 trap.
        arb.setStakeModule(address(stake));
        eng.setStake(address(stake));

        _reg(dC);
        _reg(dP);
        for (uint160 i = 0; i < 9; i++) {
            _reg(address(0x1000 + i));
        }
    }

    function _reg(address a) internal {
        usdc.mint(a, 1000e6);
        vm.startPrank(a);
        usdc.approve(address(stake), type(uint256).max);
        stake.deposit(100e6);
        bytes32[] memory d = new bytes32[](1);
        d[0] = DOMAIN;
        arb.register(IdentityKind.Human, d);
        vm.stopPrank();
    }

    function test_resetDegradesWhenSinkUnset() public {
        assertEq(stake.sink(), address(0), "precondition: sink unset");

        usdc.mint(client, 1000e6);
        vm.prank(client);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(client);
        uint256 id = reg.createMission(
            provider, IERC20(address(usdc)), 100e6, uint64(block.timestamp + 30 days), 7 days, MissionType.Legal, "s"
        );
        vm.prank(client);
        eng.setDisputeConfig(id, 5, VoteRegime.Approval, VotingMode.Standard, DOMAIN, dC, dP, 5, 2, new Outcome[](0));
        vm.prank(provider);
        reg.acceptMission(id);
        vm.prank(client);
        eng.openDispute(id);
        vm.warp(block.timestamp + eng.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        eng.escalate(id);
        coord.fulfillLatest(1);

        address[] memory ns = eng.getPanel(id).neutrals; // 3 neutrals
        vm.prank(ns[0]);
        eng.approvalVote(id, true); // 1 votes, 2 abstain
        uint256 abstainerStakeBefore = stake.stakeOf(ns[1]);

        // window lapses → reset MUST NOT revert despite the unset sink
        vm.warp(block.timestamp + eng.VOTE_WINDOW() + 1);
        eng.resetForAbstention(id); // would previously revert ZeroSink
        coord.fulfillLatest(2);

        assertEq(eng.resets(id), 1, "reset did not complete");
        // monetary slash skipped (no sink) — stake intact ...
        assertEq(stake.stakeOf(ns[1]), abstainerStakeBefore, "stake slashed despite no sink");
        // ... but the reputation penalty still applied
        assertEq(arb.reputation(ns[1], DOMAIN), arb.BASE_REPUTATION() / 2, "reputation not penalised");
    }
}
