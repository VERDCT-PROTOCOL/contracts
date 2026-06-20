// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IArbiterStake} from "./interfaces/IArbiterStake.sol";

/// @title ArbiterStake
/// @notice Isolated USDC custody of arbiter stake (Phase 2.x slice 6, spec §7). Holds
///         and moves stake on the slasher's (DisputeEngine's) instruction and does no
///         dispute logic — policy (who/when/how-much) lives in the engine. Mirrors
///         EscrowVault's isolation discipline: single asset, minimal surface.
/// @dev    Storage append-only (UUPS retrofit at Phase 4). Assumes non-fee-on-transfer
///         tokens (USDC). `locks` is a COUNT so an arbiter seated on >1 dispute can't
///         free stake by resolving just one.
contract ArbiterStake is IArbiterStake, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Minimum stake to be drawable / registrable (gate read by the registry).
    uint256 public constant MIN_STAKE = 100e6; // 100 USDC (6dp)

    IERC20 public immutable stakeToken;
    address public immutable deployer;
    /// @notice The DisputeEngine — the only address that may lock/unlock/slash.
    address public slasher;
    /// @notice Slash payout destination (the VrtVault). Plain USDC holder.
    address public sink;

    mapping(address => uint256) public stakeOf;
    /// @notice Active dispute seats per arbiter; stake is withdrawable only at 0.
    mapping(address => uint256) public locks;

    error NotDeployer();
    error NotSlasher();
    error AlreadySet();
    error ZeroAddress();
    error Locked();
    error NotLocked();
    error ZeroSink();
    error InsufficientStake();

    event SlasherSet(address indexed slasher);
    event SinkSet(address indexed sink);
    event Deposited(address indexed arbiter, uint256 amount);
    event Withdrawn(address indexed arbiter, uint256 amount);
    event Locked_(address indexed arbiter, uint256 locks);
    event Unlocked(address indexed arbiter, uint256 locks);
    event StakeMoved(address indexed from, address indexed to, uint256 amount);
    event SlashedToSink(address indexed from, uint256 amount);

    modifier onlySlasher() {
        if (msg.sender != slasher) revert NotSlasher();
        _;
    }

    constructor(IERC20 stakeToken_) {
        stakeToken = stakeToken_;
        deployer = msg.sender;
    }

    function setSlasher(address slasher_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (slasher != address(0)) revert AlreadySet();
        if (slasher_ == address(0)) revert ZeroAddress();
        slasher = slasher_;
        emit SlasherSet(slasher_);
    }

    function setSink(address sink_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (sink != address(0)) revert AlreadySet();
        if (sink_ == address(0)) revert ZeroAddress();
        sink = sink_;
        emit SinkSet(sink_);
    }

    /// @notice Stake USDC. Caller must have approved this contract.
    function deposit(uint256 amount) external nonReentrant {
        stakeOf[msg.sender] += amount; // effects
        stakeToken.safeTransferFrom(msg.sender, address(this), amount); // interaction (CEI)
        emit Deposited(msg.sender, amount);
    }

    /// @notice Withdraw stake — blocked while seated on any dispute.
    function withdraw(uint256 amount) external nonReentrant {
        if (locks[msg.sender] != 0) revert Locked();
        uint256 bal = stakeOf[msg.sender];
        if (amount > bal) revert InsufficientStake();
        stakeOf[msg.sender] = bal - amount; // effects
        stakeToken.safeTransfer(msg.sender, amount); // interaction (CEI)
        emit Withdrawn(msg.sender, amount);
    }

    function lock(address arbiter) external onlySlasher {
        uint256 n = ++locks[arbiter];
        emit Locked_(arbiter, n);
    }

    function unlock(address arbiter) external onlySlasher {
        uint256 n = locks[arbiter];
        if (n == 0) revert NotLocked();
        n -= 1;
        locks[arbiter] = n;
        emit Unlocked(arbiter, n);
    }

    /// @notice Slash `from` by crediting `to`'s stake (honest-panelist compensation).
    ///         Capital stays in the pool; no external transfer. Slasher-gated.
    function moveStake(address from, address to, uint256 amount) external onlySlasher {
        if (amount == 0) return;
        uint256 bal = stakeOf[from];
        if (amount > bal) revert InsufficientStake();
        stakeOf[from] = bal - amount;
        stakeOf[to] += amount;
        emit StakeMoved(from, to, amount);
    }

    /// @notice Slash `from` and transfer the USDC to the sink (VrtVault). Slasher-gated.
    function payoutToSink(address from, uint256 amount) external onlySlasher nonReentrant {
        if (amount == 0) return;
        if (sink == address(0)) revert ZeroSink();
        uint256 bal = stakeOf[from];
        if (amount > bal) revert InsufficientStake();
        stakeOf[from] = bal - amount; // effects
        stakeToken.safeTransfer(sink, amount); // interaction (CEI)
        emit SlashedToSink(from, amount);
    }
}
