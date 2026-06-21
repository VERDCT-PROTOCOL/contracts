// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IVrtVault} from "./interfaces/IVrtVault.sol";

/// @title VrtVault
/// @notice Closed USDC treasury backing VRT redemptions. Mirrors EscrowVault:
///         isolated custody, single set-once controller (the VRT contract), no
///         business logic. The only inflow is plain USDC transfers (protocol fees,
///         later); a donation only raises value-per-VRT, so there is no deposit gate.
/// @dev    Storage append-only (UUPS retrofit deferred). Non-fee-on-transfer USDC.
contract VrtVault is IVrtVault, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    /// @notice Authorized caller (the VRT contract).
    address public controller;

    /// @notice Enumerable list of backing assets. Index 0 is seeded with USDC.
    address[] public assets;
    /// @notice Membership flag for `assets`.
    mapping(address => bool) public isAsset;

    /// @notice Cap on basket size (HI-2/ME-7): bounds the redeemShare loop gas so a large
    ///         basket can never push redeem past the block gas limit.
    uint256 public constant MAX_ASSETS = 32;

    error NotController();
    error ControllerAlreadySet();
    error ZeroController();
    error ZeroAsset();
    error AssetAlreadyListed();
    error AssetNotListed();
    error AssetNotEmpty();
    error ZeroSupply();
    error BadShare();
    error TooManyAssets();

    event ControllerSet(address indexed controller);
    event Paid(address indexed asset, address indexed to, uint256 amount);
    event PayFailed(address indexed asset, address indexed to, uint256 amount);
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
    /// @notice Pay `to` a pro-rata slice (`vrtAmount/vrtSupply`) of EVERY listed asset.
    ///         `vrtSupply` is VRT's pre-burn totalSupply (passed by the controller); balances
    ///         are read live. Oracle-free: no pricing, just basket shares. CEI lives in VRT
    ///         (burn precedes this call); nonReentrant guards malicious basket tokens.
    function redeemShare(address to, uint256 vrtAmount, uint256 vrtSupply)
        external
        onlyController
        nonReentrant
    {
        if (vrtSupply == 0) revert ZeroSupply();
        // ME-2: controller passes pre-burn supply, so a redeem can never exceed it; this
        // guard is defense-in-depth against a future controller paying out >100% pro-rata.
        if (vrtAmount > vrtSupply) revert BadShare();
        uint256 n = assets.length;
        for (uint256 i = 0; i < n; ++i) {
            IERC20 a = IERC20(assets[i]);
            uint256 share = a.balanceOf(address(this)) * vrtAmount / vrtSupply;
            if (share == 0) continue;
            // HI-2: isolate each asset — one reverting/paused/blacklisting token must not
            // brick the whole basket redeem. Skip-and-continue, surfaced via PayFailed.
            try this.safeTransferOut(a, to, share) {
                emit Paid(assets[i], to, share);
            } catch {
                emit PayFailed(assets[i], to, share);
            }
        }
    }

    /// @dev External self-call wrapper so redeemShare can try/catch a SafeERC20 transfer
    ///      (a library call can't be try-caught directly). Restricted to this contract.
    function safeTransferOut(IERC20 token, address to, uint256 amount) external {
        if (msg.sender != address(this)) revert NotController();
        token.safeTransfer(to, amount);
    }

    /// @notice DAO adds a backing asset to the redemption basket. Funding is donation-
    ///         style (transfer the token in); this only makes the vault COUNT it in redeem.
    /// @dev    Constraint: standard non-fee-on-transfer, non-rebasing ERC20s only.
    function addAsset(IERC20 token) external onlyOwner {
        if (address(token) == address(0)) revert ZeroAsset();
        if (isAsset[address(token)]) revert AssetAlreadyListed();
        if (assets.length >= MAX_ASSETS) revert TooManyAssets();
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

    /// @notice DAO emergency delist (HI-2): retire a misbehaving asset — e.g. one that
    ///         reverts/pauses on transfer and so can NEVER satisfy removeAsset's zero-balance
    ///         rule — WITHOUT the balance check. Any stuck balance is forfeited in the vault
    ///         (no longer counted by redeemShare). Last resort for a token the basket can no
    ///         longer pay out; pair with the redeemShare try/catch (which already skips it).
    ///         USDC (index 0) is intentionally not special-cased: governance owns the choice.
    function emergencyRemoveAsset(IERC20 token) external onlyOwner {
        if (!isAsset[address(token)]) revert AssetNotListed();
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
