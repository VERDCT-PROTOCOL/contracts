// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IEscrowVault} from "./interfaces/IEscrowVault.sol";
import {MissionState, MissionType} from "./Types.sol";

/// @title ContractRegistry
/// @notice Owns the Mission aggregate and drives its lifecycle. Funds live in the
///         EscrowVault; this contract only instructs the vault. Phase 1 covers the
///         client↔provider happy path (spec §6 Scenarios 1 & 2). No arbiters,
///         retainers, reputation, or VRT emission yet — those land in later phases.
/// @dev    Storage is append-only (UUPS retrofit at Phase 4).
contract ContractRegistry {
    /// @notice Escrow custody seam (immutable wiring).
    IEscrowVault public immutable vault;

    /// @dev Aggregate owned here — other modules never read these fields directly.
    struct Mission {
        MissionType missionType;
        MissionState state;
        address client;
        address provider;
        IERC20 token;
        uint256 escrowAmount;
        uint64 deadline; // absolute delivery deadline
        uint64 reviewWindow; // seconds client has to accept after delivery
        uint64 deliveredAt; // set on deliver()
        bytes32 specHash; // deliverable spec (off-chain on Arweave/Lit later)
        bytes32 deliverableHash; // set on deliver()
        uint32 extensionCount; // mutual extensions applied (transparency)
    }

    /// @dev Pending bilateral extension offer (spec Scenario 5). Latest overwrites.
    struct ExtensionProposal {
        address proposer; // the party who proposed (address(0) = none pending)
        uint64 newDeadline;
        uint64 newReviewWindow;
    }

    uint256 public nextMissionId;
    mapping(uint256 => Mission) public missions;
    mapping(uint256 => ExtensionProposal) public pendingExtension;

    error ZeroProvider();
    error ZeroEscrow();
    error DeadlineInPast();
    error WrongState();
    error NotClient();
    error NotProvider();
    error DeadlineNotReached();
    error ReviewWindowOpen();
    error NotParty();
    error NotCounterparty();
    error NoProposal();

    event MissionCreated(
        uint256 indexed id,
        address indexed client,
        address indexed provider,
        MissionType missionType,
        address token,
        uint256 escrowAmount,
        uint64 deadline
    );
    event MissionAccepted(uint256 indexed id);
    event MissionCancelled(uint256 indexed id);
    event Delivered(uint256 indexed id, bytes32 deliverableHash, uint64 at);
    event ExtensionProposed(uint256 indexed id, address indexed proposer, uint64 newDeadline, uint64 newReviewWindow);
    event ExtensionAccepted(uint256 indexed id, uint64 newDeadline, uint64 newReviewWindow, uint32 count);
    event Resolved(uint256 indexed id, address indexed paidTo, uint256 amount);
    event Failed(uint256 indexed id, address indexed refundedTo, uint256 amount);

    constructor(IEscrowVault vault_) {
        vault = vault_;
    }

    /// @notice Client creates and funds a mission. Client must approve the VAULT
    ///         (not this registry) for `escrowAmount` beforehand.
    function createMission(
        address provider,
        IERC20 token,
        uint256 escrowAmount,
        uint64 deadline,
        uint64 reviewWindow,
        MissionType missionType,
        bytes32 specHash
    ) external returns (uint256 id) {
        if (provider == address(0)) revert ZeroProvider();
        if (escrowAmount == 0) revert ZeroEscrow();
        if (deadline <= block.timestamp) revert DeadlineInPast();

        id = nextMissionId++;
        missions[id] = Mission({
            missionType: missionType,
            state: MissionState.Signing,
            client: msg.sender,
            provider: provider,
            token: token,
            escrowAmount: escrowAmount,
            deadline: deadline,
            reviewWindow: reviewWindow,
            deliveredAt: 0,
            specHash: specHash,
            deliverableHash: bytes32(0),
            extensionCount: 0
        });

        // effects done; pull funds last (vault is trusted + nonReentrant)
        vault.deposit(id, token, msg.sender, escrowAmount);
        emit MissionCreated(id, msg.sender, provider, missionType, address(token), escrowAmount, deadline);
    }

    /// @notice Provider co-signs → mission becomes Active.
    function acceptMission(uint256 id) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Signing) revert WrongState();
        if (msg.sender != m.provider) revert NotProvider();
        m.state = MissionState.Active;
        emit MissionAccepted(id);
    }

    /// @notice Client withdraws an unaccepted offer and reclaims escrow.
    function cancelMission(uint256 id) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Signing) revert WrongState();
        if (msg.sender != m.client) revert NotClient();
        m.state = MissionState.Failed;
        uint256 amount = m.escrowAmount;
        vault.release(id, m.client, amount);
        emit Failed(id, m.client, amount);
    }

    /// @notice Provider submits the deliverable.
    function deliver(uint256 id, bytes32 deliverableHash) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Active) revert WrongState();
        if (msg.sender != m.provider) revert NotProvider();
        m.state = MissionState.Delivered;
        m.deliveredAt = uint64(block.timestamp);
        m.deliverableHash = deliverableHash;
        emit Delivered(id, deliverableHash, m.deliveredAt);
    }

    /// @notice Client accepts the delivery → provider paid (Scenario 2).
    function acceptDelivery(uint256 id) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Delivered) revert WrongState();
        if (msg.sender != m.client) revert NotClient();
        _payProvider(id, m);
    }

    /// @notice Permissionless: after the review window lapses with no action,
    ///         delivery is auto-accepted (spec §13). Anyone may trigger.
    function claimAutoAccept(uint256 id) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Delivered) revert WrongState();
        if (block.timestamp <= uint256(m.deliveredAt) + m.reviewWindow) revert ReviewWindowOpen();
        _payProvider(id, m);
    }

    /// @notice Permissionless: deadline passed while still Active → escrow refunded
    ///         to client, mission Failed (Scenario 1). Anyone may trigger.
    function claimNonDelivery(uint256 id) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Active) revert WrongState();
        if (block.timestamp <= m.deadline) revert DeadlineNotReached();
        m.state = MissionState.Failed;
        uint256 amount = m.escrowAmount;
        vault.release(id, m.client, amount);
        emit Failed(id, m.client, amount);
    }

    /// @notice Either party proposes a new deadline/review window (spec Scenario 5).
    ///         Latest proposal overwrites any pending one. Allowed while Active or
    ///         Delivered. Takes effect only once the counterparty co-signs.
    function proposeExtension(uint256 id, uint64 newDeadline, uint64 newReviewWindow) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Active && m.state != MissionState.Delivered) revert WrongState();
        if (msg.sender != m.client && msg.sender != m.provider) revert NotParty();
        if (newDeadline <= block.timestamp) revert DeadlineInPast();
        pendingExtension[id] =
            ExtensionProposal({proposer: msg.sender, newDeadline: newDeadline, newReviewWindow: newReviewWindow});
        emit ExtensionProposed(id, msg.sender, newDeadline, newReviewWindow);
    }

    /// @notice The OTHER party co-signs the pending proposal → it applies. A
    ///         Delivered mission returns to Active so the provider can revise.
    ///         Escrow is untouched. Bilateral by construction (proposer != acceptor).
    function acceptExtension(uint256 id) external {
        Mission storage m = missions[id];
        ExtensionProposal memory p = pendingExtension[id];
        if (p.proposer == address(0)) revert NoProposal();
        // acceptor must be a party AND not the proposer
        if (msg.sender != m.client && msg.sender != m.provider) revert NotParty();
        if (msg.sender == p.proposer) revert NotCounterparty();

        m.deadline = p.newDeadline;
        m.reviewWindow = p.newReviewWindow;
        if (m.state == MissionState.Delivered) {
            m.state = MissionState.Active;
            m.deliveredAt = 0;
            m.deliverableHash = bytes32(0);
        }
        m.extensionCount += 1;
        delete pendingExtension[id];
        emit ExtensionAccepted(id, p.newDeadline, p.newReviewWindow, m.extensionCount);
    }

    function _payProvider(uint256 id, Mission storage m) internal {
        m.state = MissionState.Resolved;
        uint256 amount = m.escrowAmount;
        vault.release(id, m.provider, amount);
        emit Resolved(id, m.provider, amount);
    }
}
