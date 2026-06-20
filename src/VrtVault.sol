// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IVrtVault} from "./interfaces/IVrtVault.sol";

/// @title VrtVault
/// @notice Closed USDC treasury backing VRT redemptions. Mirrors EscrowVault:
///         isolated custody, single set-once controller (the VRT contract), no
///         business logic. The only inflow is plain USDC transfers (protocol fees,
///         later); a donation only raises value-per-VRT, so there is no deposit gate.
/// @dev    Storage append-only (UUPS retrofit deferred). Non-fee-on-transfer USDC.
contract VrtVault is IVrtVault, Ownable {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    /// @notice Authorized caller (the VRT contract).
    address public controller;

    error NotController();
    error ControllerAlreadySet();
    error ZeroController();

    event ControllerSet(address indexed controller);
    event Paid(address indexed to, uint256 amount);

    modifier onlyController() {
        if (msg.sender != controller) revert NotController();
        _;
    }

    constructor(address owner_, IERC20 usdc_) Ownable(owner_) {
        usdc = usdc_;
    }

    /// @notice Set once, by owner, after VRT is deployed.
    function setController(address controller_) external onlyOwner {
        if (controller != address(0)) revert ControllerAlreadySet();
        if (controller_ == address(0)) revert ZeroController();
        controller = controller_;
        emit ControllerSet(controller_);
    }

    /// @inheritdoc IVrtVault
    function pay(address to, uint256 amount) external onlyController {
        usdc.safeTransfer(to, amount);
        emit Paid(to, amount);
    }
}
