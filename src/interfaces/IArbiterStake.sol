// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Seam the registry (view-only draw gate) and the DisputeEngine (lock + slash
///         policy) consume. Custody of arbiter USDC stake lives behind this; no dispute
///         logic — the engine owns policy.
interface IArbiterStake {
    function MIN_STAKE() external view returns (uint256);
    /// @notice Slash payout destination; address(0) until wired (HI-4 degrade signal).
    function sink() external view returns (address);
    function stakeOf(address arbiter) external view returns (uint256);
    /// @notice Remaining slashable budget while locked (HI-3 cap): ≤ 50% of stake-at-lock,
    ///         net of what's already been slashed this lock period, bounded by live stake.
    function slashable(address arbiter) external view returns (uint256);
    function lock(address arbiter) external;
    function unlock(address arbiter) external;
    function moveStake(address from, address to, uint256 amount) external;
    function payoutToSink(address from, uint256 amount) external;
}
