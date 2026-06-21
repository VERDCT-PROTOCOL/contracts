// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IEscrowVault} from "./interfaces/IEscrowVault.sol";
import {IContractRegistry} from "./interfaces/IContractRegistry.sol";
import {IVRT} from "./interfaces/IVRT.sol";
import {MissionState, MissionType, Outcome} from "./Types.sol";

/// @title ContractRegistry
/// @notice Owns the Mission aggregate and drives its lifecycle. Funds live in the
///         EscrowVault; this contract only instructs the vault. Phase 1 covers the
///         client↔provider happy path (spec §6 Scenarios 1 & 2). Phase 2 adds the
///         dispute seam: it stays the sole vault controller and exposes two
///         DisputeEngine-gated transitions (markDisputed / resolveDispute) so the
///         engine never touches funds. No arbiters, retainers, reputation, or VRT
///         emission yet — those land in later phases.
/// @dev    Storage is append-only (UUPS retrofit at Phase 4).
///         Ownable2Step `owner` = the governor of the live protocol knob (`setFee`); it
///         starts as the deployer and is handed to the Aragon DAO executor via
///         transferOwnership + acceptOwnership. Deploy-time WIRING gates stay on `deployer`.
contract ContractRegistry is IContractRegistry, Ownable2Step {
    /// @notice Escrow custody seam (immutable wiring).
    IEscrowVault public immutable vault;
    /// @notice Deployer — may wire the DisputeEngine exactly once.
    address public immutable deployer;
    /// @notice Authorized dispute controller (set once, post-deploy).
    address public disputeEngine;
    /// @notice Usage-emission token (set once, post-deploy). The registry is VRT's sole
    ///         minter so the token keeps one set-once minter; arbiter rewards are routed
    ///         here from the engine. A zero address disables emission, so the core escrow
    ///         flow runs identically with or without it.
    IVRT public vrt;

    /// @dev Per-actor tier-0 base reward (VRT applies the halving + 40M cap on top).
    ///      Client reward scales with the USDC escrow it signed; provider/arbiter are flat.
    uint256 internal constant CLIENT_REWARD_PER_USDC = 1e9;
    uint256 internal constant PROVIDER_REWARD = 2e18;

    /// @notice Protocol take-rate skimmed from PROVIDER payouts (clean delivery +
    ///         verdicts) into `feeSink`, the USDC backing for VRT. Client refunds are
    ///         never skimmed. Adjustable by the deployer but hard-capped (anti-rug);
    ///         zero rate or zero sink ⇒ no skim, so the flow runs identically unwired.
    uint16 public constant MAX_FEE_BPS = 1000; // 10% ceiling, immutable
    uint16 public feeBps;
    address public feeSink; // the VrtVault (a plain USDC holder; donations welcome)

    /// @notice Arbitration fee skimmed off the top of a DISPUTED escrow and split equally
    ///         among the neutral panel on a real verdict (spec §7: neutrals "payées par
    ///         l'escrow commun"). Carved before the client/provider split; only the panel
    ///         verdict path pays it (mediation settlement + degraded resolve pay nothing).
    ///         Owner-governed, hard-capped at MAX_FEE_BPS; zero ⇒ no arbiter fee (default,
    ///         so arbiters earn only their VRT usage reward until the DAO turns it on).
    uint16 public arbFeeBps;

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
    error NotDisputeEngine();
    error DisputeEngineAlreadySet();
    error ZeroDisputeEngine();
    error NotDeployer();
    error BadOutcome();
    error VrtAlreadySet();
    error ZeroVrt();
    error BadFee();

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
    event DisputeEngineSet(address indexed disputeEngine);
    event VrtSet(address indexed vrt);
    event FeeSet(uint16 feeBps, address indexed feeSink);
    event FeeTaken(uint256 indexed id, uint256 amount);
    event ArbiterFeeSet(uint16 arbFeeBps);
    event ArbitersPaid(uint256 indexed id, uint256 total, uint256 count);
    event Disputed(uint256 indexed id);
    event DisputeResolved(uint256 indexed id, uint256 refundToClient, uint256 payToProvider, uint16 providerPenaltyBps);

    modifier onlyDisputeEngine() {
        if (msg.sender != disputeEngine) revert NotDisputeEngine();
        _;
    }

    constructor(IEscrowVault vault_) Ownable(msg.sender) {
        vault = vault_;
        deployer = msg.sender;
    }

    /// @notice Wire the DisputeEngine once, by the deployer, after it's deployed.
    function setDisputeEngine(address disputeEngine_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (disputeEngine != address(0)) revert DisputeEngineAlreadySet();
        if (disputeEngine_ == address(0)) revert ZeroDisputeEngine();
        disputeEngine = disputeEngine_;
        emit DisputeEngineSet(disputeEngine_);
    }

    /// @notice Wire the VRT token once, by the deployer, after it's deployed and has
    ///         named this registry as its minter. Until set, usage emission is a no-op.
    function setVrt(address vrt_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(vrt) != address(0)) revert VrtAlreadySet();
        if (vrt_ == address(0)) revert ZeroVrt();
        vrt = IVRT(vrt_);
        emit VrtSet(vrt_);
    }

    /// @notice Set the protocol take-rate and its USDC sink (the VrtVault). Owner-only (the
    ///         governor — deployer pre-handoff, Aragon DAO after), rate hard-capped at
    ///         MAX_FEE_BPS so it can never be turned into a rug. Pass bps=0 to switch the
    ///         skim off. `sink` is the VrtVault address (it accepts plain USDC; the transfer
    ///         raises value-per-VRT for all holders).
    function setFee(uint16 bps, address sink) external onlyOwner {
        if (bps > MAX_FEE_BPS) revert BadFee();
        if (bps > 0 && sink == address(0)) revert BadFee();
        feeBps = bps;
        feeSink = sink;
        emit FeeSet(bps, sink);
    }

    /// @notice Set the arbitration fee — the % of a disputed escrow paid to the neutral panel
    ///         on a verdict. Owner-only (deployer pre-handoff, Aragon DAO after), hard-capped
    ///         at MAX_FEE_BPS (anti-rug, re-callable). Zero switches it off (arbiters then earn
    ///         only their VRT usage reward). Defense arbiters are paid off-chain by their party.
    function setArbiterFee(uint16 bps) external onlyOwner {
        if (bps > MAX_FEE_BPS) revert BadFee();
        arbFeeBps = bps;
        emit ArbiterFeeSet(bps);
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

        // effects done; pull funds last (vault is trusted + nonReentrant). HI-1: record the
        // ACTUALLY-received amount so escrowAmount can never exceed what the vault holds for
        // this mission (a fee-on-transfer token credits less than requested).
        uint256 received = vault.deposit(id, token, msg.sender, escrowAmount);
        missions[id].escrowAmount = received;
        emit MissionCreated(id, msg.sender, provider, missionType, address(token), received, deadline);
    }

    /// @notice Provider co-signs → mission becomes Active.
    function acceptMission(uint256 id) external {
        Mission storage m = missions[id];
        if (m.state != MissionState.Signing) revert WrongState();
        if (msg.sender != m.provider) revert NotProvider();
        m.state = MissionState.Active;
        emit MissionAccepted(id);
        // Contract is fully signed (both parties) ⇒ reward the client's usage. Minting
        // here, not at createMission, ties emission to a real bilateral contract and
        // avoids create-then-cancel farming. ponytail: self-dealing (own provider) can
        // still farm by locking escrow until the deadline — acceptable until fees/sybil
        // resistance exist; rates are tunable.
        _mintUsage(m.client, m.escrowAmount * CLIENT_REWARD_PER_USDC);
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

    // ── Dispute seam (spec §6.3/§6.4) ─────────────────────────────────────────
    // The DisputeEngine drives the dispute *process*; this registry remains the
    // single authority over mission state and escrow movement. The engine validates
    // the caller is a party before calling here (mirrors the vault↔registry trust:
    // the gated caller is trusted to have authorized the action).

    /// @inheritdoc IContractRegistry
    function missionParties(uint256 id)
        external
        view
        returns (address client, address provider, MissionState state)
    {
        Mission storage m = missions[id];
        return (m.client, m.provider, m.state);
    }

    /// @inheritdoc IContractRegistry
    function markDisputed(uint256 id) external onlyDisputeEngine {
        Mission storage m = missions[id];
        if (m.state != MissionState.Active && m.state != MissionState.Delivered) revert WrongState();
        m.state = MissionState.Disputed;
        emit Disputed(id);
    }

    /// @inheritdoc IContractRegistry
    /// @dev Closes a dispute by splitting escrow into three buckets that sum to the
    ///      full escrow: refund→client, pay→provider, and the provider PENALTY
    ///      residual. The three bps must total 1e4 (no dust, no overpay). Mediation
    ///      (Phase 2 v1) always passes penalty=0 so refund+pay==1e4 — still valid.
    ///      Panel verdicts (§10) carve a real penalty: the residual is the escrow the
    ///      provider forfeits.
    ///      RESIDUAL POLICY: the penalty bps go to the CLIENT — the aggrieved party in
    ///      a verdict that penalises the provider. No protocol treasury exists yet
    ///      (Phase 4+), so this is the simplest honest sink.
    ///      State flips to Resolved BEFORE any vault call, so a malicious-token reentry
    ///      re-enters on a non-Disputed mission and reverts (defense-in-depth over the
    ///      vault's own nonReentrant). Zero transfers are skipped (some ERC20s revert on 0).
    function resolveDispute(uint256 id, Outcome calldata outcome) external onlyDisputeEngine {
        Mission storage m = missions[id];
        if (m.state != MissionState.Disputed) revert WrongState();
        _checkOutcome(outcome);
        m.state = MissionState.Resolved; // effect before interactions (CEI)
        _settle(id, m, outcome, m.escrowAmount);
    }

    /// @notice Verdict variant: carve the arbiter fee off the top, pay the neutral panel
    ///         equally, then split the remaining escrow per `outcome`. Only the real panel
    ///         path calls this; mediation settlement + degraded resolve use resolveDispute
    ///         (no panel deliberated ⇒ no arbiter fee).
    function resolveDisputeWithArbiters(uint256 id, Outcome calldata outcome, address[] calldata neutrals)
        external
        onlyDisputeEngine
    {
        Mission storage m = missions[id];
        if (m.state != MissionState.Disputed) revert WrongState();
        _checkOutcome(outcome);
        m.state = MissionState.Resolved; // CEI: state flipped before any vault interaction
        uint256 base = _payArbiters(id, m, neutrals);
        _settle(id, m, outcome, base);
    }

    /// @dev Outcome bps must sum to exactly 1e4 (dust-free). residual→client absorbs the
    ///      integer-division remainder in _settle.
    /// ponytail: residual→client; swap to a treasury address when one exists (Phase 4+).
    function _checkOutcome(Outcome calldata outcome) internal pure {
        if (
            uint256(outcome.refundClientBps) + outcome.payProviderBps + outcome.providerPenaltyBps
                != 10_000
        ) revert BadOutcome();
    }

    /// @dev Pay each neutral an equal share of (arbFeeBps × escrow), off the top, and return
    ///      the `base` left for the client/provider split. The undistributed rounding dust
    ///      stays in `base` (so it flows to the parties) — releases sum to exactly the escrow,
    ///      nothing stranded. No-op (returns full escrow) when the fee is off or no neutrals.
    function _payArbiters(uint256 id, Mission storage m, address[] calldata neutrals)
        internal
        returns (uint256 base)
    {
        uint256 escrow = m.escrowAmount;
        uint256 len = neutrals.length;
        if (arbFeeBps == 0 || len == 0) return escrow;
        uint256 share = (escrow * arbFeeBps / 10_000) / len;
        if (share == 0) return escrow;
        for (uint256 i; i < len; ++i) {
            vault.release(id, neutrals[i], share);
        }
        uint256 distributed = share * len;
        emit ArbitersPaid(id, distributed, len);
        return escrow - distributed;
    }

    /// @dev Split `base` of the escrow: provider gets payProviderBps (taxed by the take-rate
    ///      skim), client gets the rest (refund + penalty residual + any arbiter-fee dust).
    ///      Caller has already flipped state to Resolved (CEI). The releases sum to `base`.
    function _settle(uint256 id, Mission storage m, Outcome calldata outcome, uint256 base) internal {
        uint256 pay = (base * outcome.payProviderBps) / 10_000;
        uint256 toClient = base - pay;
        if (toClient > 0) vault.release(id, m.client, toClient);
        // the provider's share is taxed; the client refund/penalty residual is not.
        uint256 net = _skimFee(id, pay);
        if (net > 0) vault.release(id, m.provider, net);
        emit DisputeResolved(id, toClient, net, outcome.providerPenaltyBps);
    }

    function _payProvider(uint256 id, Mission storage m) internal {
        m.state = MissionState.Resolved;
        uint256 net = _skimFee(id, m.escrowAmount);
        vault.release(id, m.provider, net);
        emit Resolved(id, m.provider, net);
        // Clean delivery accepted (manual or auto) ⇒ reward the provider's usage. A
        // dispute resolution path deliberately does NOT mint here (spec: emission on the
        // happy completion only).
        _mintUsage(m.provider, PROVIDER_REWARD);
    }

    // ── VRT usage emission (best-effort, append-only seam) ────────────────────────

    /// @inheritdoc IContractRegistry
    function mintArbiterReward(address arbiter, uint256 baseUnits) external onlyDisputeEngine {
        _mintUsage(arbiter, baseUnits);
    }

    /// @dev Best-effort usage emission. Emission is a REWARD, never a precondition: an
    ///      unwired token, an exhausted 40M cap, or a paused token must not brick the
    ///      core escrow flow. ponytail: swallow-and-continue is the ceiling — add an
    ///      event-logged failure path only if emission accounting ever needs to be exact.
    function _mintUsage(address to, uint256 baseUnits) internal {
        if (address(vrt) == address(0)) return;
        try vrt.mintUsage(to, baseUnits) {} catch {}
    }

    /// @dev Skim the protocol fee from a provider payout `gross` into the fee sink, and
    ///      return the net the provider actually receives. Caller must release `net` to
    ///      the provider; `net + fee == gross`, so the per-mission escrow still nets to
    ///      zero. No-op (returns `gross`) until a non-zero rate + sink are wired ⇒ the
    ///      pre-fee flows are untouched. CEI: callers flip state before invoking this.
    function _skimFee(uint256 id, uint256 gross) internal returns (uint256 net) {
        if (feeBps == 0 || feeSink == address(0) || gross == 0) return gross;
        uint256 fee = (gross * feeBps) / 10_000;
        if (fee == 0) return gross;
        vault.release(id, feeSink, fee);
        emit FeeTaken(id, fee);
        return gross - fee;
    }
}
