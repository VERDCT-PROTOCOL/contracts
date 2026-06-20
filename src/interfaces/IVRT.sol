// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice The single seam the ContractRegistry needs from the VRT token: emit usage
///         reward. The registry is VRT's sole minter; the caller (registry/engine)
///         owns the per-actor base reward, VRT owns the halving + cap.
interface IVRT {
    function mintUsage(address to, uint256 baseUnits) external;
}
