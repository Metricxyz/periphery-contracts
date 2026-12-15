// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {
  IMetricOmmModifyLiquidityCallback
} from "@metric-core/interfaces/callbacks/IMetricOmmModifyLiquidityCallback.sol";
import {IMetricOmmSwapCallback} from "@metric-core/interfaces/callbacks/IMetricOmmSwapCallback.sol";
import {IMetricOmmPoolLiquidityAdder} from "./IMetricOmmPoolLiquidityAdder.sol";
import {IMulticall} from "./IMulticall.sol";
import {IPeripheryPayments} from "./IPeripheryPayments.sol";
import {ISelfPermit} from "./ISelfPermit.sol";

/// @title IMetricOmmPoolLiquidityZap
/// @notice Deposits the caller's token0 and token1, given in any ratio, into a pool in the shape set by per-bin
///         weights. The excess token is swapped in the same pool, and only rounding dust is returned.
/// @dev Weights set the shape's proportions of shares, as in `IMetricOmmPoolLiquidityAdder.addLiquidityWeighted`; their
///      scale does not matter. One share scale cannot match two token balances, so the zap scales the upper group (the
///      bins above the current bin, or the current bin itself when no shape bin is above it) separately from the lower
///      group (the other bins) and solves the resulting 2x2 system exactly. The swap runs only when the inputs do not fit the
///      shape within `maxDeviationE6` without it. Its size follows the bins it crosses, each of which changes the
///      shape's token mix as the swap empties it; price movement and fees along the way are corrected from the new
///      state, up to three swaps in total.
/// @dev Deviation is the share of input value not placed as the shape requests: the total variation distance between
///      the requested value distribution over the shape's bins and the actual one over the bins plus the refund, for
///      the integer shares minted and valued at the pool's mid price after the swaps. When no second scale can absorb
///      the excess (for example a single-bin shape), the excess is refunded, which the deviation counts.
/// @dev Only factory-registered pools are accepted. The zap holds tokens only within a call; anything left in it
///      between calls can be swept by anyone.
interface IMetricOmmPoolLiquidityZap is
  IMetricOmmSwapCallback,
  IMetricOmmModifyLiquidityCallback,
  IMulticall,
  IPeripheryPayments,
  ISelfPermit
{
  // ============ Types ============

  /// @notice Zap-in request.
  /// @param pool Target pool; must be registered with the zap's factory.
  /// @param owner Position owner recorded in pool storage.
  /// @param salt Position salt in the owner key-space.
  /// @param weights Strictly increasing bin indices with positive weights (provisional shares) summing to at most
  ///        `2^76`.
  /// @param amount0In Token0 pulled from `msg.sender`. ETH sent with the call covers a WETH leg; on a direct call,
  ///        ETH beyond the WETH leg reverts, and inside a multicall batch `refundETH` to reclaim it.
  /// @param amount1In Token1 pulled from `msg.sender`.
  /// @param minAmount0Deposited Minimum token0 the deposit must take. With `minAmount1Deposited` this bounds the
  ///        value the zap's own swaps may lose; set both from a simulation of the same call less the slippage the
  ///        caller accepts.
  /// @param minAmount1Deposited Minimum token1 the deposit must take.
  /// @param minSellPriceX64 Fee-inclusive token1-per-token0 floor for every swap that sells token0; zero sets no
  ///        floor.
  /// @param maxBuyPriceX64 Fee-inclusive token1-per-token0 cap for every swap that buys token0; zero blocks buying,
  ///        `type(uint128).max` sets no cap.
  /// @param maxDeviationE6 Maximum deviation, 1e6 = 100%.
  /// @param binPositionBounds Allowed slot0 bin position before the swap.
  /// @param refundTo Recipient of rounding dust (or of the refunded excess when no bin can absorb it). The zap itself
  ///        is accepted only inside a multicall, which then has to sweep the refund.
  /// @param deadline Timestamp after which the call reverts.
  /// @param swapExtensionData Forwarded to the pool's swap extensions.
  /// @param liquidityExtensionData Forwarded to the pool's add-liquidity extensions.
  struct ZapInParams {
    address pool;
    address owner;
    uint80 salt;
    LiquidityDelta weights;
    uint256 amount0In;
    uint256 amount1In;
    uint256 minAmount0Deposited;
    uint256 minAmount1Deposited;
    uint128 minSellPriceX64;
    uint128 maxBuyPriceX64;
    uint32 maxDeviationE6;
    IMetricOmmPoolLiquidityAdder.BinPositionBounds binPositionBounds;
    address refundTo;
    uint256 deadline;
    bytes swapExtensionData;
    bytes liquidityExtensionData;
  }

  /// @notice Zap-in outcome.
  /// @dev `amount0In + swapDelta0 == amount0Deposited + refund0`, and likewise for token1.
  /// @param swapCount Swaps executed (zero when the inputs already fit).
  /// @param swapDelta0 Net token0 the swaps added (positive) or sold (negative).
  /// @param swapDelta1 Net token1 the swaps added (positive) or sold (negative).
  /// @param amount0Deposited Token0 the pool pulled for the deposit.
  /// @param amount1Deposited Token1 the pool pulled for the deposit.
  /// @param refund0 Token0 sent to `refundTo`.
  /// @param refund1 Token1 sent to `refundTo`.
  /// @param deviationE6 Deviation of the deposit.
  /// @param shares Shares minted per entry of `weights.binIdxs`.
  struct ZapInResult {
    uint256 swapCount;
    int256 swapDelta0;
    int256 swapDelta1;
    uint256 amount0Deposited;
    uint256 amount1Deposited;
    uint256 refund0;
    uint256 refund1;
    uint256 deviationE6;
    uint256[] shares;
  }

  // ============ Events ============

  /// @notice A zap-in completed.
  event ZapIn(
    address indexed sender,
    address indexed pool,
    address indexed owner,
    uint80 salt,
    uint256 swapCount,
    int256 swapDelta0,
    int256 swapDelta1,
    uint256 amount0Deposited,
    uint256 amount1Deposited,
    uint256 deviationE6
  );

  // ============ Errors ============

  /// @notice Factory constructor argument was zero.
  error InvalidFactory();
  /// @notice Pool is not registered with the configured factory.
  error InvalidPool(address pool);
  /// @notice `owner` is the zero address.
  error InvalidPositionOwner();
  /// @notice `refundTo` is the zero address, or the zap itself outside a multicall.
  error InvalidRefundRecipient();
  /// @notice A direct call sent more ETH than its WETH leg uses.
  /// @param unused ETH beyond the WETH leg.
  error UnusedEth(uint256 unused);
  /// @notice `block.timestamp` is past `deadline`.
  error DeadlineExpired(uint256 deadline);
  /// @notice Both input amounts are zero.
  error ZeroInput();
  /// @notice `weights` arrays have different lengths.
  error LiquidityDeltaLengthMismatch();
  /// @notice `weights` is empty.
  error EmptyLiquidityDelta();
  /// @notice A weight is zero.
  error ZeroWeight();
  /// @notice Bin indices are not strictly increasing.
  error BinsNotSorted();
  /// @notice Weights sum above `2^76`, an input above `2^128` scaled units, or a swap amount above `int128`.
  error AmountTooLarge();
  /// @notice A bin's planned shares are below the pool's `minimalOperationalLiquidity` (or zero) after any swaps.
  /// @dev Within tolerance the zap swaps for this only when a deposit in the shape's own ratio would give every bin
  ///      enough shares. It reserves one scaled unit per bin for the pool's per-bin ceil, so an input within a few
  ///      scaled units of the minimum can be rejected although the pool alone would accept it.
  error SharesBelowMinimum(int256 binIdx, uint256 shares, uint256 minimum);
  /// @notice Deviation exceeds `maxDeviationE6`.
  error DeviationTooLarge(uint256 deviationE6, uint256 maxDeviationE6);
  /// @notice The deposit took less than `minAmount0Deposited` or `minAmount1Deposited`.
  error InsufficientDeposit(uint256 amount0Deposited, uint256 amount1Deposited, uint256 minAmount0, uint256 minAmount1);
  /// @notice Leftover after the deposit exceeds the rounding bound; indicates a solver defect.
  error LeftoverAboveDustBound(uint256 leftover0, uint256 leftover1, uint256 bound0, uint256 bound1);
  /// @notice Callback reached the zap outside an active pool call.
  error CallbackContextNotActive();
  /// @notice Callback caller or kind does not match the active context.
  error InvalidCallbackCaller(address caller, address expectedPool);
  /// @notice Pool requested more than the zap planned to pay.
  error MaxAmountExceeded(uint256 amount0Due, uint256 amount1Due, uint256 maxAmount0, uint256 maxAmount1);

  // ============ Mutating ============

  /// @notice Pull both inputs, swap the excess if needed, deposit everything into `params.weights`, refund dust.
  /// @dev A plan that gives some bin fewer shares than the pool accepts also triggers a swap, even within tolerance,
  ///      when a deposit in the shape's own ratio would give every bin enough shares.
  /// @dev Slippage protection: `binPositionBounds` checks the pool before the first swap, the price limits bound every
  ///      swap, and `minAmount0Deposited` / `minAmount1Deposited` bound the final deposit.
  /// @dev Reads the pool's marginal prices (`IMetricOmmPool.getSellAndBuyPrices`) to size the swap and value the
  ///      deviation, so it needs a working price provider even when no swap runs. Reverts with `DeviationTooLarge`
  ///      when the deposit cannot match the shape within `maxDeviationE6` (for example after a partial fill at the
  ///      price limit, or when the right swap would end inside an empty shape bin), `InsufficientDeposit` below the
  ///      minimum amounts, the adder's `BinPositionOutOfBounds` outside `binPositionBounds`, and the pool's own errors
  ///      when a needed swap is blocked (pause, swap allowlist without the zap, swap extensions) or a liquidity
  ///      extension rejects the deposit (deposit allowlist, per-bin share cap).
  /// @param params Zap-in request.
  /// @return result Zap-in outcome.
  function zapIn(ZapInParams calldata params) external payable returns (ZapInResult memory result);

  /// @notice First swap the zap would make for these inputs at the current pool state, without moving funds.
  /// @dev Not a view: reads fee-inclusive marginal prices through `IMetricOmmPool.getSellAndBuyPrices`. Use via
  ///      `eth_call`. The executed swap is resized from the state at execution time and may be followed by
  ///      corrections.
  /// @return swapNeeded False when the inputs already fit the shape at `maxDeviationE6` with every bin's shares
  ///         accepted by the pool, or when within tolerance some bins are short and a deposit in the shape's own ratio
  ///         would leave them short too.
  /// @return zeroForOne True when the zap would sell token0.
  /// @return amountIn Estimated swap input in native units of the sold token.
  function estimateZapSwap(
    address pool,
    LiquidityDelta calldata weights,
    uint256 amount0In,
    uint256 amount1In,
    uint32 maxDeviationE6
  ) external returns (bool swapNeeded, bool zeroForOne, uint256 amountIn);
}
