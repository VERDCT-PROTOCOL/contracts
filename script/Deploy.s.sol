// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {EscrowVault} from "../src/EscrowVault.sol";
import {ContractRegistry} from "../src/ContractRegistry.sol";
import {ArbiterRegistry} from "../src/ArbiterRegistry.sol";
import {DisputeEngine} from "../src/DisputeEngine.sol";
import {ArbiterStake} from "../src/ArbiterStake.sol";
import {VRT} from "../src/VRT.sol";
import {VrtVault} from "../src/VrtVault.sol";
import {IEscrowVault} from "../src/interfaces/IEscrowVault.sol";
import {IContractRegistry} from "../src/interfaces/IContractRegistry.sol";
import {IArbiterRegistry} from "../src/interfaces/IArbiterRegistry.sol";
import {IVrtVault} from "../src/interfaces/IVrtVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title VERDCT deploy + wire (HI-6)
/// @notice Encodes the canonical 22-step wiring order from docs/audit/cross-contract.md and
///         asserts every authority link on-chain BEFORE any ownership handoff. The single
///         actor that runs deployAndWire (this contract) is both the Ownable owner and the
///         deployer-gated wirer of every module, so the whole graph is wired atomically and
///         a partial/misordered wiring reverts the entire deploy.
/// @dev    Order dependencies that matter: setSink BEFORE any escalate (HI-4); setMinter
///         BEFORE setVrt (I-1). EscrowVault/VRT are now Ownable2Step (HI-5) so the DAO must
///         acceptOwnership() after this script for all four governed contracts.
contract Deploy is Script {
    struct Config {
        address usdc; // external token (USDC on Arbitrum)
        address vrfCoordinator; // Chainlink VRF v2.5 coordinator
        bytes32 vrfKeyHash; // VRF gas lane
        uint256 vrfSubId; // funded VRF subscription
        uint32 vrfCallbackGasLimit; // fulfillRandomWords budget
        uint16 vrfRequestConfirmations; // VRF confirmations
        uint16 feeBps; // protocol take-rate (0 ⇒ skip)
        address dao; // ownership handoff target (0 ⇒ skip handoff)
    }

    struct Deployed {
        EscrowVault escrow;
        ContractRegistry registry;
        ArbiterRegistry arbiters;
        DisputeEngine engine;
        ArbiterStake stake;
        VrtVault vrtVault;
        VRT vrt;
    }

    function run() external returns (Deployed memory d) {
        Config memory c = Config({
            usdc: vm.envAddress("USDC"),
            vrfCoordinator: vm.envAddress("VRF_COORDINATOR"),
            vrfKeyHash: vm.envBytes32("VRF_KEY_HASH"),
            vrfSubId: vm.envUint("VRF_SUB_ID"),
            vrfCallbackGasLimit: uint32(vm.envOr("VRF_CALLBACK_GAS_LIMIT", uint256(2_500_000))),
            vrfRequestConfirmations: uint16(vm.envOr("VRF_REQUEST_CONFIRMATIONS", uint256(3))),
            feeBps: uint16(vm.envOr("FEE_BPS", uint256(250))),
            dao: vm.envOr("DAO", address(0))
        });
        vm.startBroadcast();
        d = deployAndWire(c);
        vm.stopBroadcast();
    }

    /// @notice Deploy all eight contracts, wire the authority graph in canonical order,
    ///         assert it is fully wired, then (optionally) start the DAO handoff. Owner +
    ///         deployer of every module is this contract, so all set-once gates pass here.
    function deployAndWire(Config memory c) public returns (Deployed memory d) {
        require(c.usdc != address(0), "usdc unset");
        require(c.vrfCoordinator != address(0), "vrfCoordinator unset");
        address self = address(this);

        // ── deploy (constructor wiring is immutable) ──────────────────────────────
        d.escrow = new EscrowVault(self);
        d.registry = new ContractRegistry(IEscrowVault(address(d.escrow)));
        d.arbiters = new ArbiterRegistry();
        d.engine = new DisputeEngine(
            IContractRegistry(address(d.registry)),
            IArbiterRegistry(address(d.arbiters)),
            c.vrfCoordinator,
            c.vrfKeyHash,
            c.vrfSubId,
            c.vrfCallbackGasLimit,
            c.vrfRequestConfirmations
        );
        d.stake = new ArbiterStake(IERC20(c.usdc));
        d.vrtVault = new VrtVault(self, IERC20(c.usdc));
        d.vrt = new VRT(self, IERC20(c.usdc), IVrtVault(address(d.vrtVault)));

        // ── wire (order matters where noted) ──────────────────────────────────────
        d.escrow.setController(address(d.registry));
        d.registry.setDisputeEngine(address(d.engine));
        d.arbiters.setUpdater(address(d.engine));
        d.stake.setSlasher(address(d.engine));
        d.stake.setSink(address(d.vrtVault)); // BEFORE any escalate (HI-4)
        d.engine.setStake(address(d.stake));
        d.arbiters.setStakeModule(address(d.stake));
        d.vrtVault.setController(address(d.vrt));
        d.vrt.setMinter(address(d.registry)); // BEFORE setVrt (I-1)
        d.registry.setVrt(address(d.vrt));
        if (c.feeBps > 0) d.registry.setFee(c.feeBps, address(d.vrtVault));

        _assertFullyWired(d, c);

        // ── handoff (Ownable2Step: DAO must acceptOwnership() afterwards) ──────────
        if (c.dao != address(0)) {
            d.registry.transferOwnership(c.dao);
            d.vrtVault.transferOwnership(c.dao);
            d.escrow.transferOwnership(c.dao);
            d.vrt.transferOwnership(c.dao);
        }
    }

    /// @notice Revert unless every authority link (and its reverse) is set as expected.
    function _assertFullyWired(Deployed memory d, Config memory c) public view {
        require(d.escrow.controller() == address(d.registry), "escrow.controller");
        require(d.registry.disputeEngine() == address(d.engine), "registry.disputeEngine");
        require(address(d.registry.vrt()) == address(d.vrt), "registry.vrt");
        require(d.arbiters.updater() == address(d.engine), "arbiters.updater");
        require(address(d.arbiters.stakeModule()) == address(d.stake), "arbiters.stakeModule");
        require(address(d.engine.stake()) == address(d.stake), "engine.stake");
        require(d.stake.slasher() == address(d.engine), "stake.slasher");
        require(d.stake.sink() == address(d.vrtVault), "stake.sink");
        require(d.vrt.minter() == address(d.registry), "vrt.minter");
        require(d.vrtVault.controller() == address(d.vrt), "vrtVault.controller");
        if (c.feeBps > 0) require(d.registry.feeSink() == address(d.vrtVault), "registry.feeSink");
    }
}
