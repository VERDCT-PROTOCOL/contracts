// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";

interface IVRFCallback {
    function rawFulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) external;
}

/// @dev Minimal VRF v2.5 coordinator stand-in for tests: hands out sequential requestIds,
///      records the requesting consumer, and lets the test trigger the callback with a
///      chosen word. No subscription/payment bookkeeping — just the request→fulfill seam
///      DisputeEngine depends on. rawFulfillRandomWords enforces msg.sender == this mock,
///      which holds because the mock makes the call.
contract MockVRFCoordinator {
    uint256 public nextRequestId = 1;
    mapping(uint256 => address) public consumerOf;

    function requestRandomWords(VRFV2PlusClient.RandomWordsRequest calldata)
        external
        returns (uint256 requestId)
    {
        requestId = nextRequestId++;
        consumerOf[requestId] = msg.sender;
    }

    /// @notice Test trigger: deliver `word` as the single random word for `requestId`.
    function fulfill(uint256 requestId, uint256 word) public {
        uint256[] memory words = new uint256[](1);
        words[0] = word;
        IVRFCallback(consumerOf[requestId]).rawFulfillRandomWords(requestId, words);
    }

    /// @notice Convenience: fulfill the most recently issued request.
    function fulfillLatest(uint256 word) external {
        fulfill(nextRequestId - 1, word);
    }
}
