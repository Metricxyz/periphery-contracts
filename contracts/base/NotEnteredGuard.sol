// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @title NotEnteredGuard
/// @notice Guard for dispatchers (`multicall`, `sequence`) that delegate to `nonReentrant` entry points.
abstract contract NotEnteredGuard is ReentrancyGuardTransient {
  /// @dev Dispatchers leave locking to each delegated operation.
  modifier whenNotEntered() {
    if (_reentrancyGuardEntered()) revert ReentrancyGuardReentrantCall();
    _;
  }
}
