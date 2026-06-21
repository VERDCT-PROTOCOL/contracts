// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title VERDCT shared domain vocabulary
/// @notice Cross-module enums and value-types ONLY. Aggregate structs (Mission,
///         Arbiter) are owned by their module (ContractRegistry, ArbiterRegistry)
///         and declared there — keeping modules decoupled from each other's fields.
/// @dev    Phase 0: shapes only, no logic. Enum ORDER is load-bearing — see notes.

// ─────────────────────────────────────────────────────────────────────────────
// Mission lifecycle
// ─────────────────────────────────────────────────────────────────────────────

/// @dev Spec §14 core states + Signing (async wizard co-signature, §13).
///      Mediation/panel are phases *within* Disputed — see DisputePhase.
enum MissionState {
    Signing,    // created, awaiting both signatures + escrow funding
    Active,     // funded, provider working
    Delivered,  // deliverable submitted, client review window open
    Disputed,   // dispute opened (see DisputePhase for sub-state)
    Resolved,   // closed with payout (accept, mediation deal, or verdict)
    Failed      // non-delivery / O_min outcome (§6.1)
}

/// @dev Sub-state machine once MissionState == Disputed (§6.3, §6.4, §7).
enum DisputePhase {
    Mediation,    // forced bilateral window (~15d, §6.4)
    Panel,        // escalated: arbiters selected, dossier open
    Voting,       // deliberation/voting in progress
    Decided,      // verdict reached
    AwaitingDraw  // escalation/reset requested VRF; neutrals seated on fulfillment (CR-1)
}

/// @dev Mission type — drives template, required domains, default outcomes,
///      default delays (§14). Order not significant.
enum MissionType {
    Research,
    Advisory,
    Audit,
    SLA,
    Freelance,
    Data,
    Legal,
    Custom
}

// ─────────────────────────────────────────────────────────────────────────────
// Voting (§10)
// ─────────────────────────────────────────────────────────────────────────────

/// @dev Mechanism selected at dispute time by case nature (§10).
///      Approval = factual (Popper/Success clause). Delphi = grey-zone 2-round.
enum VoteRegime {
    Approval,
    Delphi
}

/// @dev Configuration tier chosen at signature (§10 three levels).
enum VotingMode {
    Standard,  // preset, comparable jurisprudence (90% of contracts)
    Advanced,  // pre-audited presets
    Custom     // expert free mode, marked non-comparable
}

/// @dev Majority-Judgment grade (§10: TF·F·A·D·I).
///      ORDER IS LOAD-BEARING: best→worst. Median over uint(Mention) gives the
///      Majority-Judgment outcome. Do NOT reorder without updating tally logic.
enum Mention {
    TF, // très favorable (best)
    F,  // favorable
    A,  // assez
    D,  // défavorable
    I   // insuffisant (worst)
}

// ─────────────────────────────────────────────────────────────────────────────
// Arbiters (§7, §14)
// ─────────────────────────────────────────────────────────────────────────────

/// @dev Defense (pleads, no final vote) vs Neutral (deliberates, votes). §7.
enum ArbiterRole {
    Defense,
    Neutral
}

enum ArbiterStatus {
    Available,
    Engaged,
    Slashed
}

/// @dev Identity / KYC class (§4 human|hybrid|agent) + Protocol for
///      sub-protocol arbiters like Kleros (§13, §15).
enum IdentityKind {
    Human,
    Hybrid,
    Agent,
    Protocol
}

// ─────────────────────────────────────────────────────────────────────────────
// Value types passed between modules
// ─────────────────────────────────────────────────────────────────────────────

/// @dev A settlement option (§10). Outcomes are strictly ordered O_min→O_max.
///      Basis points (1e4 = 100%). Invariant enforced at registry write time:
///      refundClientBps + payProviderBps <= 10_000.
struct Outcome {
    uint16 refundClientBps;     // % of escrow returned to client
    uint16 payProviderBps;      // % of escrow paid to provider
    uint16 providerPenaltyBps;  // reputation/stake penalty on provider
}

/// @dev Panel composition for a mission (§7). Defense slots are unilateral;
///      neutrals come from intersection + reputation-weighted random draw.
struct Panel {
    uint8 size;               // 3 / 5 / 7 (or custom), chosen at signature
    address defenseClient;    // slot 1 — client's defense arbiter
    address defenseProvider;  // slot 2 — provider's defense arbiter
    address[] neutrals;       // slot 3 (intersection) + remaining (random draw)
}
