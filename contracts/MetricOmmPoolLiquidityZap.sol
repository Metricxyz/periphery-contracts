// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IMetricOmmPool, PoolImmutables} from "@metric-core/interfaces/IMetricOmmPool/IMetricOmmPool.sol";
import {IMetricOmmPoolActions} from "@metric-core/interfaces/IMetricOmmPool/IMetricOmmPoolActions.sol";
import {
  IMetricOmmModifyLiquidityCallback
} from "@metric-core/interfaces/callbacks/IMetricOmmModifyLiquidityCallback.sol";
import {IMetricOmmSwapCallback} from "@metric-core/interfaces/callbacks/IMetricOmmSwapCallback.sol";
import {IMetricOmmPoolFactory} from "@metric-core/interfaces/IMetricOmmPoolFactory/IMetricOmmPoolFactory.sol";
import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {PoolStateLibrary} from "@metric-core/libraries/PoolStateLibrary.sol";
import {NotEnteredGuard} from "./base/NotEnteredGuard.sol";
import {PeripheryPayments} from "./base/PeripheryPayments.sol";
import {SelfPermit} from "./base/SelfPermit.sol";
import {IMetricOmmPoolLiquidityAdder} from "./interfaces/IMetricOmmPoolLiquidityAdder.sol";
import {IMetricOmmPoolLiquidityZap} from "./interfaces/IMetricOmmPoolLiquidityZap.sol";
import {IMulticall} from "./interfaces/IMulticall.sol";
import {ZapMath} from "./libraries/ZapMath.sol";

/// @title MetricOmmPoolLiquidityZap
/// @notice Deposits both caller amounts, given in any ratio, into a pool in the requested shape: the excess token is
///         swapped in the same pool and only rounding dust is returned.
/// @dev Layout follows metric-core conventions: constants/state, constructor, external mutators, then internal helpers.
/// @dev Bin compositions are read through `extsload` and mirror `LiquidityLib`; the pool computes the real amounts and
///      the callbacks refuse anything above the tracked balances, so a mismatch can only revert.
contract MetricOmmPoolLiquidityZap is IMetricOmmPoolLiquidityZap, PeripheryPayments, SelfPermit, NotEnteredGuard {
  using SafeERC20 for IERC20;

  // ============ Types ============

  /// @dev Pool immutables the zap uses.
  struct PoolInfo {
    address token0;
    address token1;
    uint256 scale0;
    uint256 scale1;
    uint256 initial0PerShareE18;
    uint256 initial1PerShareE18;
    uint256 minimalShares;
    int256 lowestBin;
    int256 highestBin;
  }

  /// @dev Deposit planned against one pool state.
  struct Plan {
    int16 curBinIdx;
    uint104 curPosInBin;
    /// @dev Fee-inclusive marginal prices and their midpoint, which values the deposit.
    uint256 sellPriceX64;
    uint256 buyPriceX64;
    uint256 midPriceX64;
    /// @dev Scaled balances the solve may spend.
    uint256 spendable0;
    uint256 spendable1;
    ZapMath.BinComposition[] comps;
    uint256[] need0;
    uint256[] need1;
    uint256 precision;
    ZapMath.GroupNeeds groupNeeds;
    ZapMath.Scales scales;
    uint256[] shares;
    /// @dev Number of shape bins in the lower group.
    uint256 lowerCount;
    uint256 deviationE6;
    /// @dev Number of entries before the first bin whose shares the pool would reject; `n` when all are accepted.
    uint256 firstSmallBin;
  }

  // ============ Constants ============

  uint8 private constant KIND_SWAP = 1;
  uint8 private constant KIND_ADD = 2;

  /// @dev Transient slots: expected pool with the callback kind in bits 160-167, payment caps, pool tokens, and the
  ///      depth of `multicall` frames.
  uint256 private constant T_SLOT_POOL = 0;
  uint256 private constant T_SLOT_MAX0 = 1;
  uint256 private constant T_SLOT_MAX1 = 2;
  uint256 private constant T_SLOT_TOKEN0 = 3;
  uint256 private constant T_SLOT_TOKEN1 = 4;
  uint256 private constant T_SLOT_MULTICALL_DEPTH = 5;
  uint256 private constant KIND_OFFSET = 160;

  /// @dev Weight sum cap. With at most `2^104` scaled tokens per share, requirements stay below `2^244`, so group sums
  ///      and solve products fit in 256 bits. Weights are non-zero, so any single weight above it fails the sum check.
  uint256 private constant MAX_WEIGHT_SUM = 1 << 76;

  /// @dev The first swap is sized along the bins it crosses at the marginal price; the others correct for price movement
  ///      and fees along the way.
  uint256 private constant MAX_SWAPS = 3;
  /// @dev Bins the swap size follows from the current bin; past them the shape is taken as fixed.
  uint256 private constant MAX_PATH_BINS = 64;

  // ============ Immutables ============

  IMetricOmmPoolFactory internal immutable FACTORY;

  // ============ Constructor ============

  constructor(address factory, address weth) PeripheryPayments(weth) {
    if (factory == address(0)) revert InvalidFactory();
    FACTORY = IMetricOmmPoolFactory(factory);
  }

  // ============ External: multicall ============

  /// @inheritdoc IMulticall
  /// @dev Reverts with `ReentrancyGuardReentrantCall` while a zap is in progress; each delegated step takes the guard.
  ///      Inside a multicall, `zapIn` may leave ETH or its refund on the zap for later steps to collect.
  function multicall(bytes[] calldata data) public payable override whenNotEntered returns (bytes[] memory results) {
    _tstore(T_SLOT_MULTICALL_DEPTH, _tload(T_SLOT_MULTICALL_DEPTH) + 1);
    results = new bytes[](data.length);
    for (uint256 i = 0; i < data.length; i++) {
      results[i] = Address.functionDelegateCall(address(this), data[i]);
    }
    _tstore(T_SLOT_MULTICALL_DEPTH, _tload(T_SLOT_MULTICALL_DEPTH) - 1);
  }

  // ============ External: zap ============

  /// @inheritdoc IMetricOmmPoolLiquidityZap
  function zapIn(ZapInParams calldata params)
    external
    payable
    override
    nonReentrant
    returns (ZapInResult memory result)
  {
    // forge-lint: disable-next-line(block-timestamp)
    if (block.timestamp > params.deadline) revert DeadlineExpired(params.deadline);
    if (params.owner == address(0)) revert InvalidPositionOwner();
    bool inMulticall = _tload(T_SLOT_MULTICALL_DEPTH) != 0;
    if (params.refundTo == address(0) || (params.refundTo == address(this) && !inMulticall)) {
      revert InvalidRefundRecipient();
    }
    if (params.amount0In == 0 && params.amount1In == 0) revert ZeroInput();
    _requireFactoryPool(params.pool);
    PoolInfo memory info = _poolInfo(params.pool);
    if (!inMulticall) _requireEthUsed(info, params);
    uint256[] memory weights = _scaledWeights(params.weights, info);
    uint256 balance0 = params.amount0In;
    uint256 balance1 = params.amount1In;

    Plan memory plan = _plan(params.pool, info, params.weights.binIdxs, weights, balance0, balance1);
    _validateBinPosition(plan.curBinIdx, plan.curPosInBin, params.binPositionBounds);

    if (balance0 != 0) pay(info.token0, msg.sender, address(this), balance0);
    if (balance1 != 0) pay(info.token1, msg.sender, address(this), balance1);
    while (
      !_acceptable(plan, params.maxDeviationE6) && result.swapCount < MAX_SWAPS
        && _swapCanHelp(plan, params.maxDeviationE6, weights, info.minimalShares)
    ) {
      (bool zeroForOne, uint256 amountIn) =
        _swapAmount(params.pool, plan, info, params.weights.binIdxs, balance0, balance1);
      if (amountIn == 0) break;
      bool executed;
      (balance0, balance1, executed) = _swap(params, info, zeroForOne, amountIn, balance0, balance1);
      if (!executed) break;
      result.swapCount++;
      // The swap moved the pool's marginal prices: size the next swap and value the deposit at the new ones.
      plan = _plan(params.pool, info, params.weights.binIdxs, weights, balance0, balance1);
      // At the price limit another swap that way cannot progress. After a swap that stopped a rounding step short
      // of it, the next one has next to nothing to fill: one that fills nothing ends the loop (`FinalAmountIsZero`).
      if (zeroForOne ? plan.sellPriceX64 <= params.minSellPriceX64 : plan.buyPriceX64 >= params.maxBuyPriceX64) break;
    }
    if (plan.deviationE6 > params.maxDeviationE6) revert DeviationTooLarge(plan.deviationE6, params.maxDeviationE6);
    if (plan.firstSmallBin != plan.shares.length) {
      uint256 i = plan.firstSmallBin;
      revert SharesBelowMinimum(params.weights.binIdxs[i], plan.shares[i], info.minimalShares);
    }
    result.deviationE6 = plan.deviationE6;
    result.swapDelta0 = _signedDelta(balance0, params.amount0In);
    result.swapDelta1 = _signedDelta(balance1, params.amount1In);

    result.shares = plan.shares;
    (result.amount0Deposited, result.amount1Deposited) = _deposit(params, info, result.shares, balance0, balance1);
    if (result.amount0Deposited < params.minAmount0Deposited || result.amount1Deposited < params.minAmount1Deposited) {
      revert InsufficientDeposit(
        result.amount0Deposited, result.amount1Deposited, params.minAmount0Deposited, params.minAmount1Deposited
      );
    }

    result.refund0 = balance0 - result.amount0Deposited;
    result.refund1 = balance1 - result.amount1Deposited;
    _checkLeftover(weights, result, plan, info);
    if (result.refund0 != 0) IERC20(info.token0).safeTransfer(params.refundTo, result.refund0);
    if (result.refund1 != 0) IERC20(info.token1).safeTransfer(params.refundTo, result.refund1);

    emit ZapIn(
      msg.sender,
      params.pool,
      params.owner,
      params.salt,
      result.swapCount,
      result.swapDelta0,
      result.swapDelta1,
      result.amount0Deposited,
      result.amount1Deposited,
      result.deviationE6
    );
  }

  /// @inheritdoc IMetricOmmPoolLiquidityZap
  function estimateZapSwap(
    address pool,
    LiquidityDelta calldata weights,
    uint256 amount0In,
    uint256 amount1In,
    uint32 maxDeviationE6
  ) external override returns (bool swapNeeded, bool zeroForOne, uint256 amountIn) {
    _requireFactoryPool(pool);
    PoolInfo memory info = _poolInfo(pool);
    uint256[] memory scaled = _scaledWeights(weights, info);

    Plan memory plan = _plan(pool, info, weights.binIdxs, scaled, amount0In, amount1In);
    if (_acceptable(plan, maxDeviationE6) || !_swapCanHelp(plan, maxDeviationE6, scaled, info.minimalShares)) {
      return (false, false, 0);
    }
    (zeroForOne, amountIn) = _swapAmount(pool, plan, info, weights.binIdxs, amount0In, amount1In);
    swapNeeded = amountIn != 0;
  }

  // ============ External: callbacks ============

  /// @inheritdoc IMetricOmmSwapCallback
  /// @dev Pays the positive (input) delta from the zap's balance, up to the planned swap input.
  function metricOmmSwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
    _requireCallback(KIND_SWAP);
    // forge-lint: disable-next-line(unsafe-typecast)
    uint256 due0 = amount0Delta > 0 ? uint256(amount0Delta) : 0;
    // forge-lint: disable-next-line(unsafe-typecast)
    uint256 due1 = amount1Delta > 0 ? uint256(amount1Delta) : 0;
    _payPool(due0, due1);
  }

  /// @inheritdoc IMetricOmmModifyLiquidityCallback
  /// @dev Pays the deposit from the zap's balance, up to the tracked balances.
  function metricOmmModifyLiquidityCallback(uint256 amount0Delta, uint256 amount1Delta, bytes calldata)
    external
    override
  {
    _requireCallback(KIND_ADD);
    _payPool(amount0Delta, amount1Delta);
  }

  // ============ Internal: flow ============

  /// @dev Reads the pool's prices, the current bin and the shape's bins, then solves the deposit for the given native
  ///      balances and measures the deviation of its integer shares.
  function _plan(
    address pool,
    PoolInfo memory info,
    int256[] calldata binIdxs,
    uint256[] memory weights,
    uint256 balance0,
    uint256 balance1
  ) internal returns (Plan memory plan) {
    (plan.sellPriceX64, plan.buyPriceX64, plan.midPriceX64) = _prices(pool);
    (, int16 curBinIdx, uint104 curPosInBin,,,,) = PoolStateLibrary._slot0(pool);
    (plan.curBinIdx, plan.curPosInBin) = (curBinIdx, curPosInBin);
    uint256 n = binIdxs.length;

    int16[] memory bins = new int16[](n);
    for (uint256 i; i < n; i++) {
      // Bounded by `_scaledWeights` to the pool's int16 bin range.
      // forge-lint: disable-next-line(unsafe-typecast)
      bins[i] = int16(binIdxs[i]);
    }
    bytes32[] memory states = PoolStateLibrary._multipleBinStates(pool, bins);
    bytes32[] memory totals = PoolStateLibrary._multipleBinTotalShares(pool, bins);

    plan.comps = new ZapMath.BinComposition[](n);
    for (uint256 i; i < n; i++) {
      (uint104 token0Balance, uint104 token1Balance,,,) = PoolStateLibrary._decodeBinState(states[i]);
      uint256 totalShares = PoolStateLibrary._decodeBinTotalShares(totals[i]);
      plan.comps[i] = ZapMath.binComposition(
        token0Balance,
        token1Balance,
        totalShares,
        bins[i],
        curBinIdx,
        curPosInBin,
        info.initial0PerShareE18,
        info.initial1PerShareE18
      );
      if (bins[i] <= curBinIdx) plan.lowerCount = i + 1;
    }
    // With no bin above the current one, the current bin forms the upper group so the excess still has a second
    // scale.
    if (plan.lowerCount == n && n > 1 && bins[n - 1] == curBinIdx) plan.lowerCount = n - 1;

    (plan.need0, plan.need1, plan.precision) = ZapMath.binNeeds(weights, plan.comps);
    plan.groupNeeds = ZapMath.groupNeeds(plan.need0, plan.need1, plan.lowerCount);
    plan.spendable0 = _spendable(balance0, info.scale0, n);
    plan.spendable1 = _spendable(balance1, info.scale1, n);
    plan.scales = ZapMath.solve(plan.groupNeeds, plan.spendable0, plan.spendable1, plan.precision);
    plan.shares = new uint256[](n);
    plan.firstSmallBin = n;
    for (uint256 i; i < n; i++) {
      plan.shares[i] = ZapMath.sharesFor(plan.scales, weights[i], i < plan.lowerCount);
      if (plan.firstSmallBin == n && (plan.shares[i] == 0 || plan.shares[i] < info.minimalShares)) {
        plan.firstSmallBin = i;
      }
    }
    plan.deviationE6 = ZapMath.deviationE6(
      plan.comps, plan.need0, plan.need1, plan.shares, balance0 * info.scale0, balance1 * info.scale1, plan.midPriceX64
    );
  }

  /// @dev Next swap toward the shape's ratio, in native units of the sold token and capped at its balance.
  function _swapAmount(
    address pool,
    Plan memory plan,
    PoolInfo memory info,
    int256[] calldata binIdxs,
    uint256 balance0,
    uint256 balance1
  ) internal view returns (bool zeroForOne, uint256 amountIn) {
    uint256 scaled0 = balance0 * info.scale0;
    uint256 scaled1 = balance1 * info.scale1;
    bool needed;
    (needed, zeroForOne) = ZapMath.swapDirection(plan.groupNeeds, scaled0, scaled1);
    if (!needed) return (false, 0);
    (uint256[] memory outputBalances, uint256[] memory outputNeeds) = _swapPath(pool, plan, binIdxs, zeroForOne);
    uint256 amountInScaled = ZapMath.swapAmount(
      plan.groupNeeds,
      outputBalances,
      outputNeeds,
      scaled0,
      scaled1,
      zeroForOne ? plan.sellPriceX64 : plan.buyPriceX64,
      zeroForOne
    );
    uint256 balanceIn = zeroForOne ? balance0 : balance1;
    amountIn = amountInScaled / (zeroForOne ? info.scale0 : info.scale1);
    if (amountIn > balanceIn) amountIn = balanceIn;
  }

  /// @dev Bins a swap crosses, from the current bin toward lower bins when selling token0 and toward higher bins
  ///      otherwise, up to the farthest shape bin that way and at most `MAX_PATH_BINS`: the balance of the token the
  ///      swap takes from each, and the shape's requirement in that token.
  function _swapPath(address pool, Plan memory plan, int256[] calldata binIdxs, bool zeroForOne)
    internal
    view
    returns (uint256[] memory outputBalances, uint256[] memory outputNeeds)
  {
    int16[] memory bins = _pathBins(plan.curBinIdx, binIdxs, zeroForOne);
    bytes32[] memory states = PoolStateLibrary._multipleBinStates(pool, bins);
    uint256 length = bins.length;
    outputBalances = new uint256[](length);
    for (uint256 k; k < length; k++) {
      (uint104 token0Balance, uint104 token1Balance,,,) = PoolStateLibrary._decodeBinState(states[k]);
      outputBalances[k] = zeroForOne ? token1Balance : token0Balance;
    }
    outputNeeds = new uint256[](length);
    for (uint256 i; i < binIdxs.length; i++) {
      int256 steps = zeroForOne ? plan.curBinIdx - binIdxs[i] : binIdxs[i] - plan.curBinIdx;
      // forge-lint: disable-next-line(unsafe-typecast)
      if (steps >= 0 && uint256(steps) < length) {
        // forge-lint: disable-next-line(unsafe-typecast)
        outputNeeds[uint256(steps)] = zeroForOne ? plan.need1[i] : plan.need0[i];
      }
    }
  }

  /// @dev Path bins of `_swapPath`, current bin first.
  function _pathBins(int256 current, int256[] calldata binIdxs, bool zeroForOne)
    internal
    pure
    returns (int16[] memory bins)
  {
    int256 farthest = zeroForOne ? binIdxs[0] : binIdxs[binIdxs.length - 1];
    int256 distance = zeroForOne ? current - farthest : farthest - current;
    if (distance < 0) return bins;
    // forge-lint: disable-next-line(unsafe-typecast)
    uint256 length = uint256(distance) < MAX_PATH_BINS ? uint256(distance) + 1 : MAX_PATH_BINS;
    bins = new int16[](length);
    for (uint256 k; k < length; k++) {
      // Between the current bin and a shape bin, so within int16.
      // forge-lint: disable-next-line(unsafe-typecast)
      bins[k] = int16(zeroForOne ? current - int256(k) : current + int256(k));
    }
  }

  /// @dev Exact-input swap in the target pool; returns the updated balances and whether the swap ran. A partial fill
  ///      at the price limit is accepted here and judged by the deviation check that follows. A swap too small to move
  ///      both native amounts (`FinalAmountIsZero`) leaves the balances unchanged.
  function _swap(
    ZapInParams calldata params,
    PoolInfo memory info,
    bool zeroForOne,
    uint256 amountIn,
    uint256 balance0,
    uint256 balance1
  ) internal returns (uint256, uint256, bool executed) {
    if (amountIn > uint256(uint128(type(int128).max))) revert AmountTooLarge();
    _setContext(params.pool, KIND_SWAP, zeroForOne ? amountIn : 0, zeroForOne ? 0 : amountIn, info.token0, info.token1);
    try IMetricOmmPoolActions(params.pool)
      .swap(
        address(this),
        zeroForOne,
        // forge-lint: disable-next-line(unsafe-typecast)
        int128(uint128(amountIn)),
        zeroForOne ? params.minSellPriceX64 : params.maxBuyPriceX64,
        "",
        params.swapExtensionData
      ) returns (
      int128 amount0Delta, int128 amount1Delta
    ) {
      _clearContext();
      // The pool reverts unless the input delta is positive and the output delta negative.
      // forge-lint: disable-start(unsafe-typecast)
      if (zeroForOne) {
        return (balance0 - uint256(uint128(amount0Delta)), balance1 + uint256(uint128(-amount1Delta)), true);
      }
      return (balance0 + uint256(uint128(-amount0Delta)), balance1 - uint256(uint128(amount1Delta)), true);
      // forge-lint: disable-end(unsafe-typecast)
    } catch (bytes memory reason) {
      _clearContext();
      // A 4-byte payload is exactly a selector.
      // forge-lint: disable-next-line(unsafe-typecast)
      if (reason.length == 4 && bytes4(reason) == IMetricOmmPoolActions.FinalAmountIsZero.selector) {
        return (balance0, balance1, false);
      }
      assembly ("memory-safe") {
        revert(add(reason, 32), mload(reason))
      }
    }
  }

  /// @dev Fee-inclusive marginal sell and buy prices and their midpoint.
  function _prices(address pool) internal returns (uint256 sellPriceX64, uint256 buyPriceX64, uint256 midPriceX64) {
    (uint128 sell, uint128 buy) = IMetricOmmPool(pool).getSellAndBuyPrices();
    (sellPriceX64, buyPriceX64) = (sell, buy);
    midPriceX64 = (sellPriceX64 + buyPriceX64) / 2;
  }

  /// @dev `after - before` as a signed value; both are below `2^128`.
  function _signedDelta(uint256 afterSwaps, uint256 beforeSwaps) internal pure returns (int256) {
    // forge-lint: disable-next-line(unsafe-typecast)
    return int256(afterSwaps) - int256(beforeSwaps);
  }

  /// @dev Within tolerance and every bin's shares accepted by the pool.
  function _acceptable(Plan memory plan, uint256 maxDeviationE6) internal pure returns (bool) {
    return plan.deviationE6 <= maxDeviationE6 && plan.firstSmallBin == plan.shares.length;
  }

  /// @dev A swap can help when the deviation is above tolerance, or when some bin is short of the pool's minimum
  ///      shares but a deposit in the shape's own ratio would give even the lightest bin enough.
  function _swapCanHelp(Plan memory plan, uint256 maxDeviationE6, uint256[] memory weights, uint256 minimalShares)
    internal
    pure
    returns (bool)
  {
    if (plan.deviationE6 > maxDeviationE6) return true;
    uint256 lightest = type(uint256).max;
    for (uint256 i; i < weights.length; i++) {
      if (weights[i] < lightest) lightest = weights[i];
    }
    uint256 shares = ZapMath.balancedShares(
      plan.groupNeeds, plan.spendable0, plan.spendable1, plan.midPriceX64, plan.precision, lightest
    );
    return shares != 0 && shares >= minimalShares;
  }

  /// @dev On a direct call every wei of `msg.value` must fund the WETH leg; a multicall reclaims leftovers itself.
  function _requireEthUsed(PoolInfo memory info, ZapInParams calldata params) internal view {
    uint256 wethLeg = info.token0 == WETH ? params.amount0In : (info.token1 == WETH ? params.amount1In : 0);
    if (msg.value > wethLeg) revert UnusedEth(msg.value - wethLeg);
  }

  function _deposit(
    ZapInParams calldata params,
    PoolInfo memory info,
    uint256[] memory shares,
    uint256 balance0,
    uint256 balance1
  ) internal returns (uint256 amount0, uint256 amount1) {
    _setContext(params.pool, KIND_ADD, balance0, balance1, info.token0, info.token1);
    (amount0, amount1) = IMetricOmmPoolActions(params.pool)
      .addLiquidity(
        params.owner,
        params.salt,
        LiquidityDelta({binIdxs: params.weights.binIdxs, shares: shares}),
        "",
        params.liquidityExtensionData
      );
    _clearContext();
  }

  /// @dev Leftovers of every token the solve meant to spend must stay within the rounding bound; with one scale the
  ///      non-binding token is the refunded excess, already bounded by the deviation check.
  function _checkLeftover(uint256[] memory weights, ZapInResult memory result, Plan memory plan, PoolInfo memory info)
    internal
    pure
  {
    uint8 mode = plan.scales.mode;
    uint256 bound0 = mode == ZapMath.MODE_TOKEN1_BINDS
      ? type(uint256).max
      : ZapMath.leftoverBound(plan.comps, weights, result.shares, true, info.scale0);
    uint256 bound1 = mode == ZapMath.MODE_TOKEN0_BINDS
      ? type(uint256).max
      : ZapMath.leftoverBound(plan.comps, weights, result.shares, false, info.scale1);
    if (result.refund0 > bound0 || result.refund1 > bound1) {
      revert LeftoverAboveDustBound(result.refund0, result.refund1, bound0, bound1);
    }
  }

  // ============ Internal: validation ============

  function _requireFactoryPool(address pool) internal view {
    if (!FACTORY.isPool(pool)) revert InvalidPool(pool);
  }

  function _poolInfo(address pool) internal view returns (PoolInfo memory info) {
    PoolImmutables memory imm = IMetricOmmPool(pool).getImmutables();
    info = PoolInfo({
      token0: imm.token0,
      token1: imm.token1,
      scale0: imm.token0ScaleMultiplier,
      scale1: imm.token1ScaleMultiplier,
      initial0PerShareE18: imm.initialScaledToken0PerShareE18,
      initial1PerShareE18: imm.initialScaledToken1PerShareE18,
      minimalShares: imm.minimalOperationalLiquidity,
      lowestBin: imm.lowestBin,
      highestBin: imm.highestBin
    });
  }

  /// @dev Validates the shape and returns its weights scaled so that they sum to about `MAX_WEIGHT_SUM`. Weights only
  ///      set proportions, so the scaling changes nothing but precision: the per-bin requirements keep their
  ///      significant bits whatever scale the caller used.
  function _scaledWeights(LiquidityDelta calldata weights, PoolInfo memory info)
    internal
    pure
    returns (uint256[] memory scaled)
  {
    uint256 n = weights.binIdxs.length;
    if (n != weights.shares.length) revert LiquidityDeltaLengthMismatch();
    if (n == 0) revert EmptyLiquidityDelta();
    uint256 weightSum;
    for (uint256 i; i < n; i++) {
      int256 bin = weights.binIdxs[i];
      if (bin < info.lowestBin || bin > info.highestBin) revert IMetricOmmPoolActions.InvalidBinIndex(bin);
      if (i != 0 && bin <= weights.binIdxs[i - 1]) revert BinsNotSorted();
      uint256 weight = weights.shares[i];
      if (weight == 0) revert ZeroWeight();
      weightSum += weight;
    }
    if (weightSum > MAX_WEIGHT_SUM) revert AmountTooLarge();

    uint256 factor = MAX_WEIGHT_SUM / weightSum;
    scaled = new uint256[](n);
    for (uint256 i; i < n; i++) {
      scaled[i] = weights.shares[i] * factor;
    }
  }

  /// @dev Same rules and error as `MetricOmmPoolLiquidityAdder`: inverted bounds report the current position as zero.
  function _validateBinPosition(
    int16 curBinIdx,
    uint104 curPosInBin,
    IMetricOmmPoolLiquidityAdder.BinPositionBounds calldata bounds
  ) internal pure {
    bool inverted = bounds.minimalCurBin > bounds.maximalCurBin;
    bool outside = curBinIdx < bounds.minimalCurBin || curBinIdx > bounds.maximalCurBin
      || (curBinIdx == bounds.minimalCurBin && curPosInBin < bounds.minimalPosition)
      || (curBinIdx == bounds.maximalCurBin && curPosInBin > bounds.maximalPosition);
    if (inverted || outside) {
      revert IMetricOmmPoolLiquidityAdder.BinPositionOutOfBounds(
        inverted ? int16(0) : curBinIdx,
        inverted ? uint104(0) : curPosInBin,
        bounds.minimalCurBin,
        bounds.minimalPosition,
        bounds.maximalCurBin,
        bounds.maximalPosition
      );
    }
  }

  /// @dev Scaled balance minus one scaled unit per bin of headroom for the pool's per-bin ceil.
  function _spendable(uint256 balance, uint256 scale, uint256 bins) internal pure returns (uint256) {
    uint256 scaled = balance * scale;
    if (scaled > type(uint128).max) revert AmountTooLarge();
    return scaled > bins ? scaled - bins : 0;
  }

  // ============ Internal: transient callback context ============

  function _setContext(address pool, uint8 kind, uint256 max0, uint256 max1, address token0, address token1) internal {
    _tstore(T_SLOT_POOL, uint256(uint160(pool)) | (uint256(kind) << KIND_OFFSET));
    _tstore(T_SLOT_MAX0, max0);
    _tstore(T_SLOT_MAX1, max1);
    _tstore(T_SLOT_TOKEN0, uint256(uint160(token0)));
    _tstore(T_SLOT_TOKEN1, uint256(uint160(token1)));
  }

  function _clearContext() internal {
    _tstore(T_SLOT_POOL, 0);
    _tstore(T_SLOT_MAX0, 0);
    _tstore(T_SLOT_MAX1, 0);
    _tstore(T_SLOT_TOKEN0, 0);
    _tstore(T_SLOT_TOKEN1, 0);
  }

  function _requireCallback(uint8 kind) internal view {
    uint256 packed = _tload(T_SLOT_POOL);
    // forge-lint: disable-next-line(unsafe-typecast)
    address pool = address(uint160(packed));
    if (pool == address(0)) revert CallbackContextNotActive();
    if (msg.sender != pool || (packed >> KIND_OFFSET) != kind) revert InvalidCallbackCaller(msg.sender, pool);
  }

  /// @dev Pays at most once per context, within the caps.
  function _payPool(uint256 due0, uint256 due1) internal {
    uint256 max0 = _tload(T_SLOT_MAX0);
    uint256 max1 = _tload(T_SLOT_MAX1);
    if (due0 > max0 || due1 > max1) revert MaxAmountExceeded(due0, due1, max0, max1);
    _tstore(T_SLOT_MAX0, 0);
    _tstore(T_SLOT_MAX1, 0);
    // forge-lint: disable-start(unsafe-typecast)
    if (due0 != 0) IERC20(address(uint160(_tload(T_SLOT_TOKEN0)))).safeTransfer(msg.sender, due0);
    if (due1 != 0) IERC20(address(uint160(_tload(T_SLOT_TOKEN1)))).safeTransfer(msg.sender, due1);
    // forge-lint: disable-end(unsafe-typecast)
  }

  function _tload(uint256 slot) internal view returns (uint256 value) {
    assembly ("memory-safe") {
      value := tload(slot)
    }
  }

  function _tstore(uint256 slot, uint256 value) internal {
    assembly ("memory-safe") {
      tstore(slot, value)
    }
  }
}
