// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {IMetricOmmExtensions} from "@metric-core/interfaces/extensions/IMetricOmmExtensions.sol";
import {PoolStateLibrary} from "@metric-core/libraries/PoolStateLibrary.sol";
import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {IBinShareCapExtension} from "../interfaces/extensions/IBinShareCapExtension.sol";
import {BaseMetricExtension} from "./base/BaseMetricExtension.sol";

/// @title BinShareCapExtension
/// @notice Lets the pool admin cap the maximal amount of shares in each bin, with a pool-wide default and per-bin
///         overrides, and let chosen position owners exceed the caps. Caps apply immediately, by design, and the
///         initial ones can be set at pool creation so the pool never runs uncapped.
/// @dev Checked in `afterAddLiquidity` against each touched bin's final total shares; reverts `BinShareCapExceeded`.
///      A bin's own cap wins over the default; unset means no cap. Owners allowed to exceed caps skip the check, but
///      their shares still count toward bin totals. Setters are pool-admin only.
///      Caps are stored as `cap + 1` (unchecked), so empty storage means unset and `type(uint256).max` wraps to unset.
contract BinShareCapExtension is BaseMetricExtension, IBinShareCapExtension {
  mapping(address pool => uint256) internal _defaultMaxBinSharesPlusOne;
  mapping(address pool => mapping(int16 binIdx => uint256)) internal _maxBinSharesPlusOne;
  mapping(address pool => mapping(address owner => bool)) public canExceedCap;

  constructor(address factory_) BaseMetricExtension(factory_) {}

  /// @notice Called once by the factory at pool creation, before the pool admin exists. Empty `data` sets nothing;
  ///         otherwise `data` = `abi.encode(uint256 defaultMaxShares, int16[] binIdxs, uint256[] binMaxShares,
  ///         address[] ownersAllowedToExceed)`, applied as the setters would, so `type(uint256).max` means no cap.
  function initialize(address pool_, bytes calldata data) external override onlyFactory returns (bytes4) {
    if (data.length != 0) {
      (uint256 defaultMaxShares, int16[] memory binIdxs, uint256[] memory binMaxShares, address[] memory exempt) =
        abi.decode(data, (uint256, int16[], uint256[], address[]));
      if (binIdxs.length != binMaxShares.length) revert InitialBinCapsLengthMismatch();
      _writeDefaultMaxBinShares(pool_, defaultMaxShares);
      for (uint256 i = 0; i < binIdxs.length; i++) {
        _writeMaxBinShares(pool_, binIdxs[i], binMaxShares[i]);
      }
      for (uint256 i = 0; i < exempt.length; i++) {
        _writeCanExceedCap(pool_, exempt[i], true);
      }
    }
    return IMetricOmmExtensions.initialize.selector;
  }

  function setDefaultMaxBinShares(address pool_, uint256 maxShares) external onlyPoolAdmin(pool_) {
    _writeDefaultMaxBinShares(pool_, maxShares);
  }

  function setMaxBinShares(address pool_, int16 binIdx, uint256 maxShares) external onlyPoolAdmin(pool_) {
    _writeMaxBinShares(pool_, binIdx, maxShares);
  }

  function setCanExceedCap(address pool_, address owner, bool allowed) external onlyPoolAdmin(pool_) {
    _writeCanExceedCap(pool_, owner, allowed);
  }

  function defaultMaxBinShares(address pool_) public view returns (uint256) {
    unchecked {
      return _defaultMaxBinSharesPlusOne[pool_] - 1;
    }
  }

  function maxBinShares(address pool_, int16 binIdx) public view returns (uint256) {
    return _maxShares(_maxBinSharesPlusOne[pool_][binIdx], _defaultMaxBinSharesPlusOne[pool_]);
  }

  function binCapacities(address pool_, int16[] calldata binIdxs)
    external
    view
    returns (uint256[] memory caps, uint256[] memory room)
  {
    uint256 length = binIdxs.length;
    bytes32[] memory binTotalShares = PoolStateLibrary._multipleBinTotalShares(pool_, binIdxs);
    uint256 defaultMaxSharesPlusOne = _defaultMaxBinSharesPlusOne[pool_];
    caps = new uint256[](length);
    room = new uint256[](length);
    for (uint256 i = 0; i < length; i++) {
      uint256 maxShares = _maxShares(_maxBinSharesPlusOne[pool_][binIdxs[i]], defaultMaxSharesPlusOne);
      uint256 totalShares = PoolStateLibrary._decodeBinTotalShares(binTotalShares[i]);
      caps[i] = maxShares;
      room[i] = totalShares < maxShares ? maxShares - totalShares : 0;
    }
  }

  function afterAddLiquidity(
    address,
    address owner,
    uint80,
    LiquidityDelta calldata deltas,
    uint256,
    uint256,
    bytes calldata
  ) external view override returns (bytes4) {
    // onlyPool omitted: state is keyed by msg.sender, so a non-pool caller cannot affect another pool.
    if (canExceedCap[msg.sender][owner]) return IMetricOmmExtensions.afterAddLiquidity.selector;

    uint256 length = deltas.binIdxs.length;
    int16[] memory binIdxs = new int16[](length);
    for (uint256 i = 0; i < length; i++) {
      // Safe: the pool reverts `InvalidBinIndex` outside its bin range, which the factory keeps within int16.
      // forge-lint: disable-next-line(unsafe-typecast)
      binIdxs[i] = int16(deltas.binIdxs[i]);
    }
    bytes32[] memory binTotalShares = PoolStateLibrary._multipleBinTotalShares(msg.sender, binIdxs);
    uint256 defaultMaxSharesPlusOne = _defaultMaxBinSharesPlusOne[msg.sender];

    for (uint256 i = 0; i < length; i++) {
      if (deltas.shares[i] == 0) continue;
      uint256 maxShares = _maxShares(_maxBinSharesPlusOne[msg.sender][binIdxs[i]], defaultMaxSharesPlusOne);
      uint256 totalShares = PoolStateLibrary._decodeBinTotalShares(binTotalShares[i]);
      if (totalShares > maxShares) revert BinShareCapExceeded(binIdxs[i], totalShares, maxShares);
    }
    return IMetricOmmExtensions.afterAddLiquidity.selector;
  }

  function _writeDefaultMaxBinShares(address pool_, uint256 maxShares) internal {
    unchecked {
      _defaultMaxBinSharesPlusOne[pool_] = maxShares + 1;
    }
    emit DefaultMaxBinSharesSet(pool_, maxShares);
  }

  function _writeMaxBinShares(address pool_, int16 binIdx, uint256 maxShares) internal {
    unchecked {
      _maxBinSharesPlusOne[pool_][binIdx] = maxShares + 1;
    }
    emit MaxBinSharesSet(pool_, binIdx, maxShares);
  }

  function _writeCanExceedCap(address pool_, address owner, bool allowed) internal {
    canExceedCap[pool_][owner] = allowed;
    emit CanExceedCapSet(pool_, owner, allowed);
  }

  function _maxShares(uint256 maxSharesPlusOne, uint256 defaultMaxSharesPlusOne) internal pure returns (uint256) {
    unchecked {
      return (maxSharesPlusOne != 0 ? maxSharesPlusOne : defaultMaxSharesPlusOne) - 1;
    }
  }
}
