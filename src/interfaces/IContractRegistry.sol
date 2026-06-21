// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MissionState, Outcome} from "../Types.sol";

/// @notice The seam DisputeEngine depends on. Keeps the engine decoupled from the
///         Mission aggregate's storage layout — it reads only the three fields it
///         needs and instructs two state transitions. The registry stays the single
///         authority over mission state and escrow movement (sole vault controller).
interface IContractRegistry {
    /// @dev Parties + lifecycle state for a mission. Purpose-built view so the engine
    ///      never decodes the full Mission tuple.
    function missionParties(uint256 id)
        external
        view
        returns (address client, address provider, MissionState state);

    /// @dev Active|Delivered → Disputed. Caller-gated to the DisputeEngine.
    function markDisputed(uint256 id) external;

    /// @dev Disputed → Resolved, splitting escrow per `outcome`. Caller-gated to the
    ///      DisputeEngine. The registry — not the engine — touches funds.
    function resolveDispute(uint256 id, Outcome calldata outcome) external;

    /// @dev Verdict variant of resolveDispute: first carves an arbiter fee (arbFeeBps ×
    ///      escrow) off the top and pays it equally to `neutrals`, then splits the
    ///      remainder per `outcome`. Used only on a real panel verdict (mediation
    ///      settlement + degraded resolve use resolveDispute — no panel deliberated, no
    ///      fee). Caller-gated to the DisputeEngine.
    function resolveDisputeWithArbiters(uint256 id, Outcome calldata outcome, address[] calldata neutrals)
        external;

    /// @dev Best-effort VRT usage reward to a verdict participant. Caller-gated to the
    ///      DisputeEngine. The registry is the protocol's sole VRT minter, so arbiter
    ///      emission is routed through it to keep the token's single-minter invariant.
    ///      Never reverts on a token-side failure (emission is a reward, not a gate).
    function mintArbiterReward(address arbiter, uint256 baseUnits) external;
}
