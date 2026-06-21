// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IdentityKind, ArbiterStatus} from "./Types.sol";
import {IArbiterStake} from "./interfaces/IArbiterStake.sol";

/// @title ArbiterRegistry
/// @notice Phase 2 prerequisite (v1): the arbiter registry-of-record. Holds WHO the
///         arbiters are (self-declared identity kind, §4), WHAT sectors they serve,
///         their per-domain reputation, and their status. Deliberately a pure record
///         model — the Phase 2.x panel is what *consumes* it (reputation-weighted
///         draw) and *mutates* it (engage/slash, reputation updates from verdicts).
/// @dev    Standalone module — imports only the shared Types enums. No funds, no
///         external calls, so no reentrancy surface. Storage is append-only (UUPS
///         retrofit at Phase 4): the panel's `updater` wiring + reputation/status
///         setters get appended when that consumer exists, so their signatures are
///         shaped by real use rather than guessed now.
contract ArbiterRegistry {
    /// @notice Starting reputation per served domain. The weighted draw uses this as
    ///         the baseline weight; verdict-driven adjustments come via the updater.
    uint32 public constant BASE_REPUTATION = 1000;

    struct Arbiter {
        IdentityKind kind; // self-declared (§4 KYC is an off-chain signal, not gated here)
        ArbiterStatus status;
        bool registered;
    }

    /// @notice Deployer — may wire the updater exactly once.
    address public immutable deployer;
    /// @notice Authorized mutator of status/reputation and the panel-draw caller
    ///         (the DisputeEngine). Set once, post-deploy. Shaped by the panel as the
    ///         live consumer (handoff: deferred until a real consumer existed).
    address public updater;
    /// @notice Optional stake gate (Phase 2.x slice 6). When set, register + draw require
    ///         the arbiter to hold ≥ MIN_STAKE. Unset ⇒ no gate (backwards-compatible).
    IArbiterStake public stakeModule;

    /// @notice Identity record per arbiter address.
    mapping(address => Arbiter) public arbiters;
    /// @notice Enumerable roster — needed so the weighted draw can iterate candidates
    ///         (mappings aren't iterable). Append-only; an arbiter never leaves.
    address[] public arbiterList;
    /// @notice Sector specialisation flags. Domains are free-form bytes32 tags
    ///         (off-chain owns the label→tag vocabulary) — no on-chain taxonomy to maintain.
    mapping(address => mapping(bytes32 => bool)) public servesDomain;
    /// @notice Per-domain reputation. Asymmetric by sector (§9).
    mapping(address => mapping(bytes32 => uint32)) public reputation;

    error AlreadyRegistered();
    error NotRegistered();
    error NoDomains();
    error NotDeployer();
    error NotUpdater();
    error UpdaterAlreadySet();
    error ZeroUpdater();
    error InsufficientArbiters();
    error InsufficientStake();
    error StakeModuleAlreadySet();

    event ArbiterRegistered(address indexed arbiter, IdentityKind kind);
    event DomainServed(address indexed arbiter, bytes32 indexed domain);
    event UpdaterSet(address indexed updater);
    event StatusChanged(address indexed arbiter, ArbiterStatus status);
    event ReputationSet(address indexed arbiter, bytes32 indexed domain, uint32 reputation);
    event PanelDrawn(bytes32 indexed domain, address[] neutrals);
    event StakeModuleSet(address indexed stakeModule);

    modifier onlyUpdater() {
        if (msg.sender != updater) revert NotUpdater();
        _;
    }

    constructor() {
        deployer = msg.sender;
    }

    /// @notice Wire the updater (DisputeEngine) once, by the deployer.
    function setUpdater(address updater_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (updater != address(0)) revert UpdaterAlreadySet();
        if (updater_ == address(0)) revert ZeroUpdater();
        updater = updater_;
        emit UpdaterSet(updater_);
    }

    /// @notice Wire the stake module once, by the deployer. Optional: leaving it unset
    ///         keeps the registry stake-agnostic (prior behavior).
    function setStakeModule(address stakeModule_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(stakeModule) != address(0)) revert StakeModuleAlreadySet();
        if (stakeModule_ == address(0)) revert ZeroUpdater();
        stakeModule = IArbiterStake(stakeModule_);
        emit StakeModuleSet(stakeModule_);
    }

    /// @notice Self-register as an arbiter with ≥1 sector specialisation. One-shot:
    ///         re-registration is blocked so a (future) Engaged/Slashed arbiter can't
    ///         reset their own status or reputation by re-registering.
    /// @param kind    Self-declared identity class (human / hybrid / agent / protocol).
    /// @param domains Sector tags this arbiter serves. Duplicates are harmless (idempotent).
    function register(IdentityKind kind, bytes32[] calldata domains) external {
        if (arbiters[msg.sender].registered) revert AlreadyRegistered();
        if (domains.length == 0) revert NoDomains();
        if (address(stakeModule) != address(0) && stakeModule.stakeOf(msg.sender) < stakeModule.MIN_STAKE()) {
            revert InsufficientStake();
        }

        arbiters[msg.sender] = Arbiter({kind: kind, status: ArbiterStatus.Available, registered: true});
        arbiterList.push(msg.sender);
        for (uint256 i = 0; i < domains.length; i++) {
            servesDomain[msg.sender][domains[i]] = true;
            reputation[msg.sender][domains[i]] = BASE_REPUTATION;
            emit DomainServed(msg.sender, domains[i]);
        }
        emit ArbiterRegistered(msg.sender, kind);
    }

    /// @notice True once `register` has succeeded for this address. Convenience seam
    ///         for the panel's defense-slot validation (avoids decoding the struct).
    function isRegistered(address arbiter) external view returns (bool) {
        return arbiters[arbiter].registered;
    }

    /// @notice Number of registered arbiters (roster length).
    function arbiterCount() external view returns (uint256) {
        return arbiterList.length;
    }

    // ── Updater seam (consumed by the DisputeEngine panel) ───────────────────────

    /// @notice Force an arbiter's status. Used to Engage defense arbiters at panel
    ///         formation and to release/Slash them afterwards. Updater-gated.
    function setStatus(address arbiter, ArbiterStatus status) external onlyUpdater {
        if (!arbiters[arbiter].registered) revert NotRegistered();
        arbiters[arbiter].status = status;
        emit StatusChanged(arbiter, status);
    }

    /// @notice Set an arbiter's per-domain reputation. The engine reads the current
    ///         value (public mapping) and writes the adjusted one — verdict rewards
    ///         and abstention penalties (§9). Updater-gated.
    function setReputation(address arbiter, bytes32 domain, uint32 newReputation) external onlyUpdater {
        if (!arbiters[arbiter].registered) revert NotRegistered();
        reputation[arbiter][domain] = newReputation;
        emit ReputationSet(arbiter, domain, newReputation);
    }

    /// @notice Reputation-weighted random draw of `count` neutral arbiters serving
    ///         `domain`, excluding `excludes` (the two parties + both defense slots).
    ///         Drawn arbiters are flipped to Engaged in the same call (selection ==
    ///         engagement). Updater-gated because it mutates status.
    /// @param  domain   sector tag the mission is filed under (from DisputeConfig).
    /// @param  count    neutrals to draw (panelSize - 2 defense).
    /// @param  rand     entropy word. CR-1: this is now the Chainlink VRF fulfillment
    ///                  word supplied by the engine — NOT a caller/keeper seed. The
    ///                  engine is the sole `updater`, so no external actor can grind it.
    /// @param  excludes addresses barred from the draw.
    /// @dev    ponytail: O(count·n) over the roster. Entropy is VRF (unpredictable +
    ///         unbiasable); block.prevrandao/timestamp are deliberately NOT mixed in
    ///         (mixing them would re-introduce a proposer-biasable component). Weighting
    ///         is by raw reputation (equal at BASE).
    function drawPanel(bytes32 domain, uint256 count, uint256 rand, address[] calldata excludes)
        external
        onlyUpdater
        returns (address[] memory chosen)
    {
        (address[] memory pool, uint256[] memory weights, uint256 m) = _candidates(domain, excludes);
        if (m < count) revert InsufficientArbiters();

        chosen = new address[](count);
        for (uint256 k; k < count; k++) {
            uint256 idx = _pickIndex(weights, m, rand, domain, k);
            address pick = pool[idx];
            chosen[k] = pick;
            arbiters[pick].status = ArbiterStatus.Engaged;
            // remove idx by swapping the live tail in (sampling without replacement)
            m--;
            pool[idx] = pool[m];
            weights[idx] = weights[m];
        }
        emit PanelDrawn(domain, chosen);
    }

    /// @dev Build the candidate pool: registered+Available arbiters serving `domain`
    ///      and not excluded, with their per-domain reputation as weight (floored at 1
    ///      so a rep-0 arbiter stays drawable and never zeroes the total).
    function _candidates(bytes32 domain, address[] calldata excludes)
        private
        view
        returns (address[] memory pool, uint256[] memory weights, uint256 m)
    {
        uint256 n = arbiterList.length;
        pool = new address[](n);
        weights = new uint256[](n);
        for (uint256 i; i < n; i++) {
            address a = arbiterList[i];
            if (arbiters[a].status != ArbiterStatus.Available) continue;
            if (!servesDomain[a][domain]) continue;
            if (_excluded(a, excludes)) continue;
            if (address(stakeModule) != address(0) && stakeModule.stakeOf(a) < stakeModule.MIN_STAKE()) continue;
            uint256 rep = reputation[a][domain];
            pool[m] = a;
            weights[m] = rep == 0 ? 1 : rep;
            m++;
        }
    }

    /// @dev Reputation-weighted index into the live prefix [0, m) of `weights`. Entropy
    ///      is the VRF word expanded per-draw via keccak(rand, domain, k) — no block data.
    function _pickIndex(uint256[] memory weights, uint256 m, uint256 rand, bytes32 domain, uint256 k)
        private
        pure
        returns (uint256)
    {
        uint256 total;
        for (uint256 j; j < m; j++) total += weights[j];
        uint256 r = uint256(keccak256(abi.encode(rand, domain, k))) % total;
        uint256 acc;
        for (uint256 j; j < m; j++) {
            acc += weights[j];
            if (r < acc) return j;
        }
        return m - 1; // unreachable (r < total), keeps the compiler happy
    }

    function _excluded(address a, address[] calldata excludes) private pure returns (bool) {
        for (uint256 i; i < excludes.length; i++) {
            if (excludes[i] == a) return true;
        }
        return false;
    }
}
