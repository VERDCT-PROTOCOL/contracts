// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Custody seam consumed by VRT. The vault pays out USDC only on its
///         single controller's instruction.
interface IVrtVault {
    function pay(address to, uint256 amount) external;
}
