// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ArbiterRegistry} from "../src/ArbiterRegistry.sol";
import {IdentityKind, ArbiterStatus} from "../src/Types.sol";

contract ArbiterRegistryTest is Test {
    ArbiterRegistry reg;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    bytes32 constant LEGAL = keccak256("legal");
    bytes32 constant AUDIT = keccak256("software-audit");

    function setUp() public {
        reg = new ArbiterRegistry();
    }

    function _domains(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory d) {
        d = new bytes32[](2);
        d[0] = a;
        d[1] = b;
    }

    function _domains1(bytes32 a) internal pure returns (bytes32[] memory d) {
        d = new bytes32[](1);
        d[0] = a;
    }

    function test_register_setsRecordAndDomains() public {
        vm.prank(alice);
        reg.register(IdentityKind.Human, _domains(LEGAL, AUDIT));

        (IdentityKind kind, ArbiterStatus status, bool registered) = reg.arbiters(alice);
        assertEq(uint8(kind), uint8(IdentityKind.Human));
        assertEq(uint8(status), uint8(ArbiterStatus.Available));
        assertTrue(registered);
        assertTrue(reg.isRegistered(alice));

        assertTrue(reg.servesDomain(alice, LEGAL));
        assertTrue(reg.servesDomain(alice, AUDIT));
        assertEq(reg.reputation(alice, LEGAL), reg.BASE_REPUTATION());
        assertEq(reg.reputation(alice, AUDIT), reg.BASE_REPUTATION());
    }

    function test_register_agentKind() public {
        vm.prank(bob);
        reg.register(IdentityKind.Agent, _domains1(AUDIT));
        (IdentityKind kind,,) = reg.arbiters(bob);
        assertEq(uint8(kind), uint8(IdentityKind.Agent));
    }

    function test_unregistered_defaults() public view {
        assertFalse(reg.isRegistered(alice));
        assertFalse(reg.servesDomain(alice, LEGAL));
        assertEq(reg.reputation(alice, LEGAL), 0); // no baseline until registered
    }

    // ── Guards ────────────────────────────────────────────────────────────────
    function test_cannotRegisterTwice() public {
        vm.startPrank(alice);
        reg.register(IdentityKind.Human, _domains1(LEGAL));
        vm.expectRevert(ArbiterRegistry.AlreadyRegistered.selector);
        reg.register(IdentityKind.Hybrid, _domains1(AUDIT)); // would reset status/rep — blocked
        vm.stopPrank();
    }

    function test_cannotRegisterWithNoDomains() public {
        vm.prank(alice);
        vm.expectRevert(ArbiterRegistry.NoDomains.selector);
        reg.register(IdentityKind.Human, new bytes32[](0));
    }

    function test_distinctArbitersIndependent() public {
        vm.prank(alice);
        reg.register(IdentityKind.Human, _domains1(LEGAL));
        vm.prank(bob);
        reg.register(IdentityKind.Agent, _domains1(AUDIT));

        assertTrue(reg.servesDomain(alice, LEGAL));
        assertFalse(reg.servesDomain(alice, AUDIT));
        assertTrue(reg.servesDomain(bob, AUDIT));
        assertFalse(reg.servesDomain(bob, LEGAL));
    }
}
