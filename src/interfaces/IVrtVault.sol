// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Custody seam consumed by VRT. The vault pays out a pro-rata slice of every
///         listed asset on its single controller's instruction (oracle-free basket).
interface IVrtVault {
    function redeemShare(address to, uint256 vrtAmount, uint256 vrtSupply) external;
}
