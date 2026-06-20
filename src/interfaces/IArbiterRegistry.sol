// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ArbiterStatus} from "../Types.sol";

/// @notice The seam the DisputeEngine depends on to seat and manage a panel. The
///         engine is the ArbiterRegistry's `updater`; it draws neutrals, engages the
///         defense slots, and applies verdict/abstention reputation deltas. Keeps the
///         engine decoupled from the registry's storage layout.
interface IArbiterRegistry {
    function isRegistered(address arbiter) external view returns (bool);
    function servesDomain(address arbiter, bytes32 domain) external view returns (bool);
    function reputation(address arbiter, bytes32 domain) external view returns (uint32);
    function setStatus(address arbiter, ArbiterStatus status) external;
    function setReputation(address arbiter, bytes32 domain, uint32 newReputation) external;
    function drawPanel(bytes32 domain, uint256 count, uint256 seed, address[] calldata excludes)
        external
        returns (address[] memory chosen);
}
