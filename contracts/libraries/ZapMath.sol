// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title ZapMath
/// @notice Pure math for `MetricOmmPoolLiquidityZap`: per-bin share composition, the two-scale deposit solve, the
///         deviation metric, the swap size and the rounding bound on leftovers.
/// @dev Units. Scaled amounts are pool-internal (`native * scaleMultiplier`). Requirements and group sums are scaled
///      amounts per unit of weight multiplied by `2^precision` and rounded up, so `sharesPerWeight` shares per unit of
///      weight need `sharesPerWeight * need / 2^precision` scaled tokens; `binNeeds` picks `precision` between 64 and
///      127 bits. The lower group is the shape's bins up to the current bin, the upper group the bins above it; when no
///      shape bin is above the current one, the current bin forms the upper group.
///      Prices are pool Q64.64 token1-per-token0 ratios of whole tokens, which equal ratios of scaled amounts.
library ZapMath {
  // ============ Constants ============

  uint256 internal constant Q64 = 1 << 64;
  uint256 internal constant E6 = 1e6;

  /// @notice Two scales: the lower group's and the upper group's shares per unit of weight.
  uint8 internal constant MODE_TWO_SCALES = 0;
  /// @notice One scale bound by token0; token1 left over.
  uint8 internal constant MODE_TOKEN0_BINDS = 1;
  /// @notice One scale bound by token1; token0 left over.
  uint8 internal constant MODE_TOKEN1_BINDS = 2;

  uint256 private constant MAX_POSITION = type(uint104).max;
  /// @dev Requirements stay below this many bits when `binNeeds` raises the precision.
  uint256 private constant NEED_BITS = 243;
  uint256 private constant SHARES_E18 = 1e18;

  // ============ Types ============

  /// @notice Scaled token0 (`num0 / den`) and token1 (`num1 / den`) one share of a bin requires.
  struct BinComposition {
    uint256 num0;
    uint256 num1;
    uint256 den;
  }

  /// @notice Requirements of the lower and the upper group for one share per unit of weight (scaled, times
  ///         `2^precision`).
  struct GroupNeeds {
    uint256 lowerNeed0;
    uint256 lowerNeed1;
    uint256 upperNeed0;
    uint256 upperNeed1;
  }

  /// @notice Shares per unit of weight of each group, as fractions.
  struct Scales {
    uint256 lowerSharesPerWeightNum;
    uint256 lowerSharesPerWeightDen;
    uint256 upperSharesPerWeightNum;
    uint256 upperSharesPerWeightDen;
    uint8 mode;
  }

  /// @dev Per-bin values of the deposit and of the requested shape, in scaled token1 with fractional bits (`_value`).
  struct Distribution {
    uint256[] deposited;
    uint256[] requested;
    uint256 depositedValue;
    uint256 requestedValue;
    uint256 spent0;
    uint256 spent1;
  }

  // ============ Composition ============

  /// @notice Per-share composition of a bin, matching `LiquidityLib.addLiquidity` before its ceil rounding.
  /// @dev A bin with shares splits by its balances; an empty bin uses the pool's initial densities, below the current
  ///      bin token1 only, above it token0 only, and in the current bin pro rata to `curPosInBin`.
  function binComposition(
    uint256 token0Balance,
    uint256 token1Balance,
    uint256 totalShares,
    int256 binIdx,
    int256 curBinIdx,
    uint256 curPosInBin,
    uint256 initialToken0PerShareE18,
    uint256 initialToken1PerShareE18
  ) internal pure returns (BinComposition memory comp) {
    if (totalShares != 0) {
      return BinComposition(token0Balance, token1Balance, totalShares);
    }
    if (binIdx < curBinIdx) return BinComposition(0, initialToken1PerShareE18, SHARES_E18);
    if (binIdx > curBinIdx) return BinComposition(initialToken0PerShareE18, 0, SHARES_E18);
    return BinComposition(
      (MAX_POSITION - curPosInBin) * initialToken0PerShareE18,
      curPosInBin * initialToken1PerShareE18,
      MAX_POSITION * SHARES_E18
    );
  }

  /// @notice The shape's requirements per bin for one share per unit of weight: scaled amounts times
  ///         `2^precision`, rounded up.
  /// @dev `precision` is the largest of 64 to 127 bits that keeps every requirement below `2^243`, so small weights and
  ///      cheap shares keep their significant bits. At 64 bits requirements stay below `2^244` anyway: a share holds
  ///      at most `2^104` scaled tokens (the bin balance cap with a single share) and weights sum to at most `2^76`.
  function binNeeds(uint256[] memory weights, BinComposition[] memory comps)
    internal
    pure
    returns (uint256[] memory need0, uint256[] memory need1, uint256 precision)
  {
    uint256 n = weights.length;
    // Upper bound on the bit length of the largest requirement at 64 bits: log2(w) + log2(num) - log2(den) + 66.
    uint256 largestBits;
    for (uint256 i; i < n; i++) {
      BinComposition memory comp = comps[i];
      uint256 num = comp.num0 > comp.num1 ? comp.num0 : comp.num1;
      if (num == 0) continue;
      uint256 bits = Math.log2(weights[i]) + Math.log2(num) + 66;
      uint256 denBits = Math.log2(comp.den);
      bits = bits > denBits ? bits - denBits : 0;
      if (bits > largestBits) largestBits = bits;
    }
    uint256 extra = largestBits >= NEED_BITS ? 0 : NEED_BITS - largestBits;
    precision = 64 + (extra > 63 ? 63 : extra);

    need0 = new uint256[](n);
    need1 = new uint256[](n);
    for (uint256 i; i < n; i++) {
      uint256 weightShifted = weights[i] << precision;
      BinComposition memory comp = comps[i];
      if (comp.num0 != 0) need0[i] = Math.mulDiv(weightShifted, comp.num0, comp.den, Math.Rounding.Ceil);
      if (comp.num1 != 0) need1[i] = Math.mulDiv(weightShifted, comp.num1, comp.den, Math.Rounding.Ceil);
    }
  }

  /// @notice Sum the per-bin requirements; the first `lowerCount` entries form the lower group.
  function groupNeeds(uint256[] memory need0, uint256[] memory need1, uint256 lowerCount)
    internal
    pure
    returns (GroupNeeds memory needs)
  {
    for (uint256 i; i < need0.length; i++) {
      if (i < lowerCount) {
        needs.lowerNeed0 += need0[i];
        needs.lowerNeed1 += need1[i];
      } else {
        needs.upperNeed0 += need0[i];
        needs.upperNeed1 += need1[i];
      }
    }
  }

  // ============ Solve ============

  /// @notice Share scales that spend exactly `spendable0` and `spendable1` scaled tokens, or the largest single scale
  ///         when two scales cannot.
  /// @dev With `lower` and `upper` the groups' shares per unit of weight, two scales solve
  ///      `lower * lowerNeed0 + upper * upperNeed0 = spendable0` and `lower * lowerNeed1 + upper * upperNeed1 =
  ///      spendable1` with both scales positive, which needs
  ///      `lowerNeed0 / lowerNeed1 <= spendable0 / spendable1 <= upperNeed0 / upperNeed1`.
  ///      Each rounding errs toward spending less, so the exact requirement never exceeds the spendable balances.
  ///      Callers pass balances already reduced by the per-bin ceil headroom.
  /// @param spendable0 Scaled token0 available, below `2^128`.
  /// @param spendable1 Scaled token1 available, below `2^128`.
  /// @param precision Fractional bits of the group requirements, from `binNeeds`.
  function solve(GroupNeeds memory needs, uint256 spendable0, uint256 spendable1, uint256 precision)
    internal
    pure
    returns (Scales memory scales)
  {
    uint256 spendable0Shifted = spendable0 << precision;
    uint256 spendable1Shifted = spendable1 << precision;
    if (_solveTwoScales(needs, spendable0Shifted, spendable1Shifted, scales)) return scales;

    (uint256 totalNeed0, uint256 totalNeed1) = _totalNeeds(needs);
    if (totalNeed0 == 0 && totalNeed1 == 0) return Scales(0, 1, 0, 1, MODE_TOKEN0_BINDS);
    // Token0 binds when spendable0 / totalNeed0 <= spendable1 / totalNeed1.
    bool token0Binds =
      totalNeed1 == 0 || (totalNeed0 != 0 && !_gt512(spendable0Shifted, totalNeed1, spendable1Shifted, totalNeed0));
    (scales.lowerSharesPerWeightNum, scales.lowerSharesPerWeightDen, scales.mode) = token0Binds
      ? (spendable0Shifted, totalNeed0, MODE_TOKEN0_BINDS)
      : (spendable1Shifted, totalNeed1, MODE_TOKEN1_BINDS);
    scales.upperSharesPerWeightNum = scales.lowerSharesPerWeightNum;
    scales.upperSharesPerWeightDen = scales.lowerSharesPerWeightDen;
  }

  /// @notice Shares for one weight at its group's scale.
  function sharesFor(Scales memory scales, uint256 weight, bool inLowerGroup) internal pure returns (uint256) {
    return inLowerGroup
      ? Math.mulDiv(weight, scales.lowerSharesPerWeightNum, scales.lowerSharesPerWeightDen)
      : Math.mulDiv(weight, scales.upperSharesPerWeightNum, scales.upperSharesPerWeightDen);
  }

  /// @notice Shares for one weight if the spendable balances were deposited in the shape's own ratio, as after a
  ///         costless swap at `priceX64`.
  /// @dev One scale for both groups: `value(spendable) * 2^precision / value(totalNeed)` per unit of weight. The
  ///      requirements are shifted below `2^128` before valuing, so the result is an estimate.
  /// @param spendable0 Scaled token0 available, below `2^128`.
  /// @param spendable1 Scaled token1 available, below `2^128`.
  /// @param precision Fractional bits of the group requirements, from `binNeeds`.
  function balancedShares(
    GroupNeeds memory needs,
    uint256 spendable0,
    uint256 spendable1,
    uint256 priceX64,
    uint256 precision,
    uint256 weight
  ) internal pure returns (uint256) {
    (uint256 totalNeed0, uint256 totalNeed1) = _totalNeeds(needs);
    uint256 shift = _shiftBelow128(totalNeed0 > totalNeed1 ? totalNeed0 : totalNeed1);
    uint256 needValue = _value(totalNeed0 >> shift, totalNeed1 >> shift, priceX64);
    if (needValue == 0) return 0;
    uint256 inputValue = _value(spendable0, spendable1, priceX64);
    if (precision >= shift) {
      return _mulDivCapped(inputValue, weight << (precision - shift), needValue, type(uint256).max);
    }
    return _mulDivCapped(inputValue, weight, needValue, type(uint256).max) >> (shift - precision);
  }

  // ============ Deviation ============

  /// @notice Share of the input value not placed as the shape requests, in 1e6 units, rounded down.
  /// @dev Total variation distance between the requested value distribution over the shape's bins and the actual one
  ///      over the bins plus the refund: `(refund / total + sum |deposited_i / total - requested_i / requested|) / 2`.
  ///      Deposits follow the pool's per-bin ceil for the integer `shares`; the requested distribution is the per-bin
  ///      requirements `need0`, `need1` from `binNeeds`. Values use `priceX64` (token1 per token0) with 64 fractional
  ///      bits, or 32 for prices of `2^32` and above. The distance is evaluated over a common denominator and rounded
  ///      once; rounding down keeps unavoidable dust at zero.
  /// @param balance0 Scaled token0 available for the deposit, below `2^128`.
  /// @param balance1 Scaled token1 available for the deposit, below `2^128`.
  function deviationE6(
    BinComposition[] memory comps,
    uint256[] memory need0,
    uint256[] memory need1,
    uint256[] memory shares,
    uint256 balance0,
    uint256 balance1,
    uint256 priceX64
  ) internal pure returns (uint256) {
    Distribution memory dist = _distribution(comps, need0, need1, shares, priceX64);
    uint256 refund = _value(
      balance0 > dist.spent0 ? balance0 - dist.spent0 : 0, balance1 > dist.spent1 ? balance1 - dist.spent1 : 0, priceX64
    );

    // Shift each distribution below 2^120 so the cross products fit in 256 bits; a common shift keeps proportions.
    uint256 shiftDeposited = _shiftBelow120(dist.depositedValue + refund);
    uint256 shiftRequested = _shiftBelow120(dist.requestedValue);
    refund >>= shiftDeposited;
    uint256 total = refund;
    uint256 requestedTotal;
    for (uint256 i; i < comps.length; i++) {
      dist.deposited[i] >>= shiftDeposited;
      total += dist.deposited[i];
      dist.requested[i] >>= shiftRequested;
      requestedTotal += dist.requested[i];
    }
    if (total == 0 || requestedTotal == 0) return E6;

    // 2 * deviation * total * requestedTotal
    //   = refund * requestedTotal + sum |deposited_i * requestedTotal - requested_i * total|
    uint256 numerator = refund * requestedTotal;
    for (uint256 i; i < comps.length; i++) {
      uint256 actual = dist.deposited[i] * requestedTotal;
      uint256 wanted = dist.requested[i] * total;
      numerator += actual > wanted ? actual - wanted : wanted - actual;
    }
    return Math.mulDiv(numerator, E6, 2 * total * requestedTotal);
  }

  // ============ Swap ============

  /// @notice Direction of the swap that brings the balances to the shape's ratio; it does not depend on price.
  /// @param balance0 Scaled token0 held.
  /// @param balance1 Scaled token1 held.
  /// @return needed False when the balances already match the shape's ratio.
  /// @return zeroForOne True to sell token0.
  function swapDirection(GroupNeeds memory needs, uint256 balance0, uint256 balance1)
    internal
    pure
    returns (bool needed, bool zeroForOne)
  {
    (uint256 totalNeed0, uint256 totalNeed1) = _totalNeeds(needs);
    if (_gt512(balance0, totalNeed1, balance1, totalNeed0)) return (true, true);
    if (_gt512(balance1, totalNeed0, balance0, totalNeed1)) return (true, false);
  }

  /// @notice Swap input that brings the balances to the shape's ratio, following the swap through the bins it crosses.
  /// @dev Values are taken at the constant `priceX64`. The swap empties the bins on its path one after another; as it
  ///      takes the output token of a shape bin, that bin's requirement in the output token moves to the input token.
  ///      `deficit` is the value of the output token still to buy: the shape's output-token share of the total value
  ///      held, minus the output token held. Buying `u` from a bin whose output token is worth `capacity` lowers it by
  ///      `u * (capacity + moved) / capacity`, where `moved` is the value of the bin's output-token requirement scaled to
  ///      the value held, so the walk finds the bin where the deficit reaches zero and solves inside it. Selling token0
  ///      within the current bin alone, this is `x = (balance0 * totalNeed1 - balance1 * totalNeed0) / (totalNeed1 +
  ///      price * totalNeed0 + ownedShare * (price * balance0 + balance1))`, with `ownedShare` the share of the bin the
  ///      deposit would own. An empty shape bin moves its requirement without any swap;
  ///      when that alone covers the deficit, the swap stops before it. Past the path the requirements no longer move,
  ///      so the remaining deficit is bought as is. Price movement and fees along the path are left to the corrections.
  /// @param outputBalances Scaled balance of the output token in each bin on the path, current bin first: token1 when
  ///        selling token0 (bins at and below the current one), token0 otherwise.
  /// @param outputNeeds Output-token requirement of each bin on the path from `binNeeds`; zero outside the shape.
  /// @param balance0 Scaled token0 held, below `2^128`.
  /// @param balance1 Scaled token1 held, below `2^128`.
  /// @param priceX64 Marginal price of the swap: the sell price when selling token0, the buy price otherwise.
  /// @return amountInScaled Scaled input, rounded down.
  function swapAmount(
    GroupNeeds memory needs,
    uint256[] memory outputBalances,
    uint256[] memory outputNeeds,
    uint256 balance0,
    uint256 balance1,
    uint256 priceX64,
    bool zeroForOne
  ) internal pure returns (uint256 amountInScaled) {
    (uint256 totalNeed0, uint256 totalNeed1) = _totalNeeds(needs);
    // One shift for every requirement keeps their proportions while valuing them below 2^128.
    uint256 shift = _shiftBelow128(totalNeed0 > totalNeed1 ? totalNeed0 : totalNeed1);
    uint256 needValue = _value(totalNeed0 >> shift, totalNeed1 >> shift, priceX64);
    uint256 heldValue = _value(balance0, balance1, priceX64);
    if (needValue == 0 || heldValue == 0) return 0;

    uint256 outputNeedValue = _outputValue(zeroForOne ? totalNeed1 >> shift : totalNeed0 >> shift, priceX64, zeroForOne);
    uint256 outputHeldValue = _outputValue(zeroForOne ? balance1 : balance0, priceX64, zeroForOne);
    uint256 target = Math.mulDiv(outputNeedValue, heldValue, needValue);
    if (target <= outputHeldValue) return 0;
    uint256 deficit = target - outputHeldValue;

    uint256 bought;
    for (uint256 i; i < outputBalances.length; i++) {
      uint256 capacity = _outputValue(outputBalances[i], priceX64, zeroForOne);
      uint256 moved = outputNeeds[i] == 0
        ? 0
        : Math.mulDiv(_outputValue(outputNeeds[i] >> shift, priceX64, zeroForOne), heldValue, needValue);
      if (deficit <= capacity + moved) {
        if (capacity != 0) bought += Math.mulDiv(deficit, capacity, capacity + moved);
        return _inputAmount(bought, priceX64, zeroForOne);
      }
      bought += capacity;
      deficit -= capacity + moved;
    }
    return _inputAmount(bought + deficit, priceX64, zeroForOne);
  }

  // ============ Leftover bound ============

  /// @notice Native amount of one token the deposit may leave unspent through rounding alone.
  /// @dev Per bin: the pool's ceil (< 1 scaled), the headroom reserved for it (1 scaled), and the share floor (< one
  ///      share's worth). Group requirements carry `< 1` unit of `2^-precision` (at most `2^-64`) per entry, times the largest
  ///      shares-per-weight; the solve's own roundings add a few units more. One native unit covers the final
  ///      conversion.
  function leftoverBound(
    BinComposition[] memory comps,
    uint256[] memory weights,
    uint256[] memory shares,
    bool token0,
    uint256 scaleMultiplier
  ) internal pure returns (uint256) {
    uint256 n = comps.length;
    uint256 slack = 2 * n + 4;
    uint256 maxSharesPerWeight;
    for (uint256 i; i < n; i++) {
      BinComposition memory comp = comps[i];
      slack += Math.ceilDiv(token0 ? comp.num0 : comp.num1, comp.den) + 1;
      uint256 perWeight = Math.ceilDiv(shares[i], weights[i]);
      if (perWeight > maxSharesPerWeight) maxSharesPerWeight = perWeight;
    }
    slack += Math.mulDiv(maxSharesPerWeight, n + 4, Q64, Math.Rounding.Ceil);
    return Math.ceilDiv(slack, scaleMultiplier) + 1;
  }

  // ============ Internal ============

  /// @dev Eliminates the lower scale through the token1 equation and solves for the upper scale; the lower scale then
  ///      takes the token1 the upper group leaves.
  function _solveTwoScales(
    GroupNeeds memory needs,
    uint256 spendable0Shifted,
    uint256 spendable1Shifted,
    Scales memory scales
  ) private pure returns (bool) {
    if (needs.lowerNeed1 == 0 || needs.upperNeed0 == 0) return false;
    // The determinant lowerNeed1 * upperNeed0 - lowerNeed0 * upperNeed1 is positive, and a positive upper scale needs
    // spendable0 * lowerNeed1 > spendable1 * lowerNeed0.
    if (
      !_gt512(needs.lowerNeed1, needs.upperNeed0, needs.lowerNeed0, needs.upperNeed1)
        || !_gt512(spendable0Shifted, needs.lowerNeed1, spendable1Shifted, needs.lowerNeed0)
    ) return false;

    // upper = (spendable0 - spendable1 * lowerNeed0 / lowerNeed1)
    //       / (upperNeed0 - lowerNeed0 * upperNeed1 / lowerNeed1); rounding keeps it low.
    uint256 upperNum =
      spendable0Shifted - Math.mulDiv(spendable1Shifted, needs.lowerNeed0, needs.lowerNeed1, Math.Rounding.Ceil);
    uint256 upperDen = needs.upperNeed0 - Math.mulDiv(needs.lowerNeed0, needs.upperNeed1, needs.lowerNeed1);
    if (upperNum == 0) return false;

    // lower = (spendable1 - upper * upperNeed1) / lowerNeed1; positive only if the upper group leaves token1.
    uint256 token1InUpper;
    if (needs.upperNeed1 != 0) {
      if (!_gt512(spendable1Shifted, upperDen, upperNum, needs.upperNeed1)) return false;
      token1InUpper = Math.mulDiv(upperNum, needs.upperNeed1, upperDen, Math.Rounding.Ceil);
    }
    if (token1InUpper >= spendable1Shifted) return false;

    scales.lowerSharesPerWeightNum = spendable1Shifted - token1InUpper;
    scales.lowerSharesPerWeightDen = needs.lowerNeed1;
    scales.upperSharesPerWeightNum = upperNum;
    scales.upperSharesPerWeightDen = upperDen;
    scales.mode = MODE_TWO_SCALES;
    return true;
  }

  function _totalNeeds(GroupNeeds memory needs) private pure returns (uint256 totalNeed0, uint256 totalNeed1) {
    return (needs.lowerNeed0 + needs.upperNeed0, needs.lowerNeed1 + needs.upperNeed1);
  }

  /// @dev Value of an amount of the swap's output token: token1 when selling token0, token0 otherwise.
  function _outputValue(uint256 amount, uint256 priceX64, bool zeroForOne) private pure returns (uint256) {
    return zeroForOne ? _value(0, amount, priceX64) : _value(amount, 0, priceX64);
  }

  /// @dev Scaled input worth `value` (in `_value` units): token0 when selling it, token1 otherwise; rounded down.
  function _inputAmount(uint256 value, uint256 priceX64, bool zeroForOne) private pure returns (uint256) {
    if (priceX64 >> 96 == 0) return zeroForOne ? value / priceX64 : value >> 64;
    return zeroForOne ? Math.mulDiv(value, 1 << 32, priceX64) : value >> 32;
  }

  /// @dev `min(a * b / d, cap)`, without reverting when the quotient does not fit in 256 bits.
  function _mulDivCapped(uint256 a, uint256 b, uint256 d, uint256 cap) private pure returns (uint256) {
    (uint256 high,) = Math.mul512(a, b);
    if (high >= d) return cap;
    uint256 result = Math.mulDiv(a, b, d);
    return result > cap ? cap : result;
  }

  /// @dev Deposited amounts follow the pool's per-bin ceil. Requested values come from the per-bin requirements,
  ///      shifted right together below `2^128` so that valuing them cannot overflow; a common shift keeps their
  ///      proportions.
  function _distribution(
    BinComposition[] memory comps,
    uint256[] memory need0,
    uint256[] memory need1,
    uint256[] memory shares,
    uint256 priceX64
  ) private pure returns (Distribution memory dist) {
    uint256 n = comps.length;
    uint256 largestNeed;
    for (uint256 i; i < n; i++) {
      if (need0[i] > largestNeed) largestNeed = need0[i];
      if (need1[i] > largestNeed) largestNeed = need1[i];
    }
    uint256 shift = _shiftBelow128(largestNeed);

    dist.deposited = new uint256[](n);
    dist.requested = new uint256[](n);
    for (uint256 i; i < n; i++) {
      BinComposition memory comp = comps[i];
      uint256 amount0 = Math.mulDiv(shares[i], comp.num0, comp.den, Math.Rounding.Ceil);
      uint256 amount1 = Math.mulDiv(shares[i], comp.num1, comp.den, Math.Rounding.Ceil);
      dist.spent0 += amount0;
      dist.spent1 += amount1;
      dist.deposited[i] = _value(amount0, amount1, priceX64);
      dist.depositedValue += dist.deposited[i];
      dist.requested[i] = _value(need0[i] >> shift, need1[i] >> shift, priceX64);
      dist.requestedValue += dist.requested[i];
    }
  }

  /// @dev Value in scaled token1 with fractional bits: exact Q64 (`amount0 * priceX64 + amount1 * 2^64`) for prices
  ///      below `2^96`, Q32 above. One call uses one price, so all values share a format. Amounts stay below `2^128`
  ///      (pool balances), so the result stays below `2^225`, and a positive amount never values to zero.
  function _value(uint256 amount0, uint256 amount1, uint256 priceX64) private pure returns (uint256) {
    if (priceX64 >> 96 == 0) return amount0 * priceX64 + (amount1 << 64);
    return Math.mulDiv(amount0, priceX64, 1 << 32) + (amount1 << 32);
  }

  /// @dev Right shift that brings `x` below `2^120`.
  function _shiftBelow120(uint256 x) private pure returns (uint256) {
    return x >> 120 == 0 ? 0 : Math.log2(x) - 119;
  }

  /// @dev Right shift that brings `x` below `2^128`.
  function _shiftBelow128(uint256 x) private pure returns (uint256) {
    return x >> 128 == 0 ? 0 : Math.log2(x) - 127;
  }

  /// @dev `a*b > c*d` over 512-bit products.
  function _gt512(uint256 a, uint256 b, uint256 c, uint256 d) private pure returns (bool) {
    (uint256 hi1, uint256 lo1) = Math.mul512(a, b);
    (uint256 hi2, uint256 lo2) = Math.mul512(c, d);
    return hi1 > hi2 || (hi1 == hi2 && lo1 > lo2);
  }
}
