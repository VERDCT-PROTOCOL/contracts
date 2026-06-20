// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IVrtVault} from "./interfaces/IVrtVault.sol";

/// @title VRT (VERDCT)
/// @notice Usage-emitted ERC-20 with a closed USDC treasury. Tokens are minted to
///         protocol users (the caller supplies the per-actor base reward; VRT applies
///         the halving + cap) and redeemed for a pro-rata share of the vault.
///         circulatingSupply == totalSupply(): reserve tokens are simply not-yet-minted,
///         redeemed tokens are burned (no re-emission — see docs/phase4-vrt-design.md).
/// @dev    Storage append-only (UUPS retrofit deferred). Non-fee-on-transfer USDC.
contract VRT is ERC20, Ownable, ReentrancyGuard {
    /// @notice Total VRT emittable via usage (slice of the 100M fixed supply).
    uint256 public constant EMISSION_CAP = 40_000_000e18;
    /// @notice Emission rate halves each time `emitted` crosses a step.
    uint256 public constant HALVING_STEP = 20_000_000e18;

    IERC20 public immutable usdc;
    IVrtVault public immutable vault;

    /// @notice Cumulative usage-emitted VRT (monotonic; drives the halving tier).
    uint256 public emitted;
    /// @notice Authorized emission caller (Registry/Engine wiring is a later step).
    address public minter;

    error NotMinter();
    error MinterAlreadySet();
    error ZeroMinter();
    error EmissionExhausted();

    event MinterSet(address indexed minter);

    constructor(address owner_, IERC20 usdc_, IVrtVault vault_)
        ERC20("VERDCT", "VRT")
        Ownable(owner_)
    {
        usdc = usdc_;
        vault = vault_;
    }

    /// @notice Set once, by owner, after the consuming module is deployed.
    function setMinter(address minter_) external onlyOwner {
        if (minter != address(0)) revert MinterAlreadySet();
        if (minter_ == address(0)) revert ZeroMinter();
        minter = minter_;
        emit MinterSet(minter_);
    }

    /// @notice Emit usage VRT. Caller supplies the tier-0 base reward (e.g. provider
    ///         2e18, arbiter 3e18, client usdcSigned*1e9); VRT applies the halving and
    ///         the 40M cap. Trust model = EscrowVault's controller: a compromised minter
    ///         can front-load within the cap but never exceed it.
    /// @dev    ponytail: a mint straddling a tier boundary is taxed at the entry tier.
    ///         The imprecision is negligible and splitting it per-step is not worth the gas.
    function mintUsage(address to, uint256 baseUnits) external {
        if (msg.sender != minter) revert NotMinter();
        uint256 tier = emitted / HALVING_STEP;
        uint256 amount = baseUnits >> tier;
        if (emitted + amount > EMISSION_CAP) amount = EMISSION_CAP - emitted;
        if (amount == 0) revert EmissionExhausted();
        emitted += amount;
        _mint(to, amount);
    }

    /// @notice USDC value of one VRT (scaled 1e18), i.e. the vault/circulating floor.
    function valuePerVRT() public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        return usdc.balanceOf(address(vault)) * 1e18 / supply;
    }

    /// @notice Burn `amount` VRT for the matching pro-rata slice of the vault. Burning
    ///         shrinks supply and vault USDC proportionally, so valuePerVRT is unchanged
    ///         for everyone else (the §12 floor invariant). CEI: burn before the pay.
    function redeem(uint256 amount) external nonReentrant {
        uint256 share = amount * usdc.balanceOf(address(vault)) / totalSupply();
        _burn(msg.sender, amount);
        vault.pay(msg.sender, share);
    }
}
