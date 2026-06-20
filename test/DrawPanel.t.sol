// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ArbiterRegistry} from "../src/ArbiterRegistry.sol";
import {IdentityKind, ArbiterStatus} from "../src/Types.sol";

/// @notice Slice 2 — ArbiterRegistry.drawPanel: weighting, exclusions, domain filter,
///         engagement, and insufficient-arbiters revert. This test contract IS the
///         updater, so it can call the gated draw directly.
contract DrawPanelTest is Test {
    ArbiterRegistry reg;

    bytes32 constant LEGAL = keccak256("legal");
    bytes32 constant AUDIT = keccak256("audit");

    function setUp() public {
        reg = new ArbiterRegistry();
        reg.setUpdater(address(this));
    }

    function _reg(string memory name, bytes32 domain) internal returns (address a) {
        a = makeAddr(name);
        vm.prank(a);
        bytes32[] memory d = new bytes32[](1);
        d[0] = domain;
        reg.register(IdentityKind.Human, d);
    }

    function _noExcludes() internal pure returns (address[] memory) {
        return new address[](0);
    }

    function test_draw_countAndEngagement() public {
        _reg("a", LEGAL);
        _reg("b", LEGAL);
        _reg("c", LEGAL);
        address[] memory chosen = reg.drawPanel(LEGAL, 3, 123, _noExcludes());
        assertEq(chosen.length, 3);
        for (uint256 i; i < 3; i++) {
            (, ArbiterStatus s,) = reg.arbiters(chosen[i]);
            assertEq(uint8(s), uint8(ArbiterStatus.Engaged));
        }
    }

    function test_draw_domainFilter() public {
        address legalA = _reg("la", LEGAL);
        address legalB = _reg("lb", LEGAL);
        _reg("aud", AUDIT); // wrong domain — must never be picked
        address[] memory chosen = reg.drawPanel(LEGAL, 2, 7, _noExcludes());
        // only the two LEGAL arbiters are eligible
        assertTrue(
            (chosen[0] == legalA || chosen[0] == legalB) && (chosen[1] == legalA || chosen[1] == legalB)
        );
        assertTrue(chosen[0] != chosen[1]); // no replacement
    }

    function test_draw_excludesParties() public {
        address keep = _reg("keep", LEGAL);
        address ex1 = _reg("ex1", LEGAL);
        address ex2 = _reg("ex2", LEGAL);
        address[] memory ex = new address[](2);
        ex[0] = ex1;
        ex[1] = ex2;
        address[] memory chosen = reg.drawPanel(LEGAL, 1, 99, ex);
        assertEq(chosen[0], keep); // only non-excluded candidate
    }

    function test_draw_insufficientReverts() public {
        _reg("a", LEGAL);
        vm.expectRevert(ArbiterRegistry.InsufficientArbiters.selector);
        reg.drawPanel(LEGAL, 2, 1, _noExcludes()); // only 1 candidate, need 2
    }

    function test_draw_skipsEngaged() public {
        address a = _reg("a", LEGAL);
        _reg("b", LEGAL);
        // engage `a` out of the pool
        reg.setStatus(a, ArbiterStatus.Engaged);
        address[] memory chosen = reg.drawPanel(LEGAL, 1, 5, _noExcludes());
        assertTrue(chosen[0] != a); // engaged arbiter is not a candidate
    }

    function test_draw_onlyUpdater() public {
        _reg("a", LEGAL);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(ArbiterRegistry.NotUpdater.selector);
        reg.drawPanel(LEGAL, 1, 1, _noExcludes());
    }

    function test_setUpdater_onceAndDeployerOnly() public {
        ArbiterRegistry r2 = new ArbiterRegistry();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(ArbiterRegistry.NotDeployer.selector);
        r2.setUpdater(makeAddr("x"));
        r2.setUpdater(makeAddr("u"));
        vm.expectRevert(ArbiterRegistry.UpdaterAlreadySet.selector);
        r2.setUpdater(makeAddr("y"));
    }

    function test_setStatusReputation_gated() public {
        address a = _reg("a", LEGAL);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(ArbiterRegistry.NotUpdater.selector);
        reg.setReputation(a, LEGAL, 500);
        // updater (this) can
        reg.setReputation(a, LEGAL, 500);
        assertEq(reg.reputation(a, LEGAL), 500);
    }

    /// @dev Weighting bias: a heavily-weighted arbiter wins the lion's share of draws
    ///      across many seeds. Statistical, not exact — guards against an unweighted draw.
    function test_draw_reputationWeightingBias() public {
        address heavy = _reg("heavy", LEGAL);
        address light = _reg("light", LEGAL);
        reg.setReputation(heavy, LEGAL, 9000);
        reg.setReputation(light, LEGAL, 1000);

        uint256 heavyWins;
        address[] memory none = _noExcludes();
        for (uint256 i; i < 50; i++) {
            // fresh registry each iter so both start Available
            ArbiterRegistry r = new ArbiterRegistry();
            r.setUpdater(address(this));
            vm.prank(heavy);
            bytes32[] memory d = new bytes32[](1);
            d[0] = LEGAL;
            r.register(IdentityKind.Human, d);
            vm.prank(light);
            r.register(IdentityKind.Human, d);
            r.setReputation(heavy, LEGAL, 9000);
            r.setReputation(light, LEGAL, 1000);
            vm.prevrandao(bytes32(i + 1));
            if (r.drawPanel(LEGAL, 1, i * 31 + 1, none)[0] == heavy) heavyWins++;
        }
        assertGt(heavyWins, 35); // ~90% expected; loose lower bound
    }
}
