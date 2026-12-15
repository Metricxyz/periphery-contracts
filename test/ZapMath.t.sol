// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ZapMath} from "../contracts/libraries/ZapMath.sol";

contract ZapMathTest is Test {
  uint256 internal constant Q64 = 2 ** 64;
  uint256 internal constant MAX_POSITION = type(uint104).max;

  // ============ Composition ============

  function test_binComposition_usesBalancesWhenBinHasShares() public pure {
    ZapMath.BinComposition memory c = ZapMath.binComposition(5, 7, 11, 3, 0, 0, 1e18, 2e18);
    assertEq(c.num0, 5);
    assertEq(c.num1, 7);
    assertEq(c.den, 11);
  }

  function test_binComposition_emptyBinsFollowLiquidityLib() public pure {
    uint256 pos = MAX_POSITION / 3;
    ZapMath.BinComposition memory below = ZapMath.binComposition(0, 0, 0, -1, 0, pos, 1e18, 2e18);
    assertEq(below.num0, 0);
    assertEq(below.num1, 2e18);
    assertEq(below.den, 1e18);

    ZapMath.BinComposition memory above = ZapMath.binComposition(0, 0, 0, 1, 0, pos, 1e18, 2e18);
    assertEq(above.num0, 1e18);
    assertEq(above.num1, 0);

    ZapMath.BinComposition memory current = ZapMath.binComposition(0, 0, 0, 0, 0, pos, 1e18, 2e18);
    assertEq(current.num0, (MAX_POSITION - pos) * 1e18);
    assertEq(current.num1, pos * 2e18);
    assertEq(current.den, MAX_POSITION * 1e18);
  }

  // ============ Solve ============

  function test_solve_twoScalesSpendBothBalances() public pure {
    // Lower group: current bin with token0 and token1; upper group: token0 wing.
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 3000 * Q64, upperNeed0: 2 * Q64, upperNeed1: 0});
    ZapMath.Scales memory scales = ZapMath.solve(needs, 10e18, 6000e18, 64);

    assertEq(scales.mode, ZapMath.MODE_TWO_SCALES);
    assertApproxEqAbs(
      Math.mulDiv(1, scales.lowerSharesPerWeightNum, scales.lowerSharesPerWeightDen), 2e18, 1, "lower scale"
    );
    assertApproxEqAbs(
      Math.mulDiv(1, scales.upperSharesPerWeightNum, scales.upperSharesPerWeightDen), 4e18, 1, "upper scale"
    );
  }

  function test_solve_fallsBackToOneScaleWithoutWing() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 2000 * Q64, upperNeed0: 0, upperNeed1: 0});
    ZapMath.Scales memory scales = ZapMath.solve(needs, 2, 2000, 64);

    assertEq(scales.mode, ZapMath.MODE_TOKEN1_BINDS);
    assertEq(
      Math.mulDiv(1e18, scales.lowerSharesPerWeightNum, scales.lowerSharesPerWeightDen),
      1e18,
      "token1 binds at one share per weight"
    );
  }

  function test_solve_fallsBackWhenRatioOutsideGroups() public pure {
    // Token1 excess beyond what the lower group alone can take: the upper scale would be negative.
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 2000 * Q64, upperNeed0: 1 * Q64, upperNeed1: 0});
    ZapMath.Scales memory scales = ZapMath.solve(needs, 1e18, 4000e18, 64);
    assertEq(scales.mode, ZapMath.MODE_TOKEN0_BINDS);
  }

  function testFuzz_solve_neverOverspends(
    uint256 lowerNeed0,
    uint256 lowerNeed1,
    uint256 upperNeed0,
    uint256 upperNeed1,
    uint256 spendable0,
    uint256 spendable1
  ) public pure {
    lowerNeed0 = bound(lowerNeed0, 0, 2 ** 120);
    lowerNeed1 = bound(lowerNeed1, 0, 2 ** 120);
    upperNeed0 = bound(upperNeed0, 0, 2 ** 120);
    upperNeed1 = bound(upperNeed1, 0, 2 ** 120);
    spendable0 = bound(spendable0, 0, 2 ** 120);
    spendable1 = bound(spendable1, 0, 2 ** 120);
    vm.assume(lowerNeed0 + upperNeed0 != 0 || lowerNeed1 + upperNeed1 != 0);
    ZapMath.GroupNeeds memory needs = ZapMath.GroupNeeds({
      lowerNeed0: lowerNeed0, lowerNeed1: lowerNeed1, upperNeed0: upperNeed0, upperNeed1: upperNeed1
    });
    ZapMath.Scales memory scales = ZapMath.solve(needs, spendable0, spendable1, 64);

    // Requirements in Q64 units, rounded up here; the solve itself never exceeds the balances.
    uint256 need0 = Math.mulDiv(
      scales.lowerSharesPerWeightNum, lowerNeed0, scales.lowerSharesPerWeightDen, Math.Rounding.Ceil
    ) + Math.mulDiv(scales.upperSharesPerWeightNum, upperNeed0, scales.upperSharesPerWeightDen, Math.Rounding.Ceil);
    uint256 need1 = Math.mulDiv(
      scales.lowerSharesPerWeightNum, lowerNeed1, scales.lowerSharesPerWeightDen, Math.Rounding.Ceil
    ) + Math.mulDiv(scales.upperSharesPerWeightNum, upperNeed1, scales.upperSharesPerWeightDen, Math.Rounding.Ceil);
    assertLe(need0, (spendable0 << 64) + 2, "token0");
    assertLe(need1, (spendable1 << 64) + 2, "token1");
  }

  // ============ Balanced shares ============

  function test_balancedShares_matchSolveAtShapeRatio() public pure {
    // Shape needs 3 token0 and 3000 token1 per unit of weight; inputs in exactly that ratio.
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 3000 * Q64, upperNeed0: 2 * Q64, upperNeed1: 0});
    ZapMath.Scales memory scales = ZapMath.solve(needs, 3e18, 3000e18, 64);
    uint256 solved = ZapMath.sharesFor(scales, 5, true);
    assertApproxEqAbs(ZapMath.balancedShares(needs, 3e18, 3000e18, 1000 * Q64, 64, 5), solved, 5, "same as solve");
    assertApproxEqAbs(solved, 5e18, 5, "shares");
  }

  function test_balancedShares_valueEitherToken() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 3000 * Q64, upperNeed0: 2 * Q64, upperNeed1: 0});
    // 6 token0 at 1000 is worth the 6000 token1 one unit of weight needs.
    assertEq(ZapMath.balancedShares(needs, 6e18, 0, 1000 * Q64, 64, 3), 3e18, "token0 only");
    assertEq(ZapMath.balancedShares(needs, 0, 6000e18, 1000 * Q64, 64, 3), 3e18, "token1 only");
  }

  function test_balancedShares_hugeRequirementsShiftedWithoutOverflow() public pure {
    // Requirements of 2^251 are shifted by 124 bits, more than the 64-bit precision.
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 2 ** 250, lowerNeed1: 0, upperNeed0: 2 ** 250, upperNeed1: 0});
    assertEq(ZapMath.balancedShares(needs, 2 ** 127, 0, Q64, 64, 2 ** 76), 2 ** 16);
    assertGt(ZapMath.balancedShares(needs, type(uint128).max, type(uint128).max, type(uint128).max, 64, 2 ** 76), 0);
  }

  function test_balancedShares_noRequirementsIsZero() public pure {
    ZapMath.GroupNeeds memory needs;
    assertEq(ZapMath.balancedShares(needs, 1e18, 1e18, Q64, 64, 1), 0);
  }

  // ============ Deviation ============

  function test_deviation_isValueWeighted() public pure {
    // Bin A: 2000 token1 per share; bin B: 1 token0 per share. Bin B gets 1.1x the shares its weight asks for.
    ZapMath.BinComposition[] memory c = _twoBins(ZapMath.BinComposition(0, 2000, 1), ZapMath.BinComposition(1, 0, 1));
    uint256[] memory w = _pair(1e18, 1e18);
    uint256[] memory sh = _pair(10e18, 11e18);

    // At 2000 both bins are worth the same per share: requested 1/2 in A, deposited 20000/42000.
    assertEq(_dev(c, w, sh, 11e18, 20_000e18, 2000 * Q64), 23_809);
    // At 4000 bin B is worth twice as much: requested 1/3 in A, deposited 20000/64000.
    assertEq(_dev(c, w, sh, 11e18, 20_000e18, 4000 * Q64), 20_833);
  }

  function test_deviation_matchingShapeIsZero() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(ZapMath.BinComposition(0, 2000, 1), ZapMath.BinComposition(1, 0, 1));
    assertEq(_dev(c, _pair(1e18, 3e18), _pair(7e18, 21e18), 21e18, 14_000e18, 2000 * Q64), 0);
  }

  function test_deviation_countsRefund() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(ZapMath.BinComposition(0, 2000, 1), ZapMath.BinComposition(1, 0, 1));
    // The shape is exact, but a third of the input value (10 token0) stays unspent.
    assertEq(_dev(c, _pair(1e18, 1e18), _pair(10e18, 10e18), 20e18, 20_000e18, 2000 * Q64), 333_333);
  }

  function test_deviation_allRefundedIsFull() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(ZapMath.BinComposition(0, 2000, 1), ZapMath.BinComposition(1, 0, 1));
    assertEq(_dev(c, _pair(1e18, 1e18), _pair(0, 0), 1e18, 1e18, 2000 * Q64), 1e6);
  }

  /// @dev The deviation reflects integer shares. With one whole token per share, scales of 1.7 floor to shares
  ///      [1, 1, 3] for weights [1, 1, 2]: a value split of 20/20/60 against the requested 25/25/50, plus a refund.
  function test_deviation_coarseSharesCountRounding() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](3);
    c[0] = ZapMath.binComposition(0, 0, 0, -1, 0, 0, 1e36, 1e36);
    c[1] = ZapMath.binComposition(0, 0, 0, 1, 0, 0, 1e36, 1e36);
    c[2] = ZapMath.binComposition(0, 0, 0, 2, 0, 0, 1e36, 1e36);
    uint256[] memory w = new uint256[](3);
    (w[0], w[1], w[2]) = (1, 1, 2);
    uint256[] memory sh = new uint256[](3);
    (sh[0], sh[1], sh[2]) = (1, 1, 3);

    // Inputs spent exactly: the rounding alone is a 10% deviation.
    assertEq(_dev(c, w, sh, 4e18, 1e18, Q64), 100_000);

    // The solve on inputs 5.1e18+3 / 1.7e18+3 gives those shares and leaves a large refund on top.
    (ZapMath.GroupNeeds memory needs, uint256 precision) = _needs(w, c, 1);
    ZapMath.Scales memory scales = ZapMath.solve(needs, 5.1e18, 1.7e18, precision);
    assertEq(ZapMath.sharesFor(scales, 1, true), 1);
    assertEq(ZapMath.sharesFor(scales, 1, false), 1);
    assertEq(ZapMath.sharesFor(scales, 2, false), 3);
    assertGt(_dev(c, w, sh, 5.1e18 + 3, 1.7e18 + 3, Q64), 100_000);
  }

  /// @dev Large weights with dense bins and a high price stay inside 256 bits.
  function test_deviation_largeWeightsDenseBinsHighPrice() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(
      ZapMath.binComposition(0, 0, 0, -1, 0, 0, 1e36, 1e36), ZapMath.binComposition(0, 0, 0, 1, 0, 0, 1e36, 1e36)
    );
    uint256[] memory w = _pair(2 ** 95, 2 ** 95);
    (ZapMath.GroupNeeds memory needs, uint256 precision) = _needs(w, c, 1);
    ZapMath.Scales memory scales = ZapMath.solve(needs, 1e18, 1e18, precision);
    uint256[] memory sh = _pair(ZapMath.sharesFor(scales, w[0], true), ZapMath.sharesFor(scales, w[1], false));
    assertEq(sh[0], 1);
    assertEq(sh[1], 1);
    assertEq(_dev(c, w, sh, 1e18 + 2, 1e18 + 2, 1e12 * Q64), 0);
  }

  /// @dev Bin values keep fractional precision: 3e6 scaled token0 at a price of 1e-6, worth about 3 scaled token1, still
  ///      measures as a near-exact deposit.
  function test_deviation_tinyValuesKeepPrecision() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(ZapMath.BinComposition(1, 0, 1), ZapMath.BinComposition(1, 0, 1));
    assertEq(_dev(c, _pair(1, 2), _pair(1_000_000, 2_000_000), 3_000_003, 0, Q64 / 1e6), 0);
  }

  /// @dev The distance is exact over a common denominator and rounded once. Exact value here:
  ///      (3*7 + |1285713*7 - 3*3e6| + |1714284*7 - 4*3e6|) / (2 * 3e6 * 7) = 42 / 42e6, i.e. 1 ppm.
  function test_deviation_exactAtOnePpm() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(ZapMath.BinComposition(1, 0, 1), ZapMath.BinComposition(1, 0, 1));
    assertEq(_dev(c, _pair(3, 4), _pair(1_285_713, 1_714_284), 3_000_000, 0, Q64), 1);
    // Everything refunded is exactly 100%.
    assertEq(_dev(c, _pair(3, 4), _pair(0, 0), 3_000_000, 0, Q64), 1e6);
  }

  /// @dev Prices below 2^96 value exactly in Q64, so a deposit at a tiny price keeps its value: 1e9 token0 at
  ///      priceX64 = 1 with 1 refunded is about 1 ppb.
  function test_deviation_tinyPriceKeepsValue() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](1);
    c[0] = ZapMath.BinComposition(1, 0, 1);
    uint256[] memory w = new uint256[](1);
    w[0] = 1;
    uint256[] memory sh = new uint256[](1);
    sh[0] = 1_000_000_000;
    assertEq(_dev(c, w, sh, 1_000_000_001, 0, 1), 0);
  }

  /// @dev At the 2^76 weight cap, with a single share holding a bin's maximum balance, the whole chain stays inside
  ///      256 bits.
  function test_capWeightAndFullestShareDoNotOverflow() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](1);
    c[0] = ZapMath.binComposition(0, type(uint104).max, 1, -1, 0, 0, 1e18, 1e18);
    uint256[] memory w = new uint256[](1);
    w[0] = 2 ** 76;
    (uint256[] memory need0, uint256[] memory need1, uint256 precision) = ZapMath.binNeeds(w, c);
    assertLt(need1[0], 2 ** 244);

    ZapMath.Scales memory scales = ZapMath.solve(ZapMath.groupNeeds(need0, need1, 1), 0, type(uint128).max, precision);
    uint256[] memory sh = new uint256[](1);
    sh[0] = ZapMath.sharesFor(scales, w[0], true);
    assertGt(sh[0], 0);
    (uint256 deviation,,) = ZapMath.deviationE6(c, need0, need1, sh, 0, type(uint128).max, type(uint128).max);
    assertLe(deviation, 1);
  }

  /// @dev Adaptive precision keeps a tiny-weight bin's requested value exact at a huge price (weights 2^76 - 1 : 1,
  ///      minimum densities, price 2^63): the exact deviation is 12.2 ppm.
  function test_deviation_tinyWeightBinAtHugePrice() public pure {
    ZapMath.BinComposition[] memory c =
      _twoBins(ZapMath.binComposition(0, 0, 0, -1, 0, 0, 1, 1), ZapMath.binComposition(0, 0, 0, 1, 0, 0, 1, 1));
    uint256[] memory w = _pair(2 ** 76 - 1, 1);
    uint256 a0 = 110_000_002;
    uint256 a1 = (2 ** 76 - 1) * 1e8 + 2;
    (ZapMath.GroupNeeds memory needs, uint256 precision) = _needs(w, c, 1);
    ZapMath.Scales memory scales = ZapMath.solve(needs, a0 - 2, a1 - 2, precision);
    uint256[] memory sh = _pair(ZapMath.sharesFor(scales, w[0], true), ZapMath.sharesFor(scales, w[1], false));
    assertEq(_dev(c, w, sh, a0, a1, 2 ** 127), 12);
  }

  // ============ Swap estimate ============

  function test_swapAmount_sellsExcessToken0() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 2000 * Q64, upperNeed0: 1 * Q64, upperNeed1: 0});
    (bool zeroForOne, uint256 amountIn) = _swapWithoutPath(needs, 10e18, 0, 2000 * Q64);
    assertTrue(zeroForOne);
    // Shape needs 2 token0 : 2000 token1, i.e. two thirds of the value in token0: sell a third.
    assertApproxEqRel(amountIn, uint256(10e18) / 3, 1e12);
  }

  function test_swapAmount_buysWithExcessToken1() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 2000 * Q64, upperNeed0: 1 * Q64, upperNeed1: 0});
    (bool zeroForOne, uint256 amountIn) = _swapWithoutPath(needs, 0, 40_000e18, 2000 * Q64);
    assertFalse(zeroForOne);
    assertApproxEqRel(amountIn, uint256(80_000e18) / 3, 1e12);
  }

  /// @dev Selling token0 into the current bin turns part of the bin's token1 requirement into token0, so less needs
  ///      selling than with the shape held fixed.
  function test_swapAmount_currentBinShiftShrinksSwap() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 2000 * Q64, upperNeed0: 1 * Q64, upperNeed1: 0});
    (, uint256 withoutShift) = _swapWithoutPath(needs, 10e18, 0, 2000 * Q64);
    uint256 withShift = _flatSwapAmount(needs, _one(200_000e18), _one(2000 * Q64), 10e18, 0, 2000 * Q64, true, false);
    assertLt(withShift, withoutShift);
  }

  /// @dev At price 1: the current bin holds 9 token0 and 991 token1, the next bin only 2 token0,
  ///      the one after 1000 token0; equal weights on all three and 21 token1 in. The swap ends inside the thin bin:
  ///      9 from the current bin, then 5/9 of the thin bin's 2 token0.
  function test_swapAmount_stopsInsideThinBinOnPath() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](3);
    c[0] = ZapMath.binComposition(9e18, 991e18, 1000e18, 0, 0, 0, 1e18, 1e18);
    c[1] = ZapMath.binComposition(2e18, 0, 2e18, 1, 0, 0, 1e18, 1e18);
    c[2] = ZapMath.binComposition(1000e18, 0, 1000e18, 2, 0, 0, 1e18, 1e18);
    uint256[] memory w = new uint256[](3);
    (w[0], w[1], w[2]) = (1e18, 1e18, 1e18);
    (uint256[] memory need0, uint256[] memory need1,) = ZapMath.binNeeds(w, c);
    ZapMath.GroupNeeds memory needs = ZapMath.groupNeeds(need0, need1, 1);

    (bool needed, bool zeroForOne) = ZapMath.swapDirection(needs, 0, 21e18);
    assertTrue(needed);
    assertFalse(zeroForOne);
    uint256[] memory balances = new uint256[](3);
    (balances[0], balances[1], balances[2]) = (9e18, 2e18, 1000e18);
    uint256 amountIn = _flatSwapAmount(needs, balances, need0, 0, 21e18, Q64, false, false);
    assertApproxEqRel(amountIn, 9e18 + uint256(10e18) / 9, 1e12);
  }

  /// @dev At price 1: a shape of two bins holding 20 token0 each above a current bin with 1
  ///      token0 left; 60 token1 in. Buying token0 turns the shape's bins into token1 bins, so the swap ends inside
  ///      the second one, at 24.6 rather than all 60.
  function test_swapAmount_oneSidedShapeOverThinBins() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(
      ZapMath.binComposition(20e18, 0, 20e18, 1, 0, 0, 1e18, 1e18),
      ZapMath.binComposition(20e18, 0, 20e18, 2, 0, 0, 1e18, 1e18)
    );
    (uint256[] memory need0, uint256[] memory need1,) = ZapMath.binNeeds(_pair(1e18, 1e18), c);
    ZapMath.GroupNeeds memory needs = ZapMath.groupNeeds(need0, need1, 0);

    uint256[] memory balances = new uint256[](3);
    (balances[0], balances[1], balances[2]) = (1e18, 20e18, 20e18);
    uint256[] memory pathNeeds = new uint256[](3);
    (pathNeeds[1], pathNeeds[2]) = (need0[0], need0[1]);
    uint256 amountIn = _flatSwapAmount(needs, balances, pathNeeds, 0, 60e18, Q64, false, false);
    assertApproxEqRel(amountIn, 24.6e18, 1e12);
  }

  /// @dev An empty shape bin changes token without any swap. When that change alone covers what is left to buy, the
  ///      swap stops before the bin: here after the current bin's 0.5 token0.
  function test_swapAmount_stopsBeforeEmptyShapeBin() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(
      ZapMath.binComposition(0.5e18, 999.5e18, 1000e18, 0, 0, 0, 1e18, 1e18),
      ZapMath.binComposition(0, 0, 0, 1, 0, 0, 1e18, 1e18)
    );
    (uint256[] memory need0, uint256[] memory need1,) = ZapMath.binNeeds(_pair(1e18, 1e18), c);
    ZapMath.GroupNeeds memory needs = ZapMath.groupNeeds(need0, need1, 1);

    uint256 amountIn = _flatSwapAmount(needs, _pair(0.5e18, 0), need0, 0, 10e18, Q64, false, false);
    assertEq(amountIn, 0.5e18);
  }

  /// @dev The same thin-bin shape with a path that stops at the current bin: a truncated path ends the swap at the
  ///      current bin's 1 token0, while a complete one buys the rest as if the shape bins never changed.
  function test_swapAmount_truncatedPathEndsAtLastPathBin() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(
      ZapMath.binComposition(20e18, 0, 20e18, 1, 0, 0, 1e18, 1e18),
      ZapMath.binComposition(20e18, 0, 20e18, 2, 0, 0, 1e18, 1e18)
    );
    (uint256[] memory need0, uint256[] memory need1,) = ZapMath.binNeeds(_pair(1e18, 1e18), c);
    ZapMath.GroupNeeds memory needs = ZapMath.groupNeeds(need0, need1, 0);

    uint256[] memory path = _one(1e18);
    uint256[] memory pathNeeds = new uint256[](1);
    assertEq(_flatSwapAmount(needs, path, pathNeeds, 0, 60e18, Q64, false, true), 1e18, "truncated");
    assertApproxEqRel(_flatSwapAmount(needs, path, pathNeeds, 0, 60e18, Q64, false, false), 60e18, 1e12, "complete");
  }

  /// @dev Bin balances at the pool cap, requirements near `2^243`, inputs near `2^128` and a huge price do not overflow.
  function test_swapAmount_extremePathDoesNotOverflow() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 2 ** 243, lowerNeed1: 2 ** 243, upperNeed0: 2 ** 243, upperNeed1: 0});
    uint256[] memory balances = new uint256[](2);
    (balances[0], balances[1]) = (type(uint104).max, type(uint104).max);
    uint256 amountIn = _flatSwapAmount(
      needs, balances, _pair(2 ** 243, 2 ** 243), 0, type(uint128).max, type(uint128).max, false, false
    );
    assertLe(amountIn, type(uint128).max);
    amountIn = _flatSwapAmount(needs, balances, _pair(2 ** 243, 0), type(uint128).max, 0, 2, true, false);
    assertLe(amountIn, type(uint128).max);
  }

  /// @dev At a price of 2^63 with N0/N1 = 1e-19, the price-weighted ratio p*N0/N1 = 0.92 keeps its value, so the
  ///      swap sells about 52% of the input.
  function test_swapAmount_hugePriceKeepsPriceTerm() public pure {
    ZapMath.BinComposition[] memory c =
      _twoBins(ZapMath.binComposition(0, 0, 0, -1, 0, 0, 1, 1e19), ZapMath.binComposition(0, 0, 0, 1, 0, 0, 1, 1e19));
    (ZapMath.GroupNeeds memory needs,) = _needs(_pair(1e18, 1e18), c, 1);
    (bool zeroForOne, uint256 amountIn) = _swapWithoutPath(needs, 1e8, 0, 2 ** 127);
    assertTrue(zeroForOne);
    assertApproxEqRel(amountIn, 52_020_009, 1e15);
  }

  /// @dev Requirements 2^128 : 1 apart (densities 2^128 : 1) do not overflow.
  function test_swapAmount_extremeRatioDoesNotOverflow() public pure {
    ZapMath.BinComposition[] memory c = _twoBins(
      ZapMath.binComposition(0, 0, 0, -1, 0, 0, 2 ** 128 - 2, 1),
      ZapMath.binComposition(0, 0, 0, 1, 0, 0, 2 ** 128 - 2, 1)
    );
    (ZapMath.GroupNeeds memory needs,) = _needs(_pair(1, 2 ** 76 - 1), c, 1);
    (bool zeroForOne, uint256 amountIn) = _swapWithoutPath(needs, 1e8, 0, Q64);
    assertTrue(zeroForOne);
    assertLe(amountIn, 1e8);
  }

  function test_swapAmount_oneSidedShapeSwapsEverything() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 0, lowerNeed1: 0, upperNeed0: 1 * Q64, upperNeed1: 0});
    (bool zeroForOne, uint256 amountIn) = _swapWithoutPath(needs, 0, 1234, 2000 * Q64);
    assertFalse(zeroForOne);
    assertEq(amountIn, 1234);
  }

  function test_swapDirection_matchingRatioNeedsNoSwap() public pure {
    ZapMath.GroupNeeds memory needs =
      ZapMath.GroupNeeds({lowerNeed0: 1 * Q64, lowerNeed1: 2000 * Q64, upperNeed0: 1 * Q64, upperNeed1: 0});
    (bool needed,) = ZapMath.swapDirection(needs, 2e18, 2000e18);
    assertFalse(needed);
  }

  // ============ Helpers ============

  function _twoBins(ZapMath.BinComposition memory a, ZapMath.BinComposition memory b)
    internal
    pure
    returns (ZapMath.BinComposition[] memory c)
  {
    c = new ZapMath.BinComposition[](2);
    (c[0], c[1]) = (a, b);
  }

  function _dev(
    ZapMath.BinComposition[] memory c,
    uint256[] memory w,
    uint256[] memory sh,
    uint256 b0,
    uint256 b1,
    uint256 priceX64
  ) internal pure returns (uint256) {
    (uint256[] memory need0, uint256[] memory need1,) = ZapMath.binNeeds(w, c);
    (uint256 deviation,,) = ZapMath.deviationE6(c, need0, need1, sh, b0, b1, priceX64);
    return deviation;
  }

  function _needs(uint256[] memory w, ZapMath.BinComposition[] memory c, uint256 lowerCount)
    internal
    pure
    returns (ZapMath.GroupNeeds memory needs, uint256 precision)
  {
    uint256[] memory need0;
    uint256[] memory need1;
    (need0, need1, precision) = ZapMath.binNeeds(w, c);
    needs = ZapMath.groupNeeds(need0, need1, lowerCount);
  }

  /// @dev Swap with the shape held fixed: no bins on the path.
  function _swapWithoutPath(ZapMath.GroupNeeds memory needs, uint256 balance0, uint256 balance1, uint256 priceX64)
    internal
    pure
    returns (bool zeroForOne, uint256 amountIn)
  {
    bool needed;
    (needed, zeroForOne) = ZapMath.swapDirection(needs, balance0, balance1);
    assertTrue(needed, "direction");
    amountIn =
      _flatSwapAmount(needs, new uint256[](0), new uint256[](0), balance0, balance1, priceX64, zeroForOne, false);
  }

  function test_valueWeights_dividesByValuePerShare() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](3);
    c[0] = ZapMath.BinComposition(0, 2000, 1);
    c[1] = ZapMath.BinComposition(1, 0, 1);
    c[2] = ZapMath.BinComposition(0, 8000, 2);
    uint256[] memory w = new uint256[](3);
    (w[0], w[1], w[2]) = (1e18, 1e18, 3e18);
    uint256[] memory sw = ZapMath.valueWeights(w, c, 2000 * Q64);
    assertEq(sw[0], 1e18, "cheapest bin keeps its weight");
    assertEq(sw[1], 1e18, "same value per share");
    assertEq(sw[2], 1.5e18, "twice the value per share halves the shares");
  }

  /// @dev A bin with shares and no balances has no value per share: it keeps its weight and the others keep theirs.
  function test_valueWeights_zeroValueBinLeavesOthersUnchanged() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](4);
    c[0] = ZapMath.BinComposition(0, 2000, 1);
    c[1] = ZapMath.BinComposition(0, 0, 1e18);
    c[2] = ZapMath.BinComposition(1, 0, 1);
    c[3] = ZapMath.BinComposition(0, 8000, 2);
    uint256[] memory w = new uint256[](4);
    (w[0], w[1], w[2], w[3]) = (1e18, 2e18, 1e18, 3e18);
    uint256[] memory sw = ZapMath.valueWeights(w, c, 2000 * Q64);
    assertEq(sw[0], 1e18, "cheapest bin with value keeps its weight");
    assertEq(sw[1], 2e18, "zero-value bin keeps its weight");
    assertEq(sw[2], 1e18, "same value per share");
    assertEq(sw[3], 1.5e18, "twice the value per share halves the shares");
  }

  /// @dev Empty bins at initial densities of one scaled unit per 1e18 shares and a price of 0.01: a share is worth
  ///      `1e-20` token1 above the current bin and `1e-18` below it, both below `2^-64`. Equal weights become equal
  ///      value, not equal shares.
  function test_valueWeights_valuesBelowTwoToMinus64_keepTheirRatio() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](2);
    c[0] = ZapMath.BinComposition(0, 1, 1e18);
    c[1] = ZapMath.BinComposition(1, 0, 1e18);
    uint256[] memory sw = ZapMath.valueWeights(_pair(1e18, 1e18), c, Q64 / 100);
    assertEq(sw[1], 1e18, "the cheaper bin keeps its weight");
    assertApproxEqRel(sw[0], 1e16, 1e12, "a hundred times the value per share, a hundredth of the shares");
  }

  /// @dev Value per share at 192 fractional bits, far above any bin's, still fits.
  function test_valueWeights_largeValues_fit() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](2);
    c[0] = ZapMath.BinComposition(0, 1 << 104, 1);
    c[1] = ZapMath.BinComposition(1 << 104, 0, 1);
    uint256[] memory sw = ZapMath.valueWeights(_pair(1e18, 1e18), c, Q64 << 40);
    assertEq(sw[0], 1e18, "token1 bin is the cheaper");
    assertEq(sw[1], 1e18 >> 40, "token0 bin is worth 2^40 times more");
  }

  function test_valueWeights_allZeroValue_keepsWeights() public pure {
    ZapMath.BinComposition[] memory c = new ZapMath.BinComposition[](2);
    c[0] = ZapMath.BinComposition(0, 0, 1e18);
    c[1] = ZapMath.BinComposition(0, 0, 5);
    uint256[] memory sw = ZapMath.valueWeights(_pair(1e18, 3e18), c, 2000 * Q64);
    assertEq(sw[0], 1e18, "first");
    assertEq(sw[1], 3e18, "second");
  }

  function test_scaleDiffE6_twoScalesOnly() public pure {
    // Numerators carry at least 64 fractional bits in the zap (`solve` shifts the balances by `precision`).
    ZapMath.Scales memory s = ZapMath.Scales(3 << 64, 2, 1 << 64, 1, ZapMath.MODE_TWO_SCALES);
    assertEq(ZapMath.scaleDiffE6(s), 500_000, "lower above upper");
    s = ZapMath.Scales(1 << 64, 1, 3 << 64, 2, ZapMath.MODE_TWO_SCALES);
    assertEq(ZapMath.scaleDiffE6(s), 500_000, "upper above lower");
    s.mode = ZapMath.MODE_TOKEN0_BINDS;
    assertEq(ZapMath.scaleDiffE6(s), 0, "one scale");
  }

  /// @dev `swapAmount` with every bin priced at `priceX64` (no reference price).
  function _flatSwapAmount(
    ZapMath.GroupNeeds memory needs,
    uint256[] memory outputBalances,
    uint256[] memory outputNeeds,
    uint256 balance0,
    uint256 balance1,
    uint256 priceX64,
    bool zeroForOne,
    bool truncated
  ) internal pure returns (uint256) {
    ZapMath.SwapPath memory path;
    path.outputBalances = outputBalances;
    path.outputNeeds = outputNeeds;
    path.lengthsE6 = new uint256[](outputBalances.length);
    path.addFeesE6 = new uint256[](outputBalances.length);
    path.truncated = truncated;
    return ZapMath.swapAmount(needs, path, balance0, balance1, priceX64, zeroForOne);
  }

  function _one(uint256 a) internal pure returns (uint256[] memory v) {
    v = new uint256[](1);
    v[0] = a;
  }

  function _pair(uint256 a, uint256 b) internal pure returns (uint256[] memory v) {
    v = new uint256[](2);
    (v[0], v[1]) = (a, b);
  }
}
