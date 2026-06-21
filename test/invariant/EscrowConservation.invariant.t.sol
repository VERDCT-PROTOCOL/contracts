// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EscrowVault} from "../../src/EscrowVault.sol";
import {ContractRegistry} from "../../src/ContractRegistry.sol";
import {IEscrowVault} from "../../src/interfaces/IEscrowVault.sol";
import {MissionState, MissionType} from "../../src/Types.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev State-aware handler driving the full happy/cancel/non-delivery mission lifecycle
///      with a single (non-fee) USDC. Each action reads the target mission's state and
///      performs only a valid transition, returning early otherwise — so the invariant
///      fuzzer spends its budget reaching deep states instead of bouncing off WrongState.
///      Fees ARE wired (feeSink is a plain address) to exercise the skim release path.
contract EscrowHandler is Test {
    ContractRegistry public reg;
    EscrowVault public escrow;
    MockERC20 public usdc;
    address public feeSink = makeAddr("feeSink");

    address client = makeAddr("client");
    address provider = makeAddr("provider");

    uint256[] public ids;

    constructor(ContractRegistry reg_, EscrowVault escrow_, MockERC20 usdc_) {
        reg = reg_;
        escrow = escrow_;
        usdc = usdc_;
    }

    function allIds() external view returns (uint256[] memory) {
        return ids;
    }

    function _state(uint256 id) internal view returns (MissionState s) {
        (,, s) = reg.missionParties(id);
    }

    function _pick(uint256 seed) internal view returns (uint256 id, bool ok) {
        if (ids.length == 0) return (0, false);
        return (ids[seed % ids.length], true);
    }

    function createMission(uint256 amount) external {
        amount = bound(amount, 1, 1_000_000e6);
        usdc.mint(client, amount);
        vm.prank(client);
        usdc.approve(address(escrow), amount);
        vm.prank(client);
        uint256 id = reg.createMission(
            provider,
            IERC20(address(usdc)),
            amount,
            uint64(block.timestamp + 30 days),
            7 days,
            MissionType.Freelance,
            bytes32("spec")
        );
        ids.push(id);
    }

    function acceptMission(uint256 seed) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok || _state(id) != MissionState.Signing) return;
        vm.prank(provider);
        reg.acceptMission(id);
    }

    function cancelMission(uint256 seed) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok || _state(id) != MissionState.Signing) return;
        vm.prank(client);
        reg.cancelMission(id);
    }

    function deliver(uint256 seed) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok || _state(id) != MissionState.Active) return;
        vm.prank(provider);
        reg.deliver(id, bytes32("work"));
    }

    function acceptDelivery(uint256 seed) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok || _state(id) != MissionState.Delivered) return;
        vm.prank(client);
        reg.acceptDelivery(id);
    }

    function claimNonDelivery(uint256 seed) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok || _state(id) != MissionState.Active) return;
        // deadline gate is the contract's; try/catch lets it decide (no fragile struct decode)
        try reg.claimNonDelivery(id) {} catch {}
    }

    function claimAutoAccept(uint256 seed) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok || _state(id) != MissionState.Delivered) return;
        try reg.claimAutoAccept(id) {} catch {}
    }

    function warp(uint256 dt) external {
        dt = bound(dt, 1 hours, 45 days);
        vm.warp(block.timestamp + dt);
    }
}

/// @notice INVARIANT: the EscrowVault's physical USDC balance equals the sum of its
///         per-mission accounting (Σ balanceOf[id]). Holds on every exit path
///         (accept/cancel/non-delivery/dispute) and through the fee skim, because every
///         deposit pulls exactly `amount` and every release pushes exactly what it
///         decrements. Proves no mission's escrow can be over- or under-backed.
contract EscrowConservationInvariant is Test {
    EscrowVault escrow;
    ContractRegistry reg;
    MockERC20 usdc;
    EscrowHandler handler;

    function setUp() public {
        usdc = new MockERC20();
        escrow = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(escrow)));
        escrow.setController(address(reg));
        handler = new EscrowHandler(reg, escrow, usdc);
        reg.setFee(250, handler.feeSink()); // 2.5% skim to exercise the fee release path

        targetContract(address(handler));
    }

    function invariant_vaultBalanceBacksAllMissions() public view {
        uint256[] memory ids = handler.allIds();
        uint256 sum;
        for (uint256 i; i < ids.length; i++) {
            sum += escrow.balanceOf(ids[i]);
        }
        assertEq(usdc.balanceOf(address(escrow)), sum, "vault USDC != Sum per-mission escrow");
    }
}
