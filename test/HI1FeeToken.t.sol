// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {EscrowVault} from "../src/EscrowVault.sol";
import {ContractRegistry} from "../src/ContractRegistry.sol";
import {IEscrowVault} from "../src/interfaces/IEscrowVault.sol";
import {MissionType} from "../src/Types.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Token that burns a fee on every transfer ⇒ recipient receives less than `value`.
contract FeeOnTransferERC20 is ERC20 {
    uint256 public immutable feeBps;

    constructor(uint256 feeBps_) ERC20("Fee", "FEE") {
        feeBps = feeBps_;
    }

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value * feeBps / 10_000;
            super._update(from, to, value - fee);
            super._update(from, address(0xdead), fee);
        } else {
            super._update(from, to, value);
        }
    }
}

/// @notice HI-1 regression: a fee-on-transfer escrow token must be credited at the
///         ACTUALLY-received amount, so one mission can never over-credit and drain another
///         mission sharing the same physical token balance.
contract HI1FeeTokenTest is Test {
    EscrowVault vault;
    ContractRegistry reg;
    FeeOnTransferERC20 fee;

    address clientA = makeAddr("clientA");
    address clientB = makeAddr("clientB");
    address provider = makeAddr("provider");

    function setUp() public {
        vault = new EscrowVault(address(this));
        reg = new ContractRegistry(IEscrowVault(address(vault)));
        vault.setController(address(reg));
        fee = new FeeOnTransferERC20(1000); // 10% transfer fee
    }

    function _create(address client, uint256 amount) internal returns (uint256 id) {
        fee.mint(client, amount);
        vm.prank(client);
        fee.approve(address(vault), amount);
        vm.prank(client);
        id = reg.createMission(
            provider, IERC20(address(fee)), amount, uint64(block.timestamp + 30 days), 7 days, MissionType.Freelance, "s"
        );
    }

    function test_creditsReceivedNotRequested() public {
        uint256 id = _create(clientA, 1000e18);
        // 10% fee ⇒ vault received 900, must be credited 900 (not 1000)
        assertEq(vault.balanceOf(id), 900e18, "vault credited requested, not received");
        (,,,,, uint256 escrowAmount,,,,,,) = reg.missions(id);
        assertEq(escrowAmount, 900e18, "registry recorded requested, not received");
    }

    function test_oneMissionCannotDrainAnother() public {
        uint256 a = _create(clientA, 1000e18); // vault holds 900 for A
        uint256 b = _create(clientB, 1000e18); // vault holds another 900 for B
        assertEq(fee.balanceOf(address(vault)), 1800e18, "physical = sum of received");

        // cancel A: releases A's CREDITED 900 (not 1000) — cannot touch B's backing
        vm.prank(clientA);
        reg.cancelMission(a);

        // B's full credited balance is still intact and physically present
        assertEq(vault.balanceOf(b), 900e18, "B's accounting drained");
        // vault still holds B's 900 minus the transfer-fee on A's outgoing release
        assertGe(fee.balanceOf(address(vault)), vault.balanceOf(b), "vault under-backed for B");
    }
}
