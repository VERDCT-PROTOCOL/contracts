// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice The escrow seam between fund custody and mission orchestration.
///         Only the controller (ContractRegistry, later also DisputeEngine) may
///         move funds; the vault itself is intentionally dumb.
interface IEscrowVault {
    /// @return received the actual balance increase (fee-on-transfer safe; may be < amount).
    function deposit(uint256 missionId, IERC20 token, address from, uint256 amount)
        external
        returns (uint256 received);
    function release(uint256 missionId, address to, uint256 amount) external;
    function balanceOf(uint256 missionId) external view returns (uint256);
}
