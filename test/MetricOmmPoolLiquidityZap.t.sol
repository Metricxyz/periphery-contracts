// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;
// forge-lint: disable-start(unsafe-typecast)

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {IMetricOmmPoolActions} from "@metric-core/interfaces/IMetricOmmPool/IMetricOmmPoolActions.sol";
import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PoolStateLibrary} from "@metric-core/libraries/PoolStateLibrary.sol";
import {IMetricOmmPoolLiquidityAdder} from "../contracts/interfaces/IMetricOmmPoolLiquidityAdder.sol";
import {IMetricOmmPoolLiquidityZap} from "../contracts/interfaces/IMetricOmmPoolLiquidityZap.sol";
import {IPeripheryPayments} from "../contracts/interfaces/IPeripheryPayments.sol";
import {MetricOmmPoolLiquidityAdder} from "../contracts/MetricOmmPoolLiquidityAdder.sol";
import {MetricOmmPoolLiquidityZap} from "../contracts/MetricOmmPoolLiquidityZap.sol";
import {LiquidityZapTestBase} from "./helpers/LiquidityZapTestBase.sol";

contract MetricOmmPoolLiquidityZapTest is LiquidityZapTestBase {
  uint32 internal constant TOLERANCE_E6 = 5000;
  /// @dev Moves the pool from the middle of bin 0 into bin -1.
  uint256 internal constant FRONT_RUN_TOKEN0 = 60 ether;

  // ============ Setup ============

  function test_setUp_currentBinHoldsBothTokens() public view {
    (int16 curBinIdx, uint104 curPosInBin) = _curBin();
    assertEq(curBinIdx, 0);
    assertGt(curPosInBin, type(uint104).max / 4);
    assertLt(curPosInBin, type(uint104).max / 4 * 3);
  }

  // ============ Deposits everything ============

  function test_zapIn_token0Only_depositsAll() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 10 ether, 0, TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 1, "one swap");
    assertLt(r.swapDelta0, 0, "sells token0");
    assertApproxEqRel(uint256(-r.swapDelta0), 5 ether, 0.02e18, "about half swapped");
    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    assertLe(r.deviationE6, 100, "deviation");
    _assertSettled(p, r);
  }

  function test_zapIn_token1Only_depositsAll() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 0, _t1(20_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 1, "one swap");
    assertGt(r.swapDelta0, 0, "buys token0");
    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    assertLe(r.deviationE6, 100, "deviation");
    _assertSettled(p, r);
  }

  function test_zapIn_mixedInput_depositsAll() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-3, 6, 1e18), 7 ether, _t1(3_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertGt(r.swapCount, 0, "swapped");
    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    _assertSettled(p, r);
  }

  function test_zapIn_unevenWeights_depositsAll() public {
    LiquidityDelta memory w = _uniform(-4, 4, 1e18);
    for (uint256 i; i < w.shares.length; i++) {
      w.shares[i] = (i + 1) * 3e17;
    }
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 4 ether, _t1(1_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    _assertSettled(p, r);
  }

  function test_zapIn_balancedInput_skipsSwap() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    IMetricOmmPoolLiquidityZap.ZapInResult memory first = _zap(_params(w, 10 ether, 0, TOLERANCE_E6));

    // The first deposit's amounts match the shape at the current state.
    IMetricOmmPoolLiquidityZap.ZapInParams memory p =
      _params(w, first.amount0Deposited, first.amount1Deposited, TOLERANCE_E6);
    p.salt = 8;
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 0, "no swap");
    assertLe(r.deviationE6, 100, "deviation");
    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    _assertSettled(p, r);
  }

  function test_zapIn_largeSwapCrossesBins() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 300 ether, 0, TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    (int16 curBinIdx,) = _curBin();
    assertLt(curBinIdx, 0, "swap left bin 0");
    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    _assertSettled(p, r);
  }

  /// @dev A swap through most of a bin with uneven weights: sized along the bins it crosses, one swap fits.
  function test_zapIn_swapThroughBin_sizedAlongPath() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    for (uint256 i; i < w.shares.length; i++) {
      w.shares[i] = bound(uint256(keccak256(abi.encode(uint256(6000), i))), 1e17, 1e19);
    }
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 200 ether, _t1(50_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 1, "one swap");
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    _assertSettled(p, r);
  }

  /// @dev Buying token0 with the smallest input whose first swap reaches bin 1. The swap is sized along the bins it
  ///      crosses and for a whole amount of token0, so the pool fills all of it, leaving no dust past the bin edge, and
  ///      one swap reaches the shape at zero tolerance.
  function test_zapIn_firstSwapEndingPastBinCrossing_reachesShape() public {
    // A 6-decimal token1 scales by 1e12, so any native remainder buys token0.
    vm.skip(_token1Decimals() != 18);
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    (int16 startBinIdx,) = _curBin();
    // Smallest token1-only input whose first swap reaches bin 1.
    uint256 lo = _t1(1);
    uint256 hi = _t1(600_000);
    while (hi - lo > 1) {
      uint256 mid = (lo + hi) / 2;
      if (_firstSwapCrosses(w, mid, startBinIdx)) hi = mid;
      else lo = mid;
    }
    uint256 amount1 = hi + 1000;

    (,, uint256 amountIn) = zap.estimateZapSwap(_estimateParams(w, 0, amount1, 0, false));
    uint256 snapshot = vm.snapshotState();
    uint256 token1Before = token1.balanceOf(trader);
    _buyToken0(amountIn);
    uint256 unspent = amountIn - (token1Before - token1.balanceOf(trader));
    (int16 binAfterSwap,) = _curBin();
    vm.revertToState(snapshot);
    assertGt(binAfterSwap, startBinIdx, "first swap crosses the bin edge");
    assertEq(unspent, 0, "swap filled in full");

    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 0, amount1, 0);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertEq(r.swapCount, 1, "first swap sized across the crossing");
    assertEq(r.deviationE6, 0, "deviation");
    _assertSettled(p, r);
  }

  /// @dev A deposit larger than the shape's own depth: the swap has to push the price through the shape's thin side,
  ///      and its size follows the bins it crosses, so one swap fits the shape.
  function test_zapIn_depositBeyondShapeDepth_sizedAlongPath() public {
    LiquidityDelta memory w = _uniform(-1, 1, 1e18);
    w.shares[0] = 690_863_256_140_660_635;
    w.shares[1] = 546_015_597_605_832_457;
    w.shares[2] = 7_568_747_109_987_767_363;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 0, _t1(400_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 1, "one swap");
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    _assertDustOrWithinTolerance(r);
    _assertSettled(p, r);
  }

  /// @dev The current bin near its upper edge, a thin bin above it and a deep one above that, equal weights on all
  ///      three, and about 1% of the shape's value in token1. The right swap ends inside the thin bin; a swap sized from
  ///      the current bin alone jumps over it back and forth and ends 33% off the shape.
  function test_zapIn_thinBinOnSwapPath_fitsShape() public {
    _reseed(_seedWithThinBins(1, 1, 0.2e18));
    _moveNearUpperEdgeOfBin0(0.9e18);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(0, 2, 1e18), 0, _t1(4200), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertLe(r.swapCount, 2, "swaps");
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    _assertDustOrWithinTolerance(r);
    _assertSettled(p, r);
  }

  /// @dev A one-sided shape on two thin bins above the current bin, with more token1 than the two bins hold. Buying
  ///      token0 turns the shape's bins into token1 bins, so the swap ends inside the second one rather than spending
  ///      everything; a swap sized from the current bin alone swaps all of it back and forth.
  function test_zapIn_oneSidedShapeOverThinBins_fitsShape() public {
    _reseed(_seedWithThinBins(1, 2, 20e18));
    _moveNearUpperEdgeOfBin0(1e18);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(1, 2, 1e18), 0, _t1(120_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertLe(r.swapCount, 2, "swaps");
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    _assertDustOrWithinTolerance(r);
    _assertSettled(p, r);
  }

  /// @dev Within tolerance without a swap, the lightly weighted current bin would get 11 shares, below the pool's
  ///      minimum; the zap swaps instead of sending a deposit the pool rejects.
  function test_zapIn_tinyShareInBin_swapsInsteadOfFailing() public {
    LiquidityDelta memory w = _uniform(0, 6, 1e18);
    for (uint256 i; i < w.shares.length; i++) {
      w.shares[i] = bound(uint256(keccak256(abi.encode(uint256(4000), i))), 1e17, 1e19);
    }
    // 11451 wei of an 18-decimal token1; the same value (zero) for the 6-decimal variant.
    uint256 amount1 = 11_451 * 10 ** _token1Decimals() / 1e18;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 14.269176566769468185 ether, amount1, TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertGt(r.swapCount, 0, "swapped");
    for (uint256 i; i < r.shares.length; i++) {
      assertGe(r.shares[i], MINIMAL_OPERATIONAL_LIQUIDITY, "shares accepted");
    }
    _assertDustOrWithinTolerance(r);
    _assertSettled(p, r);
  }

  function test_zapIn_sharesBelowPoolMinimum_reverts() public {
    LiquidityDelta memory w = _uniform(2, 3, 1e18);
    w.shares[1] = 100;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 1 ether, 0, TOLERANCE_E6);
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.SharesBelowMinimum.selector);
    zap.zapIn(p);
  }

  /// @dev Within tolerance, one bin is short of the pool's minimum because its weight is tiny, not because of the
  ///      token ratio: even a deposit in the shape's own ratio leaves it short, so the zap reverts without paying for
  ///      swaps and the estimate reports none.
  function test_zapIn_smallBinSwapCannotLift_revertsWithoutSwap() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    w.shares[3] = 1;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 10 ether, 0, 1e6);

    (bool swapNeeded,, uint256 amountIn) = zap.estimateZapSwap(_estimateParams(w, 10 ether, 0, 1e6, false));
    assertFalse(swapNeeded, "estimate");
    assertEq(amountIn, 0, "estimate amount");

    vm.startStateDiffRecording();
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.SharesBelowMinimum.selector);
    zap.zapIn(p);
    assertEq(_swapCalls(vm.stopAndReturnStateDiff()), 0, "no swap");
  }

  /// @dev Above tolerance, a bin whose tiny weight leaves it short even in the shape's own ratio still blocks the
  ///      deposit: the zap reverts on the deviation without paying for swaps, and the estimate reports none.
  function test_zapIn_smallBinSwapCannotLift_aboveTolerance_revertsWithoutSwap() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    w.shares[3] = 1;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 10 ether, 0, TOLERANCE_E6);

    (bool swapNeeded,, uint256 amountIn) = zap.estimateZapSwap(_estimateParams(w, 10 ether, 0, TOLERANCE_E6, false));
    assertFalse(swapNeeded, "estimate");
    assertEq(amountIn, 0, "estimate amount");

    vm.startStateDiffRecording();
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.DeviationTooLarge.selector);
    zap.zapIn(p);
    assertEq(_swapCalls(vm.stopAndReturnStateDiff()), 0, "no swap");
  }

  /// @dev With `skipSmallBins` the same deposit goes through: the tiny-weight bin gets no shares, its tokens join the
  ///      refund, and the rest of the shape is placed within tolerance.
  function test_zapIn_skipSmallBins_zeroesShortBinAndDeposits() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    w.shares[3] = 1;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 10 ether, 0, TOLERANCE_E6);
    p.skipSmallBins = true;

    (bool swapNeeded,,) = zap.estimateZapSwap(_estimateParams(w, 10 ether, 0, TOLERANCE_E6, true));
    assertTrue(swapNeeded, "estimate");

    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertGt(r.swapCount, 0, "swapped");
    assertEq(r.shares[3], 0, "short bin skipped");
    for (uint256 i; i < r.shares.length; i++) {
      if (i != 3) assertGe(r.shares[i], MINIMAL_OPERATIONAL_LIQUIDITY, "shares accepted");
    }
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    _assertSettled(p, r);
  }

  /// @dev With `skipSmallBins` and a refund limit below what the skipped bin would have taken, no swap can bring the
  ///      refund within the limit: the estimate reports no swap and the zap reverts.
  function test_zapIn_skipSmallBins_refundLimitBelowSkippedBin_noSwapAndReverts() public {
    // 999 shares of 2000 scaled token1 each are below one native unit of a 6-decimal token1.
    vm.skip(_token1Decimals() != 18);
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    w.shares[3] = 900;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 10 ether, 0, TOLERANCE_E6);
    p.skipSmallBins = true;
    uint256 snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory loose = _zap(p);
    vm.revertToState(snapshot);
    assertEq(loose.swapCount, 1, "one swap without the limit");
    assertEq(loose.shares[3], 0, "short bin skipped");
    uint256 refundValue = _valueInToken1(loose.refund0, loose.refund1);
    assertGt(refundValue, _dust1(), "skipped bin's tokens exceed rounding dust");

    // The same swap from the trader leaves the pool and the balances where the zap's own swap left them.
    uint256 sold = uint256(-loose.swapDelta0);
    _sellToken0(sold);
    p.amount0In -= sold;
    p.amount1In = uint256(loose.swapDelta1);
    snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory balanced = _zap(p);
    vm.revertToState(snapshot);
    assertEq(balanced.swapCount, 0, "balanced input needs no swap");
    assertEq(balanced.shares[3], 0, "short bin still skipped");

    p.maxRefundValue = refundValue / 2;
    (bool swapNeeded,, uint256 amountIn) = zap.estimateZapSwap(p);
    assertFalse(swapNeeded, "no swap lowers the skipped bin's refund");
    assertEq(amountIn, 0, "estimate amount");
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.RefundTooLarge.selector);
    zap.zapIn(p);
  }

  /// @dev With `skipSmallBins`, a bin skipped only because the input lacks its token comes back after a swap, so a
  ///      refund limit below its tokens is met by swapping rather than reverting.
  function test_zapIn_skipSmallBins_refundLimitBelowLopsidedBin_swapsAndDeposits() public {
    // 1e6 wei of token1 buys 500 shares of bin -1 (2000 token1 per 1e18 shares), below the minimum of 1000.
    vm.skip(_token1Decimals() != 18);
    LiquidityDelta memory w = _uniform(-1, 0, 1e18);
    w.binIdxs[1] = 1;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 10 ether, 1e6, 1e6);
    p.skipSmallBins = true;
    uint256 snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory loose = _zap(p);
    vm.revertToState(snapshot);
    assertEq(loose.swapCount, 0, "any deviation passes without a refund limit");
    assertEq(loose.shares[0], 0, "lower bin skipped");
    uint256 refundValue = _valueInToken1(loose.refund0, loose.refund1);
    assertGe(refundValue, 1e6, "the lower bin's token1 is refunded");

    p.maxRefundValue = refundValue / 2;
    (bool swapNeeded,,) = zap.estimateZapSwap(p);
    assertTrue(swapNeeded, "a swap brings the lower bin back");
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertEq(r.swapCount, 1, "one swap");
    assertGt(r.shares[0], 0, "lower bin deposited");
    assertGt(r.shares[1], 0, "upper bin deposited");
    assertLe(_valueInToken1(r.refund0, r.refund1), p.maxRefundValue, "refund within the limit");
    _assertSettled(p, r);
  }

  /// @dev With `skipSmallBins`, a deposit too small for every bin has nothing left to add and reverts.
  function test_zapIn_skipSmallBins_allBinsShort_reverts() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(1, 3, 1e18), 1000, 0, 1e6);
    p.skipSmallBins = true;
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.SharesBelowMinimum.selector);
    zap.zapIn(p);
  }

  /// @dev The estimate still reports a swap when the ratio, not the weight, leaves a bin short.
  function test_estimateZapSwap_swapWhenRatioLeavesBinShort() public {
    LiquidityDelta memory w = _uniform(0, 6, 1e18);
    for (uint256 i; i < w.shares.length; i++) {
      w.shares[i] = bound(uint256(keccak256(abi.encode(uint256(4000), i))), 1e17, 1e19);
    }
    uint256 amount1 = 11_451 * 10 ** _token1Decimals() / 1e18;
    (bool swapNeeded,,) =
      zap.estimateZapSwap(_estimateParams(w, 14.269176566769468185 ether, amount1, TOLERANCE_E6, false));
    assertTrue(swapNeeded, "swap needed");
  }

  function test_zapIn_emptyBinsInShape() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p =
      _params(_uniform(-10, 9, 1e18), 20 ether, _t1(5_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    _assertSettled(p, r);
  }

  function test_zapIn_oneSidedShapeWithItsToken_skipsSwap() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(2, 6, 1e18), 3 ether, 0, 0);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 0, "no swap");
    assertEq(r.deviationE6, 0, "deviation");
    assertEq(r.amount1Deposited, 0, "no token1");
    assertLe(r.refund0, _dust0(), "refund0");
    _assertSettled(p, r);
  }

  function test_zapIn_oneSidedShapeWithOtherToken_swapsAll() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(2, 6, 1e18), 0, _t1(6_000), TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 1, "one swap");
    assertEq(r.swapDelta1, -int256(p.amount1In), "all token1 swapped");
    assertEq(r.refund1, 0, "refund1");
    assertLe(r.refund0, _dust0(), "refund0");
    _assertSettled(p, r);
  }

  function test_zapIn_ownerDiffersFromPayer() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-2, 2, 1e18), 2 ether, 0, TOLERANCE_E6);
    p.owner = bob;
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(PoolStateLibrary._positionBinShares(address(pool), alice, p.salt, 0), 0, "payer has no shares");
    _assertSettled(p, r);
  }

  function test_zapIn_priceMovedFromDeployPrice() public {
    // Share values on the two sides diverge once the oracle leaves the deploy price.
    _setOraclePrice(PRICE * Q64 * 3 / 2);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 10 ether, 0, TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertLe(r.refund0, _dust0(), "refund0");
    assertLe(r.refund1, _dust1(), "refund1");
    assertLe(r.deviationE6, 100, "deviation");
    _assertSettled(p, r);
  }

  function test_zapIn_exactEthOnDirectCall() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 5 ether, 0, TOLERANCE_E6);
    vm.deal(alice, 5 ether);
    vm.prank(alice);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = zap.zapIn{value: 5 ether}(p);
    assertEq(alice.balance, 0, "eth spent");
    _assertSettled(p, r);
  }

  /// @dev On a direct call, ETH beyond the WETH leg would stay on the zap for anyone to take.
  function test_zapIn_unusedEthOnDirectCall_reverts() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 5 ether, 0, TOLERANCE_E6);
    vm.deal(alice, 10 ether);
    vm.prank(alice);
    vm.expectRevert(abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.UnusedEth.selector, 1 ether));
    zap.zapIn{value: 6 ether}(p);

    // Without a WETH leg every wei is unused.
    p = _params(_uniform(-5, 5, 1e18), 0, _t1(10_000), TOLERANCE_E6);
    vm.prank(alice);
    vm.expectRevert(abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.UnusedEth.selector, 1));
    zap.zapIn{value: 1}(p);
  }

  function test_zapIn_nativeEthThroughMulticall() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 5 ether, 0, TOLERANCE_E6);
    p.refundTo = address(zap);
    bytes[] memory calls = new bytes[](4);
    calls[0] = abi.encodeCall(IMetricOmmPoolLiquidityZap.zapIn, (p));
    calls[1] = abi.encodeCall(IPeripheryPayments.unwrapWETH9, (0, alice));
    calls[2] = abi.encodeCall(IPeripheryPayments.sweepToken, (address(token1), 0, alice));
    calls[3] = abi.encodeCall(IPeripheryPayments.refundETH, ());

    uint256 wethBefore = weth.balanceOf(alice);
    vm.prank(alice);
    zap.multicall{value: 6 ether}(calls);

    assertEq(weth.balanceOf(alice), wethBefore, "weth untouched");
    assertEq(weth.balanceOf(address(zap)), 0, "zap weth");
    assertEq(token1.balanceOf(address(zap)), 0, "zap token1");
    assertEq(address(zap).balance, 0, "zap eth");
    assertGt(PoolStateLibrary._positionBinShares(address(pool), alice, p.salt, 0), 0, "position");
  }

  // ============ Shapes the wing cannot absorb ============

  function test_zapIn_noWing_refundsWithinTolerance() public {
    LiquidityDelta memory w = _uniform(0, 0, 1e18);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 2 ether, 0, 10_000);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertGt(r.swapCount, 0, "swapped");
    assertLe(r.deviationE6, 10_000, "deviation");
    _assertSettled(p, r);
  }

  /// @dev With zero tolerance the refund itself counts as deviation, so the zap swaps until it is dust.
  function test_zapIn_noWing_zeroTolerance_oneSwapRefundsDust() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(0, 0, 1e18), 2 ether, 0, 0);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 1, "first swap sized at the bin's own prices");
    assertEq(r.deviationE6, 0, "deviation");
    uint256 refundValue = _valueInToken1(r.refund0, r.refund1);
    assertLe(refundValue * 1e6, _valueInToken1(p.amount0In, 0), "refund below 1 ppm");
    _assertSettled(p, r);
  }

  // ============ Slippage ============

  function test_zapIn_partialFillAtPriceLimit_reverts() public {
    (uint128 sellPriceX64,) = pool.getSellAndBuyPrices();
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 50 ether, 0, TOLERANCE_E6);
    p.minSellPriceX64 = sellPriceX64 - sellPriceX64 / 10_000;
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.DeviationTooLarge.selector);
    zap.zapIn(p);
  }

  /// @dev A swap moves the pool's price, and the zap values the deviation at the price after the swap, which
  ///      `_assertSettled` recomputes from pool state. Token1 into token0-only bins with a buy cap 0.3% above the
  ///      price fills partially; the unspent token1 is refunded and valued at the moved price.
  function test_zapIn_deviationValuedAtPriceAfterSwap() public {
    (, uint128 buyPriceX64) = pool.getSellAndBuyPrices();
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(2, 6, 1e18), 0, _t1(600_000), 1e6);
    p.maxBuyPriceX64 = buyPriceX64 + buyPriceX64 * 3 / 1000;
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    // The pool stops a position rounding step short of the limit; the next attempt cannot fill and ends the loop.
    assertEq(r.swapCount, 1, "stops at the price limit");
    (, uint128 buyAfterX64) = pool.getSellAndBuyPrices();
    assertApproxEqRel(buyAfterX64, p.maxBuyPriceX64, 1e12, "limit reached");
    assertGt(r.deviationE6, 100_000, "large refund accepted");
    _assertSettled(p, r);
  }

  /// @dev Without minimum amounts the deviation check alone does not see a front-run that keeps the current bin
  ///      inside the caller's bounds: the zap swaps and deposits at the moved price. Minimums from a simulation before
  ///      the front-run reject it.
  function test_zapIn_frontRunCaughtByMinimumDeposit() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 10 ether, 0, TOLERANCE_E6);
    (int16 curBinIdx,) = _curBin();
    p.binPositionBounds.minimalCurBin = curBinIdx - 1;
    p.binPositionBounds.maximalCurBin = curBinIdx + 1;
    uint256 snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory expected = _zap(p);
    vm.revertToState(snapshot);

    _sellToken0(FRONT_RUN_TOKEN0);
    (int16 movedBinIdx,) = _curBin();
    assertEq(movedBinIdx, curBinIdx - 1, "front-run stays inside the bounds");
    snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation does not see it");
    assertLt(r.amount1Deposited, expected.amount1Deposited * 99 / 100, "token1 deposited");
    vm.revertToState(snapshot);

    p.minAmount0Deposited = expected.amount0Deposited * 995 / 1000;
    p.minAmount1Deposited = expected.amount1Deposited * 995 / 1000;
    vm.prank(alice);
    vm.expectRevert(
      abi.encodeWithSelector(
        IMetricOmmPoolLiquidityZap.InsufficientDeposit.selector,
        r.amount0Deposited,
        r.amount1Deposited,
        p.minAmount0Deposited,
        p.minAmount1Deposited
      )
    );
    zap.zapIn(p);
  }

  /// @dev Minimums are inclusive.
  function test_zapIn_minimumDepositInclusive() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 10 ether, 0, TOLERANCE_E6);
    uint256 snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory expected = _zap(p);
    vm.revertToState(snapshot);

    p.minAmount0Deposited = expected.amount0Deposited;
    p.minAmount1Deposited = expected.amount1Deposited + 1;
    vm.prank(alice);
    vm.expectRevert(
      abi.encodeWithSelector(
        IMetricOmmPoolLiquidityZap.InsufficientDeposit.selector,
        expected.amount0Deposited,
        expected.amount1Deposited,
        expected.amount0Deposited,
        expected.amount1Deposited + 1
      )
    );
    zap.zapIn(p);

    p.minAmount1Deposited = expected.amount1Deposited;
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertEq(r.amount0Deposited, expected.amount0Deposited, "amount0");
    assertEq(r.amount1Deposited, expected.amount1Deposited, "amount1");
    _assertSettled(p, r);
  }

  function test_zapIn_binPositionOutOfBounds_reverts() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 1 ether, 0, TOLERANCE_E6);
    p.binPositionBounds.minimalCurBin = 1;
    (int16 curBinIdx, uint104 curPosInBin) = _curBin();
    vm.prank(alice);
    vm.expectRevert(
      abi.encodeWithSelector(
        IMetricOmmPoolLiquidityAdder.BinPositionOutOfBounds.selector,
        curBinIdx,
        curPosInBin,
        int16(1),
        uint104(0),
        type(int16).max,
        type(uint104).max
      )
    );
    zap.zapIn(p);
  }

  /// @dev As in the adder, inverted bounds revert even when the current position satisfies both sides.
  function test_zapIn_invertedBinPositionBounds_reverts() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 1 ether, 0, TOLERANCE_E6);
    (int16 curBinIdx, uint104 curPosInBin) = _curBin();
    p.binPositionBounds = IMetricOmmPoolLiquidityAdder.BinPositionBounds({
      minimalCurBin: curBinIdx,
      minimalPosition: curPosInBin,
      maximalCurBin: curBinIdx - 1,
      maximalPosition: type(uint104).max
    });
    vm.prank(alice);
    vm.expectRevert(
      abi.encodeWithSelector(
        IMetricOmmPoolLiquidityAdder.BinPositionOutOfBounds.selector,
        int16(0),
        uint104(0),
        curBinIdx,
        curPosInBin,
        curBinIdx - 1,
        type(uint104).max
      )
    );
    zap.zapIn(p);
  }

  /// @dev The swap's path runs from the current bin toward the farthest shape bin in its direction, capped at 64 bins
  ///      and flagged as truncated when the shape reaches farther; a shape behind the swap gives no path.
  function test_pathBins_directionAndCap() public {
    ZapBoundsHarness harness = new ZapBoundsHarness(address(factoryStub), address(weth));
    int256[] memory below = new int256[](3);
    (below[0], below[1], below[2]) = (-5, -4, -3);
    (int16[] memory path, bool truncated) = harness.pathBins(0, below, true);
    assertEq(path.length, 6, "down to the lowest shape bin");
    assertEq(path[0], 0, "current bin first");
    assertEq(path[5], -5, "last");
    assertFalse(truncated, "whole shape on the path");
    (path, truncated) = harness.pathBins(0, below, false);
    assertEq(path.length, 0, "shape behind");
    assertFalse(truncated, "nothing past an empty path");

    int256[] memory edge = new int256[](1);
    edge[0] = 63;
    (path, truncated) = harness.pathBins(0, edge, false);
    assertEq(path.length, 64, "shape bin at the cap");
    assertFalse(truncated, "shape bin is the last path bin");

    int256[] memory far = new int256[](2);
    (far[0], far[1]) = (100, 200);
    (path, truncated) = harness.pathBins(0, far, false);
    assertEq(path.length, 64, "capped");
    assertEq(path[63], 63, "last capped bin");
    assertTrue(truncated, "shape past the cap");
  }

  /// @dev The zap applies the adder's bin-position rules, with the same error data, to the same slot0.
  function testFuzz_binPositionBounds_matchAdder(int256 minBin, int256 maxBin, uint256 minPos, uint256 maxPos) public {
    (int16 curBinIdx, uint104 curPosInBin) = _curBin();
    int256 cur = curBinIdx;
    IMetricOmmPoolLiquidityAdder.BinPositionBounds memory b = IMetricOmmPoolLiquidityAdder.BinPositionBounds({
      minimalCurBin: int16(bound(minBin, cur - 2, cur + 2)),
      minimalPosition: uint104(bound(minPos, 0, uint256(curPosInBin) * 2)),
      maximalCurBin: int16(bound(maxBin, cur - 2, cur + 2)),
      maximalPosition: uint104(bound(maxPos, 0, uint256(curPosInBin) * 2))
    });
    AdderBoundsHarness adder = new AdderBoundsHarness(address(factoryStub), address(weth));
    ZapBoundsHarness zapHarness = new ZapBoundsHarness(address(factoryStub), address(weth));
    (bool adderOk, bytes memory adderErr) =
      address(adder).staticcall(abi.encodeCall(AdderBoundsHarness.validate, (address(pool), b)));
    (bool zapOk, bytes memory zapErr) =
      address(zapHarness).staticcall(abi.encodeCall(ZapBoundsHarness.validate, (address(pool), b)));
    assertEq(zapOk, adderOk, "outcome");
    assertEq(zapErr, adderErr, "error data");
  }

  // ============ Pool restrictions ============

  function test_zapIn_paused_revertsWhenSwapNeeded() public {
    vm.prank(address(factoryStub));
    pool.setPause(1);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 1 ether, 0, TOLERANCE_E6);
    vm.prank(alice);
    vm.expectRevert(IMetricOmmPoolActions.PoolPaused.selector);
    zap.zapIn(p);
  }

  function test_zapIn_paused_worksWithoutSwap() public {
    vm.prank(address(factoryStub));
    pool.setPause(1);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(2, 6, 1e18), 1 ether, 0, 0);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertEq(r.swapCount, 0, "no swap");
    _assertSettled(p, r);
  }

  // ============ Estimate ============

  function test_estimateZapSwap_matchesExecution() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    (bool swapNeeded, bool zeroForOne, uint256 amountIn) =
      zap.estimateZapSwap(_estimateParams(w, 10 ether, 0, TOLERANCE_E6, false));
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(_params(w, 10 ether, 0, TOLERANCE_E6));

    assertTrue(swapNeeded, "swap needed");
    assertTrue(zeroForOne, "sells token0");
    assertEq(r.swapCount, 1, "one swap");
    assertEq(int256(amountIn), -r.swapDelta0, "same amount");
  }

  function test_estimateZapSwap_noSwapForMatchingInput() public {
    (bool swapNeeded,, uint256 amountIn) =
      zap.estimateZapSwap(_estimateParams(_uniform(2, 6, 1e18), 1 ether, 0, TOLERANCE_E6, false));
    assertFalse(swapNeeded, "no swap");
    assertEq(amountIn, 0, "amount");
  }

  // ============ Validation ============

  function test_zapIn_unregisteredPool_reverts() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-1, 1, 1e18), 1 ether, 0, TOLERANCE_E6);
    p.pool = makeAddr("fakePool");
    vm.prank(alice);
    vm.expectRevert(abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.InvalidPool.selector, p.pool));
    zap.zapIn(p);
  }

  function test_zapIn_expiredDeadline_reverts() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-1, 1, 1e18), 1 ether, 0, TOLERANCE_E6);
    p.deadline = block.timestamp - 1;
    vm.prank(alice);
    vm.expectRevert(abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.DeadlineExpired.selector, p.deadline));
    zap.zapIn(p);
  }

  function test_zapIn_zeroAddressesAndInput_revert() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-1, 1, 1e18), 1 ether, 0, TOLERANCE_E6);
    p.owner = address(0);
    vm.prank(alice);
    vm.expectRevert(IMetricOmmPoolLiquidityZap.InvalidPositionOwner.selector);
    zap.zapIn(p);

    p.owner = alice;
    p.refundTo = address(0);
    vm.prank(alice);
    vm.expectRevert(IMetricOmmPoolLiquidityZap.InvalidRefundRecipient.selector);
    zap.zapIn(p);

    // A refund left on the zap outside a multicall could be swept by anyone.
    p.refundTo = address(zap);
    vm.prank(alice);
    vm.expectRevert(IMetricOmmPoolLiquidityZap.InvalidRefundRecipient.selector);
    zap.zapIn(p);

    p.refundTo = alice;
    p.amount0In = 0;
    vm.prank(alice);
    vm.expectRevert(IMetricOmmPoolLiquidityZap.ZeroInput.selector);
    zap.zapIn(p);
  }

  function test_zapIn_badWeights_revert() public {
    LiquidityDelta memory w = _uniform(-1, 1, 1e18);
    w.binIdxs[2] = -1;
    _expectWeightsRevert(w, abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.BinsNotSorted.selector));

    w = _uniform(-1, 1, 1e18);
    w.shares[1] = 0;
    _expectWeightsRevert(w, abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.ZeroWeight.selector));

    w = _uniform(-1, 1, 1e18);
    w.shares = new uint256[](2);
    _expectWeightsRevert(w, abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.LiquidityDeltaLengthMismatch.selector));

    w.binIdxs = new int256[](0);
    w.shares = new uint256[](0);
    _expectWeightsRevert(w, abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.EmptyLiquidityDelta.selector));

    w = _uniform(9, 10, 1e18);
    _expectWeightsRevert(w, abi.encodeWithSelector(IMetricOmmPoolActions.InvalidBinIndex.selector, int256(10)));

    // Weights may sum to 2^76 at most.
    w = _uniform(-1, 0, 2 ** 75);
    w.shares[1] = 2 ** 75 + 1;
    _expectWeightsRevert(w, abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.AmountTooLarge.selector));
    w = _uniform(-1, 0, 1);
    w.shares[0] = 2 ** 76 + 1;
    _expectWeightsRevert(w, abi.encodeWithSelector(IMetricOmmPoolLiquidityZap.AmountTooLarge.selector));
  }

  function test_zapIn_weightSumAtCap_accepted() public {
    LiquidityDelta memory w = _uniform(-1, 0, 2 ** 75);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 1 ether, 0, TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    _assertDustOrWithinTolerance(r);
    _assertSettled(p, r);
  }

  function test_callbacks_outsideZap_revert() public {
    vm.expectRevert(IMetricOmmPoolLiquidityZap.CallbackContextNotActive.selector);
    zap.metricOmmSwapCallback(1, -1, "");
    vm.expectRevert(IMetricOmmPoolLiquidityZap.CallbackContextNotActive.selector);
    zap.metricOmmModifyLiquidityCallback(1, 1, "");
  }

  function test_constructor_zeroFactory_reverts() public {
    vm.expectRevert(IMetricOmmPoolLiquidityZap.InvalidFactory.selector);
    new MetricOmmPoolLiquidityZap(address(0), address(weth));
  }

  // ============ Fuzz ============

  function testFuzz_zapIn_settlesWithDustOnly(
    uint256 amount0,
    uint256 amount1,
    int256 lower,
    int256 upper,
    uint256 seed
  ) public {
    lower = bound(lower, -8, 0);
    upper = bound(upper, 0, 8);
    // Up to half of the shape's depth (each seeded bin holds 100 token0 or 200k token1).
    uint256 bins = uint256(upper - lower + 1);
    amount0 = bound(amount0, 0, bins * 25 ether);
    amount1 = bound(amount1, 0, _t1(bins * 50_000));
    vm.assume(amount0 >= 0.01 ether || amount1 >= _t1(20));
    LiquidityDelta memory w = _uniform(lower, upper, 1e18);
    for (uint256 i; i < w.shares.length; i++) {
      w.shares[i] = bound(uint256(keccak256(abi.encode(seed, i))), 1e17, 1e19);
    }

    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, amount0, amount1, TOLERANCE_E6);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    _assertDustOrWithinTolerance(r);
    _assertSettled(p, r);
  }

  /// @dev Liquidity from 0.001 to 100 token0-equivalents per bin, a random position in bin 0, a random shape around
  ///      it, and inputs up to ten times the shape's value (so a shape bin can be far thinner than what goes into it)
  ///      and a quarter of the liquidity the swap can reach: the zap fits the shape within tolerance.
  function testFuzz_zapIn_unevenLiquidity_fitsShape(
    uint256 seed,
    uint256 position,
    uint256 amount0,
    uint256 amount1,
    int256 lower,
    int256 upper
  ) public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p =
      _unevenLiquidityScenario(seed, position, amount0, amount1, lower, upper, false);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    _assertSettled(p, r);
  }

  /// @dev As above with a quarter of the bins empty. An empty bin changes token without any swap, so when the right
  ///      swap would end inside one no swap fits and the zap may revert with `DeviationTooLarge`; nothing else fails.
  function testFuzz_zapIn_emptyBins_fitsOrRevertsSafely(
    uint256 seed,
    uint256 position,
    uint256 amount0,
    uint256 amount1,
    int256 lower,
    int256 upper
  ) public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p =
      _unevenLiquidityScenario(seed, position, amount0, amount1, lower, upper, true);
    vm.prank(alice);
    try zap.zapIn(p) returns (IMetricOmmPoolLiquidityZap.ZapInResult memory r) {
      assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
      _assertSettled(p, r);
    } catch (bytes memory reason) {
      assertEq(bytes4(reason), IMetricOmmPoolLiquidityZap.DeviationTooLarge.selector, "only a deviation miss");
    }
  }

  // ============ Gas ============

  /// @dev Budget for 11 bins into a new position, mock oracle: measured ~920k with the swap and ~575k without; with
  ///      `--isolate` every call pays cold access, ~730k without the swap.
  function test_gas_zapIn_elevenBins_withinBudget() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    IMetricOmmPoolLiquidityZap.ZapInParams memory withSwap = _params(w, 10 ether, 0, TOLERANCE_E6);
    vm.prank(alice);
    uint256 gasBefore = gasleft();
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = zap.zapIn(withSwap);
    assertLt(gasBefore - gasleft(), 1_000_000, "with swap");

    IMetricOmmPoolLiquidityZap.ZapInParams memory noSwap =
      _params(w, r.amount0Deposited, r.amount1Deposited, TOLERANCE_E6);
    noSwap.salt = 9;
    vm.prank(alice);
    gasBefore = gasleft();
    r = zap.zapIn(noSwap);
    assertLt(gasBefore - gasleft(), 800_000, "without swap");
    assertEq(r.swapCount, 0, "no swap");
  }

  // ============ Helpers ============

  /// @dev Rounding leftovers of token0: under one share's worth per bin plus the headroom, in wei.
  function _dust0() internal pure virtual returns (uint256) {
    return 1e6;
  }

  /// @dev Rounding leftovers of token1: one share is worth 2000 scaled units, so a few thousand wei per bin.
  function _dust1() internal pure virtual returns (uint256) {
    return 1e6;
  }

  /// @dev Leftovers are dust, unless no bin could absorb the excess: then its value share stays within tolerance
  ///      (1% slack for valuing at the oracle price rather than the pool mid).
  function _assertDustOrWithinTolerance(IMetricOmmPoolLiquidityZap.ZapInResult memory r) internal pure {
    if (r.refund0 <= _dust0() && r.refund1 <= _dust1()) return;
    uint256 refundValue = _valueInToken1(r.refund0, r.refund1);
    uint256 totalValue = _valueInToken1(r.amount0Deposited + r.refund0, r.amount1Deposited + r.refund1);
    assertLe(refundValue * 1e6 * 100, totalValue * TOLERANCE_E6 * 101, "refund within tolerance");
  }

  function _valueInToken1(uint256 amount0, uint256 amount1) internal pure returns (uint256) {
    return amount0 * PRICE * 10 ** _token1Decimals() / 1e18 + amount1;
  }

  /// @dev Whether the zap's first swap for a token1-only input moves the pool above `startBinIdx`.
  function _firstSwapCrosses(LiquidityDelta memory w, uint256 amount1, int16 startBinIdx) internal returns (bool) {
    (,, uint256 amountIn) = zap.estimateZapSwap(_estimateParams(w, 0, amount1, 0, false));
    uint256 snapshot = vm.snapshotState();
    _buyToken0(amountIn);
    (int16 curBinIdx,) = _curBin();
    vm.revertToState(snapshot);
    return curBinIdx > startBinIdx;
  }

  /// @dev Pool with liquidity from 0.001 to 100 token0-equivalents per bin (optionally a quarter of the bins other
  ///      than bin 0 empty), a random position in bin 0, a random shape around it with random weights, and inputs up
  ///      to ten times the shape's value and a quarter of the value on the thinner side of the current bin.
  function _unevenLiquidityScenario(
    uint256 seed,
    uint256 position,
    uint256 amount0,
    uint256 amount1,
    int256 lower,
    int256 upper,
    bool withEmptyBins
  ) internal returns (IMetricOmmPoolLiquidityZap.ZapInParams memory p) {
    uint256[] memory sharesPerBin = new uint256[](uint256(SEED_UPPER - SEED_LOWER + 1));
    for (uint256 i; i < sharesPerBin.length; i++) {
      uint256 magnitude = bound(uint256(keccak256(abi.encode(seed, "liquidity", i))), 0, 5);
      sharesPerBin[i] = bound(uint256(keccak256(abi.encode(seed, "shares", i))), 1e15, 1e16) * 10 ** magnitude;
      bool empty = uint256(keccak256(abi.encode(seed, "empty", i))) % 4 == 0;
      if (withEmptyBins && empty && SEED_LOWER + int256(i) != 0) sharesPerBin[i] = 0;
    }
    _reseed(sharesPerBin);
    (uint104 token0InBin0,,,,) = PoolStateLibrary._binState(address(pool), 0);
    uint256 buy = bound(position, 0, _token0InToken1(token0InBin0) * 9 / 10);
    if (buy >= _t1(1)) _buyToken0(buy);
    (int16 curBinIdx,) = _curBin();

    lower = bound(lower, SEED_LOWER + 2, curBinIdx);
    upper = bound(upper, curBinIdx, SEED_UPPER - 2);
    (uint256 below1, uint256 above0) = _liquidityAround(curBinIdx);
    uint256 cap1 = (below1 < _token0InToken1(above0) ? below1 : _token0InToken1(above0)) / 4;
    uint256 shapeCap1 = _valueInBins(lower, upper) * 10;
    if (shapeCap1 < cap1) cap1 = shapeCap1;
    amount1 = bound(amount1, 0, cap1);
    amount0 = bound(amount0, 0, cap1 * 1e18 / _token0InToken1(1e18));
    vm.assume(_token0InToken1(amount0) + amount1 >= _t1(20));

    LiquidityDelta memory w = _uniform(lower, upper, 1e18);
    for (uint256 i; i < w.shares.length; i++) {
      w.shares[i] = bound(uint256(keccak256(abi.encode(seed, "weight", i))), 1e17, 1e19);
    }
    p = _params(w, amount0, amount1, TOLERANCE_E6);
  }

  /// @dev Native token1 in the seeded bins below `curBinIdx` and native token0 above it.
  function _liquidityAround(int16 curBinIdx) internal view returns (uint256 below1, uint256 above0) {
    (uint256 scale0, uint256 scale1) = _getScaleMultipliers(address(weth), address(token1));
    for (int256 bin = SEED_LOWER; bin <= SEED_UPPER; bin++) {
      (uint104 token0Balance, uint104 token1Balance,,,) = PoolStateLibrary._binState(address(pool), int16(bin));
      if (bin < curBinIdx) below1 += token1Balance / scale1;
      if (bin > curBinIdx) above0 += token0Balance / scale0;
    }
  }

  /// @dev Native token1 value of bins `lower..upper` at the deploy price.
  function _valueInBins(int256 lower, int256 upper) internal view returns (uint256 value1) {
    (uint256 scale0, uint256 scale1) = _getScaleMultipliers(address(weth), address(token1));
    for (int256 bin = lower; bin <= upper; bin++) {
      (uint104 token0Balance, uint104 token1Balance,,,) = PoolStateLibrary._binState(address(pool), int16(bin));
      value1 += _token0InToken1(token0Balance / scale0) + token1Balance / scale1;
    }
  }

  /// @dev Native token1 worth `amount0` native token0 at the deploy price.
  function _token0InToken1(uint256 amount0) internal pure returns (uint256) {
    return amount0 * PRICE * 10 ** _token1Decimals() / 1e18;
  }

  /// @dev Seed shares per bin: 100e18 everywhere, `thinShares` in bins `thinLower..thinUpper`.
  function _seedWithThinBins(int256 thinLower, int256 thinUpper, uint256 thinShares)
    internal
    pure
    returns (uint256[] memory sharesPerBin)
  {
    sharesPerBin = new uint256[](uint256(SEED_UPPER - SEED_LOWER + 1));
    for (uint256 i; i < sharesPerBin.length; i++) {
      int256 bin = SEED_LOWER + int256(i);
      sharesPerBin[i] = bin >= thinLower && bin <= thinUpper ? thinShares : 100e18;
    }
  }

  /// @dev Buys token0 from bin 0 until about `token0Left` remains in it.
  function _moveNearUpperEdgeOfBin0(uint256 token0Left) internal {
    for (uint256 k; k < 40; k++) {
      (uint104 token0Balance,,,,) = PoolStateLibrary._binState(address(pool), 0);
      if (token0Balance <= token0Left * 101 / 100) break;
      _buyToken0((uint256(token0Balance) - token0Left) * PRICE / 2 * 10 ** _token1Decimals() / 1e18 + 1);
    }
    (int16 curBinIdx,) = _curBin();
    assertEq(curBinIdx, 0, "still in bin 0");
  }

  /// @dev Calls into the pool's `swap`, reverted ones included.
  function _swapCalls(VmSafe.AccountAccess[] memory accesses) internal view returns (uint256 count) {
    for (uint256 i; i < accesses.length; i++) {
      VmSafe.AccountAccess memory a = accesses[i];
      if (
        a.account == address(pool) && a.kind == VmSafe.AccountAccessKind.Call && a.data.length >= 4
          && bytes4(a.data) == IMetricOmmPoolActions.swap.selector
      ) count++;
    }
  }

  function _expectWeightsRevert(LiquidityDelta memory w, bytes memory err) internal {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 1 ether, 0, TOLERANCE_E6);
    vm.prank(alice);
    vm.expectRevert(err);
    zap.zapIn(p);
  }

  // ============ Refund and scale limits (Sherlock #21) ============

  function test_zapIn_refundLimit_swapsUntilWithin() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(0, 0, 1e18), 2 ether, _t1(1000), 1e6);
    uint256 snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory loose = _zap(p);
    vm.revertToState(snapshot);
    assertEq(loose.swapCount, 0, "any deviation passes without the limit");
    assertGt(_valueInToken1(loose.refund0, loose.refund1), _t1(1), "excess refunded without the limit");

    p.maxRefundValue = _t1(1);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertGt(r.swapCount, 0, "swapped for the refund limit");
    assertLe(_valueInToken1(r.refund0, r.refund1), _t1(1), "refund within the limit");
    _assertSettled(p, r);
  }

  function test_zapIn_refundAboveLimit_reverts() public {
    (uint128 sellPriceX64,) = pool.getSellAndBuyPrices();
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(0, 0, 1e18), 2 ether, _t1(1000), 1e6);
    p.maxRefundValue = _t1(1);
    p.minSellPriceX64 = sellPriceX64 - sellPriceX64 / 1e6;
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.RefundTooLarge.selector);
    zap.zapIn(p);
  }

  function test_zapIn_scaleDiffLimit_swapsUntilWithin() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-2, 2, 1e18), 10 ether, _t1(5000), 1e6);
    uint256 snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory loose = _zap(p);
    vm.revertToState(snapshot);
    assertEq(loose.swapCount, 0, "any deviation passes without the limit");
    assertGt(_scaleDiffE6(loose.shares), 100_000, "groups tilted without the limit");

    p.maxScaleDiffE6 = 1000;
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    assertGt(r.swapCount, 0, "swapped for the scale limit");
    assertLe(_scaleDiffE6(r.shares), 1000, "groups within the limit");
    _assertSettled(p, r);
  }

  function test_zapIn_scaleDiffAboveLimit_reverts() public {
    (uint128 sellPriceX64,) = pool.getSellAndBuyPrices();
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-2, 2, 1e18), 10 ether, _t1(5000), 1e6);
    p.maxScaleDiffE6 = 1000;
    p.minSellPriceX64 = sellPriceX64 - sellPriceX64 / 1e6;
    vm.prank(alice);
    vm.expectPartialRevert(IMetricOmmPoolLiquidityZap.ScaleDiffTooLarge.selector);
    zap.zapIn(p);
  }

  /// @dev Difference between the lower group's (first entry) and the upper group's (last entry) shares per unit of
  ///      equal weight, relative to the smaller, in 1e6 units.
  function _scaleDiffE6(uint256[] memory shares) internal pure returns (uint256) {
    uint256 a = shares[0];
    uint256 b = shares[shares.length - 1];
    (uint256 high, uint256 low) = a > b ? (a, b) : (b, a);
    return (high - low) * 1e6 / low;
  }

  // ============ Value weights (Sherlock #17) ============

  function test_zapIn_valueWeights_placeEqualValuePerBin() public {
    // Round trips through bins -3..3 leave LP fees in them and flip their token mix, so their values per share differ.
    for (uint256 k; k < 3; k++) {
      _buyToken0(_t1(1_000_000));
      _sellToken0(500 ether);
    }
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-3, 3, 1e18), 20 ether, _t1(40_000), 100);
    uint256 snapshot = vm.snapshotState();
    IMetricOmmPoolLiquidityZap.ZapInResult memory byShares = _zap(p);
    uint256 shareSpread = _valueSpreadE6(p, byShares);
    vm.revertToState(snapshot);

    p.valueWeights = true;
    IMetricOmmPoolLiquidityZap.ZapInResult memory byValue = _zap(p);
    uint256 valueSpread = _valueSpreadE6(p, byValue);
    assertGt(shareSpread, 1000, "share weights place unequal value");
    assertLe(valueSpread, 300, "value weights place equal value");
    assertLe(byValue.deviationE6, 100, "deviation");
    _assertSettled(p, byValue);
  }

  /// @dev Spread of the position's value across the shape's bins at the mid price, `(max - min) / min` in 1e6 units.
  function _valueSpreadE6(
    IMetricOmmPoolLiquidityZap.ZapInParams memory p,
    IMetricOmmPoolLiquidityZap.ZapInResult memory r
  ) internal returns (uint256) {
    (uint128 sell, uint128 buy) = pool.getSellAndBuyPrices();
    uint256 mid = (uint256(sell) + uint256(buy)) / 2;
    uint256 low = type(uint256).max;
    uint256 high;
    for (uint256 i; i < p.weights.binIdxs.length; i++) {
      int16 bin = int16(p.weights.binIdxs[i]);
      (uint104 t0, uint104 t1,,,) = PoolStateLibrary._binState(address(pool), bin);
      uint256 value =
        Math.mulDiv(r.shares[i], Math.mulDiv(t0, mid, Q64) + t1, PoolStateLibrary._binTotalShares(address(pool), bin));
      if (value < low) low = value;
      if (value > high) high = value;
    }
    return (high - low) * 1e6 / low;
  }

  // ============ Swap sizing across bins (Sherlock #18) ============

  function test_zapIn_sellAcrossBins_oneSwapAtZeroTolerance() public {
    _assertOneSwapAcrossBins(_params(_uniform(-5, 5, 1e18), 1000 ether, 0, 0), true);
  }

  function test_zapIn_buyAcrossBins_oneSwapAtZeroTolerance() public {
    _assertOneSwapAcrossBins(_params(_uniform(-5, 5, 1e18), 0, _t1(2_000_000), 0), false);
  }

  function test_zapIn_acrossBinsWithOwnFees_oneSwapWithinTenPpm() public {
    vm.startPrank(address(factoryStub));
    pool.setPoolFees(PROTOCOL_FEE + ADMIN_FEE, 300);
    for (int16 bin = -8; bin <= 8; bin++) {
      // forge-lint: disable-next-line(unsafe-typecast)
      uint16 fee = uint16(uint256(int256(bin + 9)) * 150);
      pool.setBinAdditionalFees(bin, fee, 1500 - fee / 2);
    }
    vm.stopPrank();
    // The oracle's base fee is not readable outside a swap, so where bins' added fees differ the first swap is off by
    // about `baseFee * addFeeDifference` (here about 1 ppm of its size).
    _assertOneSwapAcrossBins(_params(_uniform(-5, 5, 1e18), 1000 ether, 0, 10), true);
    _assertOneSwapAcrossBins(_params(_uniform(-3, 7, 1e18), 0, _t1(2_000_000), 10), false);
  }

  /// @dev The zap's first swap crosses at least three bins and lands the deposit on the shape within `maxDeviationE6`.
  function _assertOneSwapAcrossBins(IMetricOmmPoolLiquidityZap.ZapInParams memory p, bool sells) internal {
    (int16 startBin,) = _curBin();
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);
    (int16 endBin,) = _curBin();
    assertGe(sells ? startBin - endBin : endBin - startBin, 3, "swap crossed bins");
    assertEq(r.swapCount, 1, "one swap");
    assertLe(r.deviationE6, p.maxDeviationE6, "deviation");
    _assertSettled(p, r);
  }
}

/// @notice Same scenarios with a 6-decimal token1, so native and scaled units differ.
contract MetricOmmPoolLiquidityZapSixDecimalsTest is MetricOmmPoolLiquidityZapTest {
  function _token1Decimals() internal pure override returns (uint8) {
    return 6;
  }

  function _dust1() internal pure override returns (uint256) {
    return 3;
  }
}

contract AdderBoundsHarness is MetricOmmPoolLiquidityAdder {
  constructor(address factory, address weth) MetricOmmPoolLiquidityAdder(factory, weth) {}

  function validate(address pool, IMetricOmmPoolLiquidityAdder.BinPositionBounds calldata bounds) external view {
    _validateBinAndBinPosition(pool, bounds);
  }
}

contract ZapBoundsHarness is MetricOmmPoolLiquidityZap {
  constructor(address factory, address weth) MetricOmmPoolLiquidityZap(factory, weth) {}

  function pathBins(int256 current, int256[] calldata binIdxs, bool zeroForOne)
    external
    pure
    returns (int16[] memory bins, bool truncated)
  {
    return _pathBins(current, binIdxs, zeroForOne);
  }

  function validate(address pool, IMetricOmmPoolLiquidityAdder.BinPositionBounds calldata bounds) external view {
    (, int16 curBinIdx, uint104 curPosInBin,,,,) = PoolStateLibrary._slot0(pool);
    _validateBinPosition(curBinIdx, curPosInBin, bounds);
  }
}
