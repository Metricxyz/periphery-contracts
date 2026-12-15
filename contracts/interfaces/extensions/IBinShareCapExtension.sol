// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

/// @title IBinShareCapExtension
/// @notice Per-pool cap on total shares per bin, enforced after `addLiquidity`.
interface IBinShareCapExtension {
  event DefaultMaxBinSharesSet(address indexed pool, uint256 maxShares);
  event MaxBinSharesSet(address indexed pool, int16 indexed binIdx, uint256 maxShares);
  event CanExceedCapSet(address indexed pool, address indexed owner, bool allowed);

  error BinShareCapExceeded(int16 binIdx, uint256 totalShares, uint256 maxShares);
  /// @notice The initial per-bin caps passed to `initialize` give a different number of bins and caps.
  error InitialBinCapsLengthMismatch();

  /// @notice Pool admin only. Cap for bins without their own cap; `type(uint256).max` means no cap.
  function setDefaultMaxBinShares(address pool, uint256 maxShares) external;

  /// @notice Pool admin only. Overrides the default for `binIdx`; `type(uint256).max` clears the override.
  ///         To leave a bin uncapped despite the default, pass `type(uint256).max - 1`.
  function setMaxBinShares(address pool, int16 binIdx, uint256 maxShares) external;

  /// @notice Pool admin only. Adds by an allowed position `owner` skip the cap check but still count toward bin totals.
  function setCanExceedCap(address pool, address owner, bool allowed) external;

  function canExceedCap(address pool, address owner) external view returns (bool);

  /// @return The pool default cap (`type(uint256).max` = no cap).
  function defaultMaxBinShares(address pool) external view returns (uint256);

  /// @return The cap applied to `binIdx`: its override if set, else the pool default (`type(uint256).max` = no cap).
  function maxBinShares(address pool, int16 binIdx) external view returns (uint256);

  /// @notice The cap of each bin in `binIdxs` and the shares an add can still put there.
  /// @return caps The cap applied to each bin, as `maxBinShares` returns it.
  /// @return room `cap - totalShares` for each bin, zero when the bin is at or above its cap. Owners allowed by
  ///         `canExceedCap` are not limited by it.
  function binCapacities(address pool, int16[] calldata binIdxs)
    external
    view
    returns (uint256[] memory caps, uint256[] memory room);
}
