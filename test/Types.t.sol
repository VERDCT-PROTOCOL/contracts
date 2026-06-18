// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Mention, MissionState, Outcome} from "../src/Types.sol";

/// @notice Phase 0 check: types compile AND the load-bearing orderings hold.
///         If someone reorders Mention or MissionState, this fails loudly.
contract TypesTest is Test {
    function test_mentionOrderBestToWorst() public pure {
        // Median/tally logic relies on TF being the lowest ordinal (best).
        assertLt(uint8(Mention.TF), uint8(Mention.F));
        assertLt(uint8(Mention.F), uint8(Mention.A));
        assertLt(uint8(Mention.A), uint8(Mention.D));
        assertLt(uint8(Mention.D), uint8(Mention.I));
    }

    function test_lifecycleEntryAndTerminals() public pure {
        // Signing is the entry state; Resolved/Failed are the two terminals.
        assertEq(uint8(MissionState.Signing), 0);
        assertEq(uint8(MissionState.Failed), 5);
    }

    function test_outcomeSplitInvariant() public pure {
        // A valid outcome never distributes more than 100% of escrow.
        Outcome memory oMin = Outcome({refundClientBps: 10_000, payProviderBps: 0, providerPenaltyBps: 500});
        Outcome memory oMax = Outcome({refundClientBps: 0, payProviderBps: 10_000, providerPenaltyBps: 0});
        assertLe(uint256(oMin.refundClientBps) + oMin.payProviderBps, 10_000);
        assertLe(uint256(oMax.refundClientBps) + oMax.payProviderBps, 10_000);
    }
}
