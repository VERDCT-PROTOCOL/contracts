// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    MissionState, MissionType, VoteRegime, VotingMode, Outcome, IdentityKind
} from "../src/Types.sol";

/// @notice HI-6: the deploy+wire script wires the full authority graph in canonical order,
///         asserts it on-chain (deployAndWire reverts on any gap), and the resulting system
///         runs a dispute end-to-end. Also covers the Ownable2Step DAO handoff.
contract DeployTest is Test {
    Deploy deployer;
    MockERC20 usdc;
    function setUp() public {
        deployer = new Deploy();
        usdc = new MockERC20();
    }

    function _cfg(address dao) internal view returns (Deploy.Config memory) {
        return Deploy.Config({
            usdc: address(usdc),
            feeBps: 250,
            arbFeeBps: 500,
            creator: address(0),
            dao: dao
        });
    }

    /// @dev deployAndWire sets every owner to msg.sender and then makes the owner-gated wiring
    ///      calls from the Deploy contract itself. So the caller of deployAndWire must BE the
    ///      Deploy contract — exactly as production `run()` arranges (owner == broadcaster ==
    ///      the address that issues the wiring txs). Prank as `deployer` to reproduce that.
    function _deploy(Deploy.Config memory c) internal returns (Deploy.Deployed memory) {
        vm.prank(address(deployer));
        return deployer.deployAndWire(c);
    }

    function test_deployWiresEverything() public {
        // deployAndWire runs _assertFullyWired internally; a gap would revert here.
        Deploy.Deployed memory d = _deploy(_cfg(address(0)));
        assertEq(d.escrow.controller(), address(d.registry));
        assertEq(d.registry.disputeEngine(), address(d.engine));
        assertEq(address(d.registry.vrt()), address(d.vrt));
        assertEq(d.arbiters.updater(), address(d.engine));
        assertEq(address(d.arbiters.stakeModule()), address(d.stake));
        assertEq(address(d.engine.stake()), address(d.stake));
        assertEq(d.stake.slasher(), address(d.engine));
        assertEq(d.stake.sink(), address(d.vrtVault));
        assertEq(d.vrt.minter(), address(d.registry));
        assertEq(d.vrtVault.controller(), address(d.vrt));
        assertEq(d.registry.feeSink(), address(d.vrtVault));
    }

    /// @notice The genesis 5M VRT is forwarded to the creator, not stranded at the script.
    function test_genesisForwardedToCreator() public {
        address creator = makeAddr("creator");
        Deploy.Config memory c = _cfg(address(0));
        c.creator = creator;
        Deploy.Deployed memory d = _deploy(c);
        assertEq(d.vrt.balanceOf(creator), d.vrt.GENESIS(), "creator holds the genesis premint");
        assertEq(d.vrt.balanceOf(address(deployer)), 0, "nothing stranded at the script");
    }

    function test_handoffIsTwoStep() public {
        address dao = makeAddr("dao");
        Deploy.Deployed memory d = _deploy(_cfg(dao));
        // transfer started but not yet accepted (Ownable2Step) — script keeps no live admin
        assertEq(d.registry.pendingOwner(), dao);
        assertEq(d.vrtVault.pendingOwner(), dao);
        assertEq(d.escrow.pendingOwner(), dao);
        assertEq(d.vrt.pendingOwner(), dao);

        vm.startPrank(dao);
        d.registry.acceptOwnership();
        d.vrtVault.acceptOwnership();
        d.escrow.acceptOwnership();
        d.vrt.acceptOwnership();
        vm.stopPrank();
        assertEq(d.registry.owner(), dao);
        assertEq(d.vrt.owner(), dao);
    }

    /// @notice The deployed + wired system runs a full Approval dispute to a verdict.
    function test_deployedSystemRunsDispute() public {
        Deploy.Deployed memory d = _deploy(_cfg(address(0)));
        bytes32 domain = keccak256("legal");
        address client = makeAddr("client");
        address provider = makeAddr("provider");
        address dc = makeAddr("dc");
        address dp = makeAddr("dp");

        // stake + register a pool (stake module is wired ⇒ register gates on MIN_STAKE)
        _stakeAndRegister(d, dc, domain);
        _stakeAndRegister(d, dp, domain);
        for (uint160 i; i < 4; i++) _stakeAndRegister(d, address(0x7000 + i), domain);

        uint256 escrow = 1_000e6;
        usdc.mint(client, escrow);
        vm.prank(client);
        usdc.approve(address(d.escrow), escrow);
        vm.prank(client);
        uint256 id = d.registry.createMission(
            provider, IERC20(address(usdc)), escrow, uint64(block.timestamp + 30 days), 7 days, MissionType.Legal, "s"
        );
        vm.prank(client);
        d.engine.setDisputeConfig(id, 3, VoteRegime.Approval, VotingMode.Standard, domain, dc, dp, 5, 2, new Outcome[](0));
        vm.prank(provider);
        d.registry.acceptMission(id);
        vm.prank(client);
        d.engine.openDispute(id);
        vm.warp(block.timestamp + d.engine.MEDIATION_WINDOW() + 1);
        vm.prank(client);
        d.engine.escalate(id);

        address neutral = d.engine.getPanel(id).neutrals[0];
        vm.prank(neutral);
        d.engine.approvalVote(id, true); // sole neutral approves → O_min verdict

        (,, MissionState s) = d.registry.missionParties(id);
        assertEq(uint8(s), uint8(MissionState.Resolved), "deployed system did not resolve the dispute");
    }

    function _stakeAndRegister(Deploy.Deployed memory d, address a, bytes32 domain) internal {
        usdc.mint(a, 1000e6);
        vm.startPrank(a);
        usdc.approve(address(d.stake), type(uint256).max);
        d.stake.deposit(100e6);
        bytes32[] memory dm = new bytes32[](1);
        dm[0] = domain;
        d.arbiters.register(IdentityKind.Human, dm);
        vm.stopPrank();
    }
}
