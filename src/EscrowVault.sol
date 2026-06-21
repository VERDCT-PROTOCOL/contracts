// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IEscrowVault} from "./interfaces/IEscrowVault.sol";

/// @title EscrowVault
/// @notice Isolated custody of escrowed funds, keyed by missionId. Deliberately
///         minimal: it holds and moves tokens on the controller's instruction and
///         does no business logic. Isolating funds keeps the high-value attack
///         surface small.
/// @dev    Storage is append-only (UUPS retrofit comes at Phase 4 — see README).
///         Assumes non-fee-on-transfer tokens (USDC); fee tokens would desync
///         `balanceOf` from real holdings.
contract EscrowVault is IEscrowVault, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Authorized caller (ContractRegistry; later also DisputeEngine).
    address public controller;
    /// @notice Token escrowed per mission (fixed on first deposit).
    mapping(uint256 => IERC20) public token;
    /// @notice Escrow held per mission.
    mapping(uint256 => uint256) public balanceOf;

    error NotController();
    error ControllerAlreadySet();
    error ZeroController();
    error TokenMismatch();
    error InsufficientEscrow();

    event ControllerSet(address indexed controller);
    event Deposited(uint256 indexed missionId, address indexed from, address token, uint256 amount);
    event Released(uint256 indexed missionId, address indexed to, uint256 amount);

    modifier onlyController() {
        if (msg.sender != controller) revert NotController();
        _;
    }

    constructor(address owner_) Ownable(owner_) {}

    /// @notice Set once, by owner, after the registry is deployed.
    function setController(address controller_) external onlyOwner {
        if (controller != address(0)) revert ControllerAlreadySet();
        if (controller_ == address(0)) revert ZeroController();
        controller = controller_;
        emit ControllerSet(controller_);
    }

    /// @inheritdoc IEscrowVault
    /// @dev SECURITY INVARIANT: a controller MUST only pass `from` = the party that
    ///      authorized the spend in its own entrypoint (i.e. its msg.sender). The
    ///      vault pulls from an arbitrary `from`; safety rests entirely on the
    ///      controller being honest about whose allowance it spends.
    /// @dev HI-1: credit the ACTUAL balance increase, not the requested `amount`. A
    ///      fee-on-transfer / rebasing token would otherwise over-credit the mission and let
    ///      its release drain other missions sharing the same physical token balance. The
    ///      measure-around-transfer ordering puts the transfer before the credit; reentrancy
    ///      is closed by nonReentrant (and balanceOf is the only state written).
    function deposit(uint256 missionId, IERC20 token_, address from, uint256 amount)
        external
        onlyController
        nonReentrant
        returns (uint256 received)
    {
        IERC20 existing = token[missionId];
        if (address(existing) == address(0)) {
            token[missionId] = token_;
        } else if (existing != token_) {
            revert TokenMismatch();
        }
        uint256 balBefore = token_.balanceOf(address(this));
        token_.safeTransferFrom(from, address(this), amount);
        received = token_.balanceOf(address(this)) - balBefore; // fee-on-transfer safe
        balanceOf[missionId] += received;
        emit Deposited(missionId, from, address(token_), received);
    }

    /// @inheritdoc IEscrowVault
    function release(uint256 missionId, address to, uint256 amount)
        external
        onlyController
        nonReentrant
    {
        uint256 bal = balanceOf[missionId];
        if (amount > bal) revert InsufficientEscrow();
        balanceOf[missionId] = bal - amount; // effects
        token[missionId].safeTransfer(to, amount); // interaction (CEI)
        emit Released(missionId, to, amount);
    }
}
