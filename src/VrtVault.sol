// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IVrtVault} from "./interfaces/IVrtVault.sol";

/// @title VrtVault
/// @notice Closed USDC treasury backing VRT redemptions. Mirrors EscrowVault:
///         isolated custody, single set-once controller (the VRT contract), no
///         business logic. The only inflow is plain USDC transfers (protocol fees,
///         later); a donation only raises value-per-VRT, so there is no deposit gate.
/// @dev    Storage append-only (UUPS retrofit deferred). Non-fee-on-transfer USDC.
contract VrtVault is IVrtVault, Ownable2Step {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    /// @notice Authorized caller (the VRT contract).
    address public controller;

    /// @notice Enumerable list of backing assets. Index 0 is seeded with USDC.
    address[] public assets;
    /// @notice Membership flag for `assets`.
    mapping(address => bool) public isAsset;

    error NotController();
    error ControllerAlreadySet();
    error ZeroController();
    error ZeroAsset();
    error AssetAlreadyListed();
    error AssetNotListed();
    error AssetNotEmpty();

    event ControllerSet(address indexed controller);
    event Paid(address indexed to, uint256 amount);
    event AssetAdded(address indexed asset);
    event AssetRemoved(address indexed asset);

    modifier onlyController() {
        if (msg.sender != controller) revert NotController();
        _;
    }

    constructor(address owner_, IERC20 usdc_) Ownable(owner_) {
        usdc = usdc_;
        assets.push(address(usdc_));
        isAsset[address(usdc_)] = true;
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

    /// @notice DAO adds a backing asset to the redemption basket. Funding is donation-
    ///         style (transfer the token in); this only makes the vault COUNT it in redeem.
    /// @dev    Constraint: standard non-fee-on-transfer, non-rebasing ERC20s only.
    function addAsset(IERC20 token) external onlyOwner {
        if (address(token) == address(0)) revert ZeroAsset();
        if (isAsset[address(token)]) revert AssetAlreadyListed();
        isAsset[address(token)] = true;
        assets.push(address(token));
        emit AssetAdded(address(token));
    }

    /// @notice DAO delists an asset. Reverts unless its balance is zero, so the DAO can
    ///         NEVER extract backing from redeemers (anti-rug). Retire by redeeming to zero.
    function removeAsset(IERC20 token) external onlyOwner {
        if (!isAsset[address(token)]) revert AssetNotListed();
        if (token.balanceOf(address(this)) != 0) revert AssetNotEmpty();
        isAsset[address(token)] = false;
        uint256 n = assets.length;
        for (uint256 i = 0; i < n; ++i) {
            if (assets[i] == address(token)) {
                assets[i] = assets[n - 1];
                assets.pop();
                break;
            }
        }
        emit AssetRemoved(address(token));
    }
}
