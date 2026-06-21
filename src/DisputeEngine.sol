// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IContractRegistry} from "./interfaces/IContractRegistry.sol";
import {IArbiterRegistry} from "./interfaces/IArbiterRegistry.sol";
import {IArbiterStake} from "./interfaces/IArbiterStake.sol";
import {VRFConsumerBaseV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/VRFConsumerBaseV2Plus.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {
    MissionState,
    Outcome,
    DisputePhase,
    VoteRegime,
    VotingMode,
    Panel,
    ArbiterStatus
} from "./Types.sol";

/// @title DisputeEngine
/// @notice Drives the full dispute lifecycle (spec §6.4, §7, §10): bilateral
///         MEDIATION first, and — on timeout — escalation to an arbiter PANEL that
///         votes a verdict. Two voting regimes: Approval (§10.1, factual yes/no, falls
///         through to Delphi on reject) and Delphi (§10.2, 2-round commit-reveal +
///         median-of-mentions tally). It owns dispute sub-state ONLY; every mission
///         transition and fund move goes through the ContractRegistry, which stays the
///         sole EscrowVault controller. The engine is the ArbiterRegistry's `updater`.
/// @dev    Storage append-only (UUPS retrofit at Phase 4). The §10 per-mission config
///         lives HERE, not in the registry: the engine is its only consumer, so the
///         fund-authority contract stays lean (no dispute policy in it).
contract DisputeEngine is VRFConsumerBaseV2Plus {
    /// @notice Mission orchestration + fund-authority seam (immutable wiring).
    IContractRegistry public immutable registry;
    /// @notice Arbiter roster + reputation-weighted draw (immutable wiring).
    IArbiterRegistry public immutable arbiters;
    /// @notice Deployer — may wire the optional stake module once.
    address public immutable deployer;
    /// @notice Optional monetary-stake module (Phase 2.x slice 6). Unset ⇒ no stake
    ///         locking/slashing (backwards-compatible); reputation penalty alone applies.
    IArbiterStake public stake;

    // ── Chainlink VRF v2.5 (CR-1: panel draw entropy) ────────────────────────────
    /// @notice VRF gas lane key hash (network-specific, set at deploy).
    bytes32 public immutable vrfKeyHash;
    /// @notice VRF subscription id funding the requests.
    uint256 public immutable vrfSubId;
    /// @notice Callback gas budget for fulfillRandomWords (the draw loop is O(roster)).
    uint32 public immutable vrfCallbackGasLimit;
    /// @notice Block confirmations before the coordinator fulfils.
    uint16 public immutable vrfRequestConfirmations;

    /// @dev Pending draw context, keyed by VRF requestId. The draw is performed in the
    ///      coordinator callback (CR-1: entropy is unpredictable + unbiasable).
    struct DrawRequest {
        uint256 missionId;
        bool isReset; // false = escalation seat; true = abstention redraw
        uint8[] slots; // reset only: neutral indices to refill
    }

    mapping(uint256 => DrawRequest) internal _drawReq;

    /// @notice Forced bilateral mediation window (spec §6.4 "~15 jours").
    uint64 public constant MEDIATION_WINDOW = 15 days;

    uint16 internal constant BPS = 10_000;
    /// @notice Share (of an abstainer's slash) routed to the diligent neutrals on the
    ///         same panel; the remainder + rounding dust goes to the stake sink.
    uint16 internal constant HONEST_SHARE_BPS = 5000;
    uint8 internal constant MENTION_COUNT = 5; // TF·F·A·D·I (Types.Mention)
    /// @notice Per-round window an arbiter has to act before being treated as
    ///         abstaining (§7 "abstention = faute grave"). Side-project default.
    uint64 public constant VOTE_WINDOW = 7 days;
    /// @notice Tier-0 VRT base reward per seated panel member on a verdict (the registry,
    ///         as VRT's minter, applies the halving + cap and swallows any failure).
    uint256 internal constant ARBITER_REWARD = 3e18;

    // ── Mediation (Phase 2 v1) ───────────────────────────────────────────────────

    struct Settlement {
        address proposer;
        uint16 refundClientBps;
    }

    mapping(uint256 => uint64) public mediationDeadline;
    mapping(uint256 => Settlement) public pendingSettlement;

    // ── §10 signature-time config (the panel's input) ────────────────────────────

    /// @dev Set once by the client while the mission is still Signing. Captures
    ///      everything the panel needs that the Mission struct doesn't store.
    struct DisputeConfig {
        bool set;
        uint8 panelSize; // 3 / 5 / 7 (odd ⇒ 2 defense + odd neutrals ⇒ clean majority)
        VoteRegime regime; // starting regime (Approval cascades to Delphi on reject)
        VotingMode mode; // jurisprudence tag only (Standard/Advanced/Custom)
        bytes32 domain; // sector tag the draw filters on
        address defenseClient; // slot 1 (chosen at signature)
        address defenseProvider; // slot 2 (chosen at signature)
        uint8 round2SpreadThreshold; // Delphi: trigger round 2 if mention spread ≥ this
        uint8 maxResets; // degraded-mode trigger (slice 6)
        Outcome[] outcomes; // ordered O_min → O_max, incl. the two universals
    }

    mapping(uint256 => DisputeConfig) internal _config;

    // ── Panel + voting state (set on escalation) ─────────────────────────────────

    mapping(uint256 => DisputePhase) public phase; // Mediation → Panel/Voting → Decided
    mapping(uint256 => Panel) internal _panel;
    /// @dev Mutable regime: starts at config.regime, flips Approval→Delphi on reject.
    mapping(uint256 => VoteRegime) public activeRegime;
    /// @dev 0 = approval ballot, 1 = Delphi round 1, 2 = Delphi round 2.
    mapping(uint256 => uint8) public round;

    // Approval ballot
    mapping(uint256 => mapping(address => bool)) public approvalVoted;
    mapping(uint256 => uint16) public approveCount;
    mapping(uint256 => uint16) public rejectCount;

    // Delphi commit-reveal (round 1)
    mapping(uint256 => mapping(address => bytes32)) public commitOf;
    mapping(uint256 => uint16) public commitCount;
    mapping(uint256 => uint16) public revealCount;
    // Revealed/round-2 ballot, overwritten per round
    mapping(uint256 => mapping(address => uint8)) public voteOutcome;
    mapping(uint256 => mapping(address => uint8)) public voteMention;
    mapping(uint256 => mapping(address => bool)) internal _voted; // acted in current round
    mapping(uint256 => uint16) public roundVoteCount; // submissions in current round

    // Slice 6: abstention/reset
    mapping(uint256 => uint64) public voteDeadline; // current round's action deadline
    mapping(uint256 => uint8) public resets; // reset rounds consumed (vs config.maxResets)

    error NotParty();
    error NotCounterparty();
    error WrongState();
    error NoSettlement();
    error InvalidBps();
    error ConfigAlreadySet();
    error NotSigning();
    error BadConfig();
    error NotClient();
    error DeadlineNotReached();
    error WrongPhase();
    error NotNeutral();
    error WrongRound();
    error AlreadyActed();
    error CommitPhaseOpen();
    error BadReveal();
    error BadVote();
    error VoteWindowOpen();
    error NothingToReset();
    error NotDeployer();
    error StakeAlreadySet();
    error ZeroStake();

    event DisputeOpened(uint256 indexed id, address indexed opener, uint64 mediationDeadline);
    event SettlementProposed(uint256 indexed id, address indexed proposer, uint16 refundClientBps);
    event SettlementAccepted(uint256 indexed id, address indexed acceptor, uint16 refundClientBps);
    event ConfigSet(uint256 indexed id, uint8 panelSize, VoteRegime regime, bytes32 domain);
    event EscalationRequested(uint256 indexed id, uint256 requestId);
    event PanelResetRequested(uint256 indexed id, uint256 requestId, uint8 abstainers);
    event Escalated(uint256 indexed id, address[] neutrals);
    event ApprovalVoted(uint256 indexed id, address indexed neutral, bool approve);
    event DelphiStarted(uint256 indexed id, uint8 round);
    event Committed(uint256 indexed id, address indexed neutral);
    event Revealed(uint256 indexed id, address indexed neutral, uint8 outcome, uint8 mention);
    event Decided(uint256 indexed id, uint8 outcomeIndex);
    event PanelReset(uint256 indexed id, uint8 resetCount, address[] replacements);

    constructor(
        IContractRegistry registry_,
        IArbiterRegistry arbiters_,
        address vrfCoordinator,
        bytes32 vrfKeyHash_,
        uint256 vrfSubId_,
        uint32 vrfCallbackGasLimit_,
        uint16 vrfRequestConfirmations_
    ) VRFConsumerBaseV2Plus(vrfCoordinator) {
        registry = registry_;
        arbiters = arbiters_;
        deployer = msg.sender;
        vrfKeyHash = vrfKeyHash_;
        vrfSubId = vrfSubId_;
        vrfCallbackGasLimit = vrfCallbackGasLimit_;
        vrfRequestConfirmations = vrfRequestConfirmations_;
    }

    /// @notice Wire the optional stake module once, by the deployer. Unset ⇒ the
    ///         engine never locks/slashes — backwards-compatible no-op everywhere
    ///         the module is consulted.
    function setStake(address stake_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(stake) != address(0)) revert StakeAlreadySet();
        if (stake_ == address(0)) revert ZeroStake();
        stake = IArbiterStake(stake_);
    }

    // ── Mediation (unchanged from Phase 2 v1) ────────────────────────────────────

    function openDispute(uint256 id) external {
        (address client, address provider, MissionState state) = registry.missionParties(id);
        if (msg.sender != client && msg.sender != provider) revert NotParty();
        if (state != MissionState.Active && state != MissionState.Delivered) revert WrongState();

        uint64 dl = uint64(block.timestamp) + MEDIATION_WINDOW;
        mediationDeadline[id] = dl;
        registry.markDisputed(id);
        emit DisputeOpened(id, msg.sender, dl);
    }

    function proposeSettlement(uint256 id, uint16 refundClientBps) external {
        (address client, address provider, MissionState state) = registry.missionParties(id);
        if (msg.sender != client && msg.sender != provider) revert NotParty();
        if (state != MissionState.Disputed) revert WrongState();
        if (refundClientBps > BPS) revert InvalidBps();

        pendingSettlement[id] = Settlement({proposer: msg.sender, refundClientBps: refundClientBps});
        emit SettlementProposed(id, msg.sender, refundClientBps);
    }

    function acceptSettlement(uint256 id) external {
        Settlement memory s = pendingSettlement[id];
        if (s.proposer == address(0)) revert NoSettlement();

        (address client, address provider,) = registry.missionParties(id);
        if (msg.sender != client && msg.sender != provider) revert NotParty();
        if (msg.sender == s.proposer) revert NotCounterparty();

        delete pendingSettlement[id];
        Outcome memory outcome = Outcome({
            refundClientBps: s.refundClientBps,
            payProviderBps: BPS - s.refundClientBps,
            providerPenaltyBps: 0
        });
        registry.resolveDispute(id, outcome);
        emit SettlementAccepted(id, msg.sender, s.refundClientBps);
    }

    // ── Slice 1: §10 config capture ──────────────────────────────────────────────

    /// @notice Client locks the §10 dispute config at signature time (mission still
    ///         Signing). Set-once. Mediation works without it — only escalation needs
    ///         it, so existing flows are untouched.
    /// @param  outcomes ordered O_min → O_max, including the two universals. Pass empty
    ///         to accept the default ladder (O_min · 75/25 · 50/50 · 10/90 · O_max).
    /// @dev    ponytail: client captures BOTH defense slots here; full bilateral
    ///         signature (each party picks their own) is a signature-flow concern, not
    ///         a panel one. No preference-intersection slot — all neutrals are drawn.
    function setDisputeConfig(
        uint256 id,
        uint8 panelSize,
        VoteRegime regime,
        VotingMode mode,
        bytes32 domain,
        address defenseClient,
        address defenseProvider,
        uint8 round2SpreadThreshold,
        uint8 maxResets,
        Outcome[] calldata outcomes
    ) external {
        (address client,, MissionState state) = registry.missionParties(id);
        if (msg.sender != client) revert NotClient();
        if (state != MissionState.Signing) revert NotSigning();
        DisputeConfig storage c = _config[id];
        if (c.set) revert ConfigAlreadySet();

        if (panelSize != 3 && panelSize != 5 && panelSize != 7) revert BadConfig();
        _validateDefense(id, domain, defenseClient, defenseProvider); // distinctness, party-exclusion, registration, domain, stake

        c.set = true;
        c.panelSize = panelSize;
        c.regime = regime;
        c.mode = mode;
        c.domain = domain;
        c.defenseClient = defenseClient;
        c.defenseProvider = defenseProvider;
        c.round2SpreadThreshold = round2SpreadThreshold;
        c.maxResets = maxResets;

        if (outcomes.length == 0) {
            _pushDefaultOutcomes(c);
        } else {
            _validateAndStoreOutcomes(c, outcomes);
        }
        emit ConfigSet(id, panelSize, regime, domain);
    }

    /// @dev Defense-slot validation (extracted to keep setDisputeConfig under the stack
    ///      limit): two distinct arbiters, neither a mission party (CR-1 party-exclusion),
    ///      both registered, both serving the domain, both meeting MIN_STAKE if wired.
    function _validateDefense(uint256 id, bytes32 domain, address defenseClient, address defenseProvider)
        private
        view
    {
        if (defenseClient == defenseProvider) revert BadConfig();
        (address client, address provider,) = registry.missionParties(id);
        if (
            defenseClient == client || defenseClient == provider || defenseProvider == client
                || defenseProvider == provider
        ) revert BadConfig();
        if (!arbiters.isRegistered(defenseClient) || !arbiters.isRegistered(defenseProvider)) revert BadConfig();
        if (!arbiters.servesDomain(defenseClient, domain) || !arbiters.servesDomain(defenseProvider, domain)) {
            revert BadConfig();
        }
        if (address(stake) != address(0)) {
            uint256 min = stake.MIN_STAKE();
            if (stake.stakeOf(defenseClient) < min || stake.stakeOf(defenseProvider) < min) revert BadConfig();
        }
    }

    /// @dev Default ladder when parties define nothing (spec §10): O_min, 75/25,
    ///      50/50, 10/90, O_max. refund/pay are escrow %; penalty = the residual.
    function _pushDefaultOutcomes(DisputeConfig storage c) private {
        c.outcomes.push(Outcome({refundClientBps: BPS, payProviderBps: 0, providerPenaltyBps: 0})); // O_min
        c.outcomes.push(Outcome({refundClientBps: 7500, payProviderBps: 2500, providerPenaltyBps: 0}));
        c.outcomes.push(Outcome({refundClientBps: 5000, payProviderBps: 5000, providerPenaltyBps: 0}));
        c.outcomes.push(Outcome({refundClientBps: 1000, payProviderBps: 9000, providerPenaltyBps: 0}));
        c.outcomes.push(Outcome({refundClientBps: 0, payProviderBps: BPS, providerPenaltyBps: 0})); // O_max
    }

    /// @dev Custom ladder: 2–5 intermediates ⇒ 4–7 total once the universals are
    ///      counted. Each outcome's three bps must sum to 1e4 (so resolveDispute
    ///      strands no dust) and refund must be strictly DECREASING O_min→O_max
    ///      (the spec's strict ordering: more client-favorable first).
    function _validateAndStoreOutcomes(DisputeConfig storage c, Outcome[] calldata outcomes) private {
        uint256 len = outcomes.length;
        if (len < 4 || len > 7) revert BadConfig();
        uint16 prevRefund = type(uint16).max;
        for (uint256 i; i < len; i++) {
            Outcome calldata o = outcomes[i];
            if (uint256(o.refundClientBps) + o.payProviderBps + o.providerPenaltyBps != BPS) revert BadConfig();
            if (o.refundClientBps >= prevRefund) revert BadConfig(); // strictly decreasing
            prevRefund = o.refundClientBps;
            c.outcomes.push(o);
        }
    }

    /// @notice Read the stored config (returns the struct incl. the outcome ladder;
    ///         the auto-generated mapping getter can't expose the nested array).
    function getConfig(uint256 id) external view returns (DisputeConfig memory) {
        return _config[id];
    }

    /// @notice The seated panel for a mission.
    function getPanel(uint256 id) external view returns (Panel memory) {
        return _panel[id];
    }

    // ── Slice 3: escalation (form the panel) ─────────────────────────────────────

    /// @notice After the mediation window lapses with no settlement, either party
    ///         escalates: engage both defense arbiters and REQUEST VRF randomness. The
    ///         neutral draw + ballot open happen on the coordinator callback (CR-1), so
    ///         the dispute sits in AwaitingDraw until then.
    function escalate(uint256 id) external {
        (address client, address provider, MissionState state) = registry.missionParties(id);
        if (msg.sender != client && msg.sender != provider) revert NotParty();
        if (state != MissionState.Disputed) revert WrongState();
        if (phase[id] != DisputePhase.Mediation) revert WrongPhase();
        uint64 dl = mediationDeadline[id];
        if (dl == 0 || block.timestamp < dl) revert DeadlineNotReached();

        DisputeConfig storage c = _config[id];
        if (!c.set) revert BadConfig();

        // Engage + seat the two defense slots now; the neutral draw happens on the VRF
        // callback (CR-1) so no party can grind the selection entropy.
        arbiters.setStatus(c.defenseClient, ArbiterStatus.Engaged);
        arbiters.setStatus(c.defenseProvider, ArbiterStatus.Engaged);
        Panel storage p = _panel[id];
        p.size = c.panelSize;
        p.defenseClient = c.defenseClient;
        p.defenseProvider = c.defenseProvider;

        uint256 reqId = _requestDraw(id, false, new uint8[](0));
        emit EscalationRequested(id, reqId);
    }

    /// @dev Request one VRF word; park the draw context under its requestId and move the
    ///      dispute to AwaitingDraw until the coordinator calls back.
    function _requestDraw(uint256 id, bool isReset, uint8[] memory slots) private returns (uint256 reqId) {
        reqId = s_vrfCoordinator.requestRandomWords(
            VRFV2PlusClient.RandomWordsRequest({
                keyHash: vrfKeyHash,
                subId: vrfSubId,
                requestConfirmations: vrfRequestConfirmations,
                callbackGasLimit: vrfCallbackGasLimit,
                numWords: 1,
                extraArgs: VRFV2PlusClient._argsToBytes(VRFV2PlusClient.ExtraArgsV1({nativePayment: false}))
            })
        );
        DrawRequest storage dr = _drawReq[reqId];
        dr.missionId = id;
        dr.isReset = isReset;
        dr.slots = slots;
        phase[id] = DisputePhase.AwaitingDraw;
    }

    /// @notice VRF callback (coordinator-only, enforced by rawFulfillRandomWords). Seats
    ///         the drawn neutrals for an escalation, or refills abstainer slots for a
    ///         reset, then opens/restarts the ballot. The AwaitingDraw guard makes a
    ///         duplicate/stale fulfilment a no-op.
    function fulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) internal override {
        DrawRequest storage dr = _drawReq[requestId];
        uint256 id = dr.missionId;
        if (phase[id] != DisputePhase.AwaitingDraw) return; // unknown / already fulfilled
        uint256 rand = randomWords[0];
        Panel storage p = _panel[id];
        bytes32 domain = _config[id].domain;

        if (!dr.isReset) {
            address[] memory neutrals =
                arbiters.drawPanel(domain, uint256(p.size) - 2, rand, _escalateExcludes(id, p));
            p.neutrals = neutrals;
            if (address(stake) != address(0)) {
                stake.lock(p.defenseClient);
                stake.lock(p.defenseProvider);
                for (uint256 i; i < neutrals.length; i++) stake.lock(neutrals[i]);
            }
            _openFirstBallot(id);
            emit Escalated(id, neutrals);
        } else {
            address[] storage ns = p.neutrals;
            address[] memory repl = arbiters.drawPanel(domain, dr.slots.length, rand, _resetExcludes(id, ns));
            for (uint256 i; i < dr.slots.length; i++) {
                uint8 slot = dr.slots[i];
                address left = ns[slot]; // departing abstainer (already status-released)
                ns[slot] = repl[i];
                if (address(stake) != address(0)) {
                    stake.unlock(left);
                    stake.lock(repl[i]);
                }
            }
            resets[id]++;
            _restartRound(id);
            // restore the balloting phase the reset paused (AwaitingDraw → Panel/Voting).
            phase[id] = activeRegime[id] == VoteRegime.Approval ? DisputePhase.Panel : DisputePhase.Voting;
            emit PanelReset(id, resets[id], repl);
        }
        delete _drawReq[requestId];
    }

    /// @dev parties + both defense (excludes for the escalation neutral draw).
    function _escalateExcludes(uint256 id, Panel storage p) private view returns (address[] memory ex) {
        (address client, address provider,) = registry.missionParties(id);
        ex = new address[](4);
        ex[0] = client;
        ex[1] = provider;
        ex[2] = p.defenseClient;
        ex[3] = p.defenseProvider;
    }

    /// @dev Open the first ballot once neutrals are seated (Approval ⇒ Panel, Delphi ⇒ Voting r1).
    function _openFirstBallot(uint256 id) private {
        VoteRegime regime = _config[id].regime;
        activeRegime[id] = regime;
        voteDeadline[id] = uint64(block.timestamp) + VOTE_WINDOW;
        if (regime == VoteRegime.Approval) {
            round[id] = 0;
            phase[id] = DisputePhase.Panel;
        } else {
            round[id] = 1;
            phase[id] = DisputePhase.Voting;
            emit DelphiStarted(id, 1);
        }
    }

    // ── Slice 4: Approval regime (§10.1) ─────────────────────────────────────────

    /// @notice A neutral records a binary factual judgment. Majority approve ⇒ O_min
    ///         presumed; majority reject ⇒ the case falls through to Delphi.
    /// @dev    ponytail: plain tallied vote, not commit-reveal — a binary factual
    ///         constat needs no secrecy/anchoring protection. Add commit-reveal if
    ///         approval-gaming ever shows up.
    function approvalVote(uint256 id, bool approve) external {
        if (phase[id] != DisputePhase.Panel || activeRegime[id] != VoteRegime.Approval) revert WrongPhase();
        if (!_isNeutral(id, msg.sender)) revert NotNeutral();
        if (approvalVoted[id][msg.sender]) revert AlreadyActed();

        approvalVoted[id][msg.sender] = true;
        if (approve) approveCount[id]++;
        else rejectCount[id]++;
        emit ApprovalVoted(id, msg.sender, approve);

        uint16 n = uint16(_panel[id].neutrals.length);
        if (approveCount[id] + rejectCount[id] == n) {
            if (approveCount[id] * 2 > n) {
                _decide(id, 0); // O_min (outcomes[0])
            } else {
                // reject majority → switch to Delphi round 1
                activeRegime[id] = VoteRegime.Delphi;
                round[id] = 1;
                phase[id] = DisputePhase.Voting;
                voteDeadline[id] = uint64(block.timestamp) + VOTE_WINDOW;
                emit DelphiStarted(id, 1);
            }
        }
    }

    // ── Slice 5: Delphi 2-round (§10.2) ──────────────────────────────────────────

    /// @notice Round 1: each neutral commits keccak256(abi.encode(outcomeIdx, mention,
    ///         salt)). Nobody sees another's vote until reveal — independence preserved.
    function commitVote(uint256 id, bytes32 commitment) external {
        if (!_inDelphi(id) || round[id] != 1) revert WrongRound();
        if (!_isNeutral(id, msg.sender)) revert NotNeutral();
        if (commitOf[id][msg.sender] != bytes32(0)) revert AlreadyActed();

        commitOf[id][msg.sender] = commitment;
        commitCount[id]++;
        emit Committed(id, msg.sender);
    }

    /// @notice Round 1: reveal after ALL have committed (no early reveal). Stores the
    ///         (outcome, mention). When all reveal, tally — or trigger round 2 if the
    ///         mention spread exceeds the per-mission threshold.
    function revealVote(uint256 id, uint8 outcomeIdx, uint8 mention, bytes32 salt) external {
        if (!_inDelphi(id) || round[id] != 1) revert WrongRound();
        if (!_isNeutral(id, msg.sender)) revert NotNeutral();
        uint16 n = uint16(_panel[id].neutrals.length);
        if (commitCount[id] != n) revert CommitPhaseOpen(); // all must be committed first
        bytes32 c = commitOf[id][msg.sender];
        if (c == bytes32(0) || _voted[id][msg.sender]) revert AlreadyActed();
        if (keccak256(abi.encode(outcomeIdx, mention, salt)) != c) revert BadReveal();
        if (outcomeIdx >= _config[id].outcomes.length || mention >= MENTION_COUNT) revert BadVote();

        _voted[id][msg.sender] = true;
        voteOutcome[id][msg.sender] = outcomeIdx;
        voteMention[id][msg.sender] = mention;
        revealCount[id]++;
        roundVoteCount[id]++;
        emit Revealed(id, msg.sender, outcomeIdx, mention);

        if (revealCount[id] == n) {
            if (_spread(id) >= _config[id].round2SpreadThreshold) {
                _startRound2(id);
            } else {
                _tallyDelphi(id);
            }
        }
    }

    /// @notice Round 2: neutrals re-vote anonymously — maintain (resubmit same) or
    ///         revise. Plain vote: independence was already captured by the round-1
    ///         commit-reveal, so no second commit phase is needed.
    function reviseVote(uint256 id, uint8 outcomeIdx, uint8 mention) external {
        if (!_inDelphi(id) || round[id] != 2) revert WrongRound();
        if (!_isNeutral(id, msg.sender)) revert NotNeutral();
        if (_voted[id][msg.sender]) revert AlreadyActed();
        if (outcomeIdx >= _config[id].outcomes.length || mention >= MENTION_COUNT) revert BadVote();

        _voted[id][msg.sender] = true;
        voteOutcome[id][msg.sender] = outcomeIdx;
        voteMention[id][msg.sender] = mention;
        roundVoteCount[id]++;

        if (roundVoteCount[id] == uint16(_panel[id].neutrals.length)) _tallyDelphi(id);
    }

    function _startRound2(uint256 id) private {
        round[id] = 2;
        roundVoteCount[id] = 0;
        voteDeadline[id] = uint64(block.timestamp) + VOTE_WINDOW;
        address[] memory ns = _panel[id].neutrals;
        for (uint256 i; i < ns.length; i++) {
            _voted[id][ns[i]] = false; // reopen for the revise ballot
        }
        emit DelphiStarted(id, 2);
    }

    /// @dev Mention spread (max − min) across revealed round-1 votes. ponytail: a
    ///      range proxy for the spec's std-dev — robust on a 1–5-arbiter ordinal
    ///      panel and integer-cheap. The escrow-tier gating (§10) is folded into the
    ///      per-mission threshold: set it to 5 (> max spread 4) to disable round 2.
    function _spread(uint256 id) private view returns (uint8) {
        address[] memory ns = _panel[id].neutrals;
        uint8 lo = type(uint8).max;
        uint8 hi;
        for (uint256 i; i < ns.length; i++) {
            uint8 mv = voteMention[id][ns[i]];
            if (mv < lo) lo = mv;
            if (mv > hi) hi = mv;
        }
        return hi - lo;
    }

    /// @dev Tally = median over uint(Mention), then the outcome of the median-grade
    ///      neutral, tie-broken to the lowest outcome index (most client-favorable).
    ///      Mention order is load-bearing (Types.Mention: best→worst). Neutrals are
    ///      odd, so the median is a single, unambiguous grade.
    function _tallyDelphi(uint256 id) private {
        address[] memory ns = _panel[id].neutrals;
        uint256 n = ns.length;
        uint8[] memory ms = new uint8[](n);
        for (uint256 i; i < n; i++) {
            ms[i] = voteMention[id][ns[i]];
        }
        // insertion sort (n ≤ 5)
        for (uint256 i = 1; i < n; i++) {
            uint8 key = ms[i];
            uint256 j = i;
            while (j > 0 && ms[j - 1] > key) {
                ms[j] = ms[j - 1];
                j--;
            }
            ms[j] = key;
        }
        uint8 medMention = ms[n / 2];

        uint256 winner = type(uint256).max;
        for (uint256 i; i < n; i++) {
            address a = ns[i];
            if (voteMention[id][a] == medMention) {
                uint256 o = voteOutcome[id][a];
                if (o < winner) winner = o;
            }
        }
        // winner is an outcome index < outcomes.length (≤ 7) — never truncates.
        // forge-lint: disable-next-line(unsafe-typecast)
        _decide(id, uint8(winner));
    }

    function _decide(uint256 id, uint8 outcomeIndex) private {
        phase[id] = DisputePhase.Decided;
        Outcome memory o = _config[id].outcomes[outcomeIndex];
        registry.resolveDispute(id, o);
        _rewardPanel(id);
        _unlockPanel(id);
        emit Decided(id, outcomeIndex);
    }

    /// @dev Friedman-aligned deadlock resolution (§7 "mode dégradé"): when the abstention
    ///      resets are exhausted, resolve escrow to the MEDIAN rung of the parties'
    ///      pre-agreed outcome ladder — a consented Schelling point, not an imposed
    ///      authority. The failed panel earns NO reward; stake locks release.
    function _degradedResolve(uint256 id) private {
        uint8 mid = uint8(_config[id].outcomes.length / 2); // ≤7 rungs ⇒ never truncates
        phase[id] = DisputePhase.Decided;
        registry.resolveDispute(id, _config[id].outcomes[mid]);
        _unlockPanel(id);
        emit Decided(id, mid);
    }

    /// @dev Mint usage VRT to every member who saw the verdict through: the 2 defense
    ///      slots + the FINAL neutral set (abstainers reset out of the panel are already
    ///      replaced, so only actual participants remain). Routed through the registry —
    ///      VRT's sole minter — which swallows any emission failure, so a verdict that
    ///      moved escrow can never be bricked by the reward.
    function _rewardPanel(uint256 id) private {
        Panel storage p = _panel[id];
        registry.mintArbiterReward(p.defenseClient, ARBITER_REWARD);
        registry.mintArbiterReward(p.defenseProvider, ARBITER_REWARD);
        address[] storage ns = p.neutrals;
        for (uint256 i; i < ns.length; i++) {
            registry.mintArbiterReward(ns[i], ARBITER_REWARD);
        }
    }

    /// @dev Release every currently-seated arbiter on any terminal resolution: restore
    ///      status to Available AND unlock the stake lock. CR-2: the status restore is the
    ///      fix — without it panelists stay Engaged forever and the drawable roster drains
    ///      until escalate reverts protocol-wide. Status is restored even when the stake
    ///      module is unwired (the freeze is independent of stake); stake unlocks only when
    ///      wired. ponytail: status is a single global flag, not refcounted like stake locks,
    ///      so an arbiter seated on two concurrent panels is freed by the first to resolve —
    ///      acceptable while disputes are effectively sequential; refcount it if that bites.
    function _unlockPanel(uint256 id) private {
        Panel storage p = _panel[id];
        bool hasStake = address(stake) != address(0);
        arbiters.setStatus(p.defenseClient, ArbiterStatus.Available);
        arbiters.setStatus(p.defenseProvider, ArbiterStatus.Available);
        if (hasStake) {
            stake.unlock(p.defenseClient);
            stake.unlock(p.defenseProvider);
        }
        address[] storage ns = p.neutrals;
        for (uint256 i; i < ns.length; i++) {
            arbiters.setStatus(ns[i], ArbiterStatus.Available);
            if (hasStake) stake.unlock(ns[i]);
        }
    }

    /// @dev Slash each abstainer's stake by half (mirrors the §7 reputation halving), then
    ///      split the pot: HONEST_SHARE_BPS to the diligent neutrals (credited into their
    ///      stake), the remainder + any rounding dust to the stake sink. `absent[i]` marks
    ///      neutral `ns[i]` as an abstainer.
    /// @dev HI-4: degrade gracefully — skip the MONETARY slash entirely (reputation penalty,
    ///      applied by the caller, still stands) when the stake module is unwired OR its sink
    ///      is unset. Otherwise payoutToSink would revert ZeroSink inside the reset and, post
    ///      VRF, that revert sits in a path that must never brick the dispute. The deploy
    ///      script's wired-assertion (HI-6) is what guarantees the sink is set in production.
    function _slashAbstainers(uint256 id, address[] storage ns, bool[] memory absent, uint256 nAbsent)
        private
    {
        if (address(stake) == address(0) || stake.sink() == address(0)) return;
        uint256 n = ns.length;
        uint256 diligent = n - nAbsent;
        for (uint256 i; i < n; i++) {
            if (!absent[i]) continue;
            address a = ns[i];
            // HI-3: the stake module caps cumulative slashing at 50% of stake-at-lock, so
            // concurrent/repeated slashes can't compound past the intended single penalty.
            uint256 slash = stake.slashable(a);
            if (slash == 0) continue;
            uint256 honest = diligent == 0 ? 0 : (slash * HONEST_SHARE_BPS) / BPS;
            if (honest != 0) {
                uint256 per = honest / diligent;
                uint256 given;
                for (uint256 j; j < n; j++) {
                    if (absent[j]) continue;
                    stake.moveStake(a, ns[j], per);
                    given += per;
                }
                stake.payoutToSink(a, slash - given); // sinkShare + honest dust
            } else {
                stake.payoutToSink(a, slash); // no diligent ⇒ everything to sink
            }
        }
    }

    // ── Slice 6: abstention / reset (§7) ─────────────────────────────────────────

    /// @notice Permissionless after the round's window lapses: arbiters who failed to
    ///         act are penalised (reputation halved, §7 "faute grave"), released from
    ///         the panel, and replaced by a fresh weighted draw; the round restarts.
    ///         Breaks deadlock so escrow can't freeze forever.
    /// @dev    ponytail: MONETARY STAKE is slashed here (half, split honest/sink — Phase
    ///         2.x slice 6) when the stake module is wired; the reputation penalty applies
    ///         either way. Once `maxResets` is exhausted the round can't redraw forever:
    ///         it DEGRADES to the median outcome rung (§7 "mode dégradé", see
    ///         `_degradedResolve`) instead of reverting — escrow always reaches a verdict.
    function resetForAbstention(uint256 id) external {
        DisputePhase ph = phase[id];
        if (ph != DisputePhase.Panel && ph != DisputePhase.Voting) revert WrongPhase();
        if (block.timestamp <= voteDeadline[id]) revert VoteWindowOpen();

        address[] storage ns = _panel[id].neutrals;
        uint256 n = ns.length;
        bytes32 domain = _config[id].domain;

        bool[] memory absent = new bool[](n);
        uint256 nAbsent;
        for (uint256 i; i < n; i++) {
            if (_isAbstainer(id, ns[i], n)) {
                absent[i] = true;
                nAbsent++;
            }
        }
        if (nAbsent == 0) revert NothingToReset();

        // penalise reputation + release status of the abstainers now. Their STAKE locks are
        // handed to replacements on the VRF callback, or released by _unlockPanel if degraded.
        for (uint256 i; i < n; i++) {
            if (!absent[i]) continue;
            address a = ns[i];
            arbiters.setReputation(a, domain, arbiters.reputation(a, domain) / 2);
            arbiters.setStatus(a, ArbiterStatus.Available);
        }
        _slashAbstainers(id, ns, absent, nAbsent);

        // resets exhausted ⇒ degraded resolve (no redraw ⇒ no VRF). _degradedResolve
        // releases every still-seated lock (incl. the just-penalised abstainers).
        if (resets[id] >= _config[id].maxResets) {
            _degradedResolve(id);
            emit PanelReset(id, resets[id], new address[](0)); // no replacements
            return;
        }

        // request VRF for the replacement draw; remember which neutral slots to refill.
        uint8[] memory slots = new uint8[](nAbsent);
        uint256 s;
        for (uint256 i; i < n; i++) {
            if (absent[i]) slots[s++] = uint8(i);
        }
        uint256 reqId = _requestDraw(id, true, slots);
        emit PanelResetRequested(id, reqId, uint8(nAbsent));
    }

    /// @dev Has `a` failed to act in the current stage? Stage is read from phase/round.
    function _isAbstainer(uint256 id, address a, uint256 n) private view returns (bool) {
        if (phase[id] == DisputePhase.Panel) return !approvalVoted[id][a]; // approval
        if (round[id] == 1) {
            // Delphi round 1: commit phase until all committed, then reveal phase
            if (commitCount[id] < n) return commitOf[id][a] == bytes32(0);
            return !_voted[id][a];
        }
        return !_voted[id][a]; // Delphi round 2
    }

    /// @dev parties + both defense + every current neutral.
    function _resetExcludes(uint256 id, address[] storage ns) private view returns (address[] memory ex) {
        (address client, address provider,) = registry.missionParties(id);
        uint256 n = ns.length;
        ex = new address[](4 + n);
        ex[0] = client;
        ex[1] = provider;
        ex[2] = _panel[id].defenseClient;
        ex[3] = _panel[id].defenseProvider;
        for (uint256 i; i < n; i++) {
            ex[4 + i] = ns[i];
        }
    }

    /// @dev Wipe the current round's ballot state for the (post-swap) neutral set and
    ///      refresh the window — the round reruns from its start.
    function _restartRound(uint256 id) private {
        address[] memory ns = _panel[id].neutrals;
        for (uint256 i; i < ns.length; i++) {
            address a = ns[i];
            approvalVoted[id][a] = false;
            commitOf[id][a] = bytes32(0);
            _voted[id][a] = false;
        }
        approveCount[id] = 0;
        rejectCount[id] = 0;
        commitCount[id] = 0;
        revealCount[id] = 0;
        roundVoteCount[id] = 0;
        voteDeadline[id] = uint64(block.timestamp) + VOTE_WINDOW;
    }

    // ── helpers ──────────────────────────────────────────────────────────────────

    function _inDelphi(uint256 id) private view returns (bool) {
        return phase[id] == DisputePhase.Voting && activeRegime[id] == VoteRegime.Delphi;
    }

    function _isNeutral(uint256 id, address who) private view returns (bool) {
        address[] memory ns = _panel[id].neutrals;
        for (uint256 i; i < ns.length; i++) {
            if (ns[i] == who) return true;
        }
        return false;
    }
}
