# verdct-contracts

On-chain core of the VERDCT Protocol — decentralized contract-law infrastructure
on Arbitrum One. **This repo is the product**; the app, CLI and subgraph are
clients of it (see project spec §17).

## Architecture philosophy: modular

One contract per concern, communicating through interfaces — never a god-contract.
Tight coupling makes audits and UUPS upgrades dangerous.

| Module (planned) | Owns |
|---|---|
| `ContractRegistry` | Mission creation + lifecycle state, `Mission` struct |
| `EscrowVault` | escrow funds, milestone release, simultaneous unlock |
| `ArbiterRegistry` | certification, reputation, stake, `Arbiter` struct, panel draw |
| `DisputeEngine` | mediation → panel → voting (Approval / Delphi), abstention auction |
| `JurisprudenceIndex` | verdict hashes + reasoning refs |
| `VRT` + `Vault` | ERC-20, usage emission (halving), closed-treasury redemption |

`src/Types.sol` holds **only cross-module vocabulary** (enums + value-types).
Aggregate structs live in the module that owns them.

## Status

- **Phase 0 — DONE.** Toolchain, pinned compiler (`0.8.28`, cancun), domain
  vocabulary (`Types.sol`), ordering invariants tested. `forge test` green.
- Phase 1 — happy path (registry + escrow). Scenarios 1 & 2 **done**.
  - Phase 1.x — **mutual contract extension** (spec Scenario 5) **done**: bilateral
    propose/co-sign of a new deadline; `Delivered`→`Active` for revisions; no fee,
    no arbiters; extension counter on-chain. The amicable third option beside
    accept/dispute.
- Phase 2 — disputes (engine, voting regimes, auction), confidentiality (Lit/Arweave).
- Phase 3 — clients (subgraph, CLI, app + auto-generated SDK types from ABIs).
- Phase 4 — audit (Slither/Mythril/Echidna), Kleros `IArbitrator`, governance, mainnet.

## Deferred on purpose (ponytail)

- **`verdct-sdk`** → Phase 3, generated from ABIs (`abitype`/`wagmi`), not hand-written.
- **OpenZeppelin + UUPS + per-contract interfaces** → pulled in per module when logic lands.
- **Kleros `IArbitrator`** → use Kleros's own interface at integration, don't author one.

## Blocking decisions before Phase 2 (spec §16) — these change contract code

1. Vault redemption attack: exit delay / fee / circuit breaker? → shapes `redeem()`.
2. VRT legal structure (Howey): Foundation CH vs WY LLC? → gates shipping the token.
3. AI agents as neutral arbiters: allowed? liability? → shapes `ArbiterRegistry` identity.

## Develop

```bash
forge build
forge test
```
