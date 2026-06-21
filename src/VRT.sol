// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Votes} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Votes.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IVrtVault} from "./interfaces/IVrtVault.sol";

/// @title VRT (VERDCT)
/// @notice Usage-emitted ERC-20 with a closed USDC treasury. Tokens are minted to
///         protocol users (the caller supplies the per-actor base reward; VRT applies
///         the halving + cap) and redeemed for a pro-rata share of the vault.
///         circulatingSupply == totalSupply(): unminted usage reserve is not-yet-minted,
///         redeemed tokens are burned (no re-emission — see docs/phase4-vrt-design.md).
///         totalSupply() starts at GENESIS (the creator's 5% premint), not 0.
/// @dev    Storage append-only (UUPS retrofit deferred). Non-fee-on-transfer USDC.
///         ERC20Votes (checkpointed voting power) so VRT can be the governance token of
///         an Aragon TokenVoting DAO directly — holders must self-delegate to activate
///         votes; the genesis holder is auto-delegated in the constructor.
contract VRT is ERC20, ERC20Votes, Ownable2Step, ReentrancyGuard {
    /// @notice Creator premint at genesis = 5% of the 100M fixed supply.
    uint256 public constant GENESIS = 5_000_000e18;
    /// @notice Total VRT emittable via usage (the other 95% of the 100M fixed supply).
    uint256 public constant EMISSION_CAP = 95_000_000e18;
    /// @notice Emission rate halves each time `emitted` crosses a step (cap = 2 steps).
    uint256 public constant HALVING_STEP = 47_500_000e18;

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
        EIP712("VERDCT", "1")
        Ownable(owner_)
    {
        usdc = usdc_;
        vault = vault_;
        // The genesis holder self-delegates so the 5% premint counts as voting power
        // immediately. Usage-minted holders must call delegate() themselves (ERC20Votes).
        _delegate(owner_, owner_);
        // Creator's 5% premint. owner_ is the creator. These are plain redeemable VRT
        // (side-project-scope: no vesting/lock). ponytail: until usage emission fills the
        // other 95%, owner_ holds >5% of the live totalSupply (100% at deploy) and so can
        // redeem >5% of the vault early; the share self-corrects toward 5% as usage dilutes.
        // Add a vesting/lock wrapper only if early-redeem ever becomes a real problem.
        _mint(owner_, GENESIS);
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

    /// @notice USDC redemption FLOOR per VRT (scaled 1e18). USDC leg only; with >1 basket
    ///         asset, true total value is computed off-chain from VrtVault.assets() + balances
    ///         (no on-chain oracle — see docs/basket-vault-design.md).
    function valuePerVRT() public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        return usdc.balanceOf(address(vault)) * 1e18 / supply;
    }

    /// @notice Burn `amount` VRT for the matching pro-rata slice of EVERY vault asset.
    ///         Burning shrinks supply and each asset balance proportionally, so the floor is
    ///         unchanged for everyone else (§12). CEI: read pre-burn supply, burn, then pay.
    function redeem(uint256 amount) external nonReentrant {
        uint256 supply = totalSupply();        // pre-burn, for correct basket fraction
        _burn(msg.sender, amount);
        vault.redeemShare(msg.sender, amount, supply);
    }

    /// @dev Required override: ERC20 and ERC20Votes both define _update; route through
    ///      both so mint/burn/transfer also move checkpointed voting power.
    function _update(address from, address to, uint256 value)
        internal
        override(ERC20, ERC20Votes)
    {
        super._update(from, to, value);
    }
}
