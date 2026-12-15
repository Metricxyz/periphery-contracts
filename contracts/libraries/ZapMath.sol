// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FeeMath} from "@metric-core/libraries/FeeMath.sol";
import {SwapMath} from "@metric-core/libraries/SwapMath.sol";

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
  /// @dev False-position steps `swapAmount` takes inside the bin where it stops.
  uint256 private constant SOLVE_STEPS = 2;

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

  /// @notice Bins a swap crosses, current bin first, with what `swapAmount` needs to price each of them.
  /// @param outputBalances Scaled balance of the output token in each bin: token1 when selling token0 (bins at and
  ///        below the current one), token0 otherwise.
  /// @param outputNeeds Output-token requirement of each bin from `binNeeds`; zero outside the shape.
  /// @param lengthsE6 `lengthE6` of each bin.
  /// @param addFeesE6 Added fee of each bin in the swap's direction (`addFeeSellE6` when selling token0).
  /// @param referenceX64 From `pathReferenceX64`.
  /// @param curBinDistE6 The pool's `curBinDistFromProvidedPriceE6`: the current bin's lower edge.
  /// @param notionalFeeX64 The pool's notional fee.
  /// @param spreadFeeE6 The platform's share of the spread fee (`spreadFeeE6` in slot0).
  /// @param truncated True when shape bins lie past the path's last bin in the swap's direction.
  struct SwapPath {
    uint256[] outputBalances;
    uint256[] outputNeeds;
    uint256[] lengthsE6;
    uint256[] addFeesE6;
    uint256 referenceX64;
    int256 curBinDistE6;
    uint256 notionalFeeX64;
    uint256 spreadFeeE6;
    bool truncated;
  }

  /// @dev State of the `swapAmount` walk, in `_value` units at its anchor price except `amountIn`.
  struct Walk {
    uint256 held;
    uint256 heldOut;
    uint256 need;
    uint256 needOut;
    uint256 amountIn;
  }

  /// @dev One bin on the walk: its output, its output-token requirement as a value, the fee-inclusive prices at which
  ///      the swap enters and leaves it, and the share of the input the bin keeps after the platform's fee (`Q64` = all).
  struct Segment {
    uint256 output;
    uint256 needValue;
    uint256 startX64;
    uint256 endX64;
    uint256 keptX64;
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

  /// @notice Share weights that place `weights` as proportions of value: each weight divided by its bin's value per
  ///         share at `priceX64`.
  /// @dev Value per share is `(num0 * price + num1) / den` in scaled token1 with `64 + extra` fractional bits, where
  ///      `extra` (up to 128) is the most the largest value leaves room for below `2^254`: a share of an empty bin
  ///      can be worth far less than `2^-64` token1, and only the ratios between bins matter. Each result is
  ///      `weight * cheapest / perShare`, at most the weight it comes from, so the sum stays within the input's; a
  ///      result that rounds to zero becomes 1. `cheapest` is the lowest non-zero value per share. A bin whose value
  ///      per share is still zero (shares but no balances) can hold no proportion of value: it keeps its weight, as a
  ///      bin at the cheapest value would, and does not set the scale of the others.
  function valueWeights(uint256[] memory weights, BinComposition[] memory comps, uint256 priceX64)
    internal
    pure
    returns (uint256[] memory shareWeights)
  {
    uint256 n = weights.length;
    // `num * (price + 2^64) / den < 2^(log2(num) + 1 + priceBits + 1 - log2(den))` bounds each value at 64 fractional
    // bits; starting from `priceBits` also keeps `priceX64 << extra` and `Q64 << extra` below `2^254`.
    uint256 priceBits = Math.log2(priceX64) + 1;
    if (priceBits < 65) priceBits = 65;
    uint256 largestBits = priceBits;
    for (uint256 i; i < n; i++) {
      BinComposition memory comp = comps[i];
      uint256 num = comp.num0 > comp.num1 ? comp.num0 : comp.num1;
      if (num == 0) continue;
      uint256 bits = Math.log2(num) + priceBits + 2;
      uint256 denBits = Math.log2(comp.den);
      bits = bits > denBits ? bits - denBits : 0;
      if (bits > largestBits) largestBits = bits;
    }
    uint256 extra = largestBits >= 254 ? 0 : 254 - largestBits;
    if (extra > 128) extra = 128;
    uint256[] memory perShare = new uint256[](n);
    uint256 cheapest = type(uint256).max;
    for (uint256 i; i < n; i++) {
      BinComposition memory comp = comps[i];
      uint256 value =
        Math.mulDiv(comp.num0, priceX64 << extra, comp.den) + Math.mulDiv(comp.num1, Q64 << extra, comp.den);
      perShare[i] = value;
      if (value != 0 && value < cheapest) cheapest = value;
    }
    shareWeights = new uint256[](n);
    for (uint256 i; i < n; i++) {
      if (perShare[i] == 0) {
        shareWeights[i] = weights[i];
        continue;
      }
      uint256 weight = Math.mulDiv(weights[i], cheapest, perShare[i]);
      shareWeights[i] = weight == 0 ? 1 : weight;
    }
  }

  /// @notice How much the larger of the two groups' shares per unit of weight exceeds the smaller one, relative to the
  ///         smaller one, in 1e6 units, rounded down; zero outside `MODE_TWO_SCALES`.
  function scaleDiffE6(Scales memory scales) internal pure returns (uint256) {
    if (scales.mode != MODE_TWO_SCALES) return 0;
    (uint256 highNum, uint256 highDen, uint256 lowNum, uint256 lowDen) = _gt512(
      scales.upperSharesPerWeightNum,
      scales.lowerSharesPerWeightDen,
      scales.lowerSharesPerWeightNum,
      scales.upperSharesPerWeightDen
    )
      ? (
        scales.upperSharesPerWeightNum,
        scales.upperSharesPerWeightDen,
        scales.lowerSharesPerWeightNum,
        scales.lowerSharesPerWeightDen
      )
      : (
        scales.lowerSharesPerWeightNum,
        scales.lowerSharesPerWeightDen,
        scales.upperSharesPerWeightNum,
        scales.upperSharesPerWeightDen
      );
    if (lowNum == 0 || highDen == 0) return type(uint256).max;
    // lowNum * (high / low), at least lowNum since high >= low.
    uint256 scaled = _mulDivCapped(highNum, lowDen, highDen, type(uint256).max);
    if (scaled == type(uint256).max) return type(uint256).max;
    return _mulDivCapped(scaled - lowNum, E6, lowNum, type(uint256).max);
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
  /// @return deviation The deviation in 1e6 units.
  /// @return refund0 Scaled token0 the deposit leaves.
  /// @return refund1 Scaled token1 the deposit leaves.
  function deviationE6(
    BinComposition[] memory comps,
    uint256[] memory need0,
    uint256[] memory need1,
    uint256[] memory shares,
    uint256 balance0,
    uint256 balance1,
    uint256 priceX64
  ) internal pure returns (uint256 deviation, uint256 refund0, uint256 refund1) {
    Distribution memory dist = _distribution(comps, need0, need1, shares, priceX64);
    refund0 = balance0 > dist.spent0 ? balance0 - dist.spent0 : 0;
    refund1 = balance1 > dist.spent1 ? balance1 - dist.spent1 : 0;
    uint256 refund = _value(refund0, refund1, priceX64);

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
    if (total == 0 || requestedTotal == 0) return (E6, refund0, refund1);

    // 2 * deviation * total * requestedTotal
    //   = refund * requestedTotal + sum |deposited_i * requestedTotal - requested_i * total|
    uint256 numerator = refund * requestedTotal;
    for (uint256 i; i < comps.length; i++) {
      uint256 actual = dist.deposited[i] * requestedTotal;
      uint256 wanted = dist.requested[i] * total;
      numerator += actual > wanted ? actual - wanted : wanted - actual;
    }
    deviation = Math.mulDiv(numerator, E6, 2 * total * requestedTotal);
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

  /// @notice Reference price that, through the pool's bin geometry and the current bin's fee, gives `anchorX64` at the
  ///         current position; zero when the geometry gives no positive price.
  /// @dev The pool prices a bin edge at `reference * (1e6 + distanceE6) / 1e6`, interpolates linearly inside the bin and
  ///      folds the bin's fee into the result (`FeeMath.effectivePriceX64`). The oracle's base fee is not readable
  ///      outside a swap, so it is taken as zero here: the anchor absorbs it, and it only shows where a bin's own
  ///      `addFee` differs from the current bin's, as a relative error of `baseFee * addFeeDifference`.
  /// @param anchorX64 The pool's fee-inclusive marginal price: the sell price when selling token0, the buy price otherwise.
  /// @param curPosInBin The pool's position in the current bin.
  /// @param curBinDistE6 The pool's `curBinDistFromProvidedPriceE6`: the current bin's lower edge.
  /// @param curLengthE6 `lengthE6` of the current bin.
  /// @param curAddFeeE6 The current bin's added fee in the swap's direction.
  /// @param notionalFeeX64 The pool's notional fee (`FeeMath._notionalFeeX64`).
  function pathReferenceX64(
    uint256 anchorX64,
    bool zeroForOne,
    uint256 curPosInBin,
    int256 curBinDistE6,
    uint256 curLengthE6,
    uint256 curAddFeeE6,
    uint256 notionalFeeX64
  ) internal pure returns (uint256) {
    uint256 fee = FeeMath.binTotalFeeX64(0, curAddFeeE6, notionalFeeX64);
    uint256 marginalX64 = zeroForOne ? Math.mulDiv(anchorX64, Q64 + fee, Q64) : Math.mulDiv(anchorX64, Q64, Q64 + fee);
    // Both terms stay far below 2^255: |distance| < 2^23, length < 2^16, position < 2^104.
    // forge-lint: disable-next-line(unsafe-typecast)
    int256 position = (int256(E6) + curBinDistE6) * int256(MAX_POSITION) + int256(curLengthE6 * curPosInBin);
    if (position <= 0) return 0;
    // forge-lint: disable-next-line(unsafe-typecast)
    return Math.mulDiv(marginalX64, E6 * MAX_POSITION, uint256(position));
  }

  /// @notice Swap input that brings the balances to the shape's ratio, following the swap through the bins it crosses.
  /// @dev The walk prices every bin as the pool does: edges from `path.referenceX64` and the bins' `lengthE6`, the price
  ///      linear in the bin position, each bin's own fee folded in, and the input for an output taken between two prices
  ///      from `SwapMath.calculateRequiredToken0` / `calculateRequiredToken1`. A zero `path.referenceX64` prices every
  ///      bin at `priceX64`.
  ///      Values are kept at `priceX64`. `need` and `needOut` are the shape's whole and output-token requirement, scaled
  ///      to the value held at the start; the balances fit the shape when the output token held is worth
  ///      `needOut * held / need`. Crossing a bin adds its output to the output held, spends the input it costs (so the
  ///      value held drops by what the price path and fees take) and, for a shape bin, moves its output-token
  ///      requirement to the input token at the bin's own prices. The walk finds the bin where the balances reach the
  ///      shape's ratio and solves the fraction of it to take by false position, which is exact up to the curvature the
  ///      linear price adds within that one bin. An empty shape bin moves its requirement without any swap; when that
  ///      alone closes the gap, the swap stops before it. When the path stops short of the shape (`truncated`), the swap
  ///      ends at the path's last bin and a later swap continues from there. Past the farthest shape bin no requirement
  ///      moves, and the rest is bought at the last bin's closing price. A shape that needs none of the input token
  ///      takes the whole input balance.
  /// @param balance0 Scaled token0 held, below `2^128`.
  /// @param balance1 Scaled token1 held, below `2^128`.
  /// @param priceX64 The pool's marginal price for the swap: the sell price when selling token0, the buy price otherwise.
  /// @return amountInScaled Scaled input.
  function swapAmount(
    GroupNeeds memory needs,
    SwapPath memory path,
    uint256 balance0,
    uint256 balance1,
    uint256 priceX64,
    bool zeroForOne
  ) internal pure returns (uint256 amountInScaled) {
    (uint256 totalNeed0, uint256 totalNeed1) = _totalNeeds(needs);
    // One shift for every requirement keeps their proportions while valuing them below 2^128.
    uint256 shift = _shiftBelow128(totalNeed0 > totalNeed1 ? totalNeed0 : totalNeed1);
    uint256 needValue = _value(totalNeed0 >> shift, totalNeed1 >> shift, priceX64);
    Walk memory walk;
    walk.held = _value(balance0, balance1, priceX64);
    if (needValue == 0 || walk.held == 0) return 0;
    uint256 heldValue = walk.held;
    walk.need = heldValue;
    walk.needOut = Math.mulDiv(
      _outputValue(zeroForOne ? totalNeed1 >> shift : totalNeed0 >> shift, priceX64, zeroForOne), heldValue, needValue
    );
    walk.heldOut = _outputValue(zeroForOne ? balance1 : balance0, priceX64, zeroForOne);
    if (walk.needOut <= walk.heldOut) return 0;

    uint256 lastPriceX64 = priceX64;
    int256 edgeDistE6;
    for (uint256 i; i < path.outputBalances.length; i++) {
      Segment memory segment;
      (segment.startX64, segment.endX64, segment.keptX64, edgeDistE6) =
        _segmentPrices(path, i, edgeDistE6, priceX64, zeroForOne);
      segment.output = path.outputBalances[i];
      if (path.outputNeeds[i] != 0) {
        segment.needValue =
          Math.mulDiv(_outputValue(path.outputNeeds[i] >> shift, priceX64, zeroForOne), heldValue, needValue);
      }
      Walk memory crossed = _cross(walk, segment, Q64, priceX64, zeroForOne);
      (uint256 short,) = _gap(crossed);
      if (short == 0) {
        // A shape that needs none of the input token takes all of it.
        if (crossed.need == crossed.needOut) return zeroForOne ? balance0 : balance1;
        return _solveInBin(walk, crossed, segment, priceX64, zeroForOne);
      }
      walk = crossed;
      lastPriceX64 = segment.endX64;
    }
    if (path.truncated) return walk.amountIn;
    if (walk.need == walk.needOut) return zeroForOne ? balance0 : balance1;
    return walk.amountIn + _tailInput(walk, lastPriceX64, priceX64, zeroForOne);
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

  /// @dev Prices at which the swap enters and leaves path bin `i`, the share of the input the bin keeps (the pool takes
  ///      `platformRate / (1 + fee)` of the gross input), and the far edge's distance for the next bin. `edgeDistE6` is
  ///      the far edge of bin `i - 1`.
  function _segmentPrices(SwapPath memory path, uint256 i, int256 edgeDistE6, uint256 priceX64, bool zeroForOne)
    private
    pure
    returns (uint256 startX64, uint256 endX64, uint256 keptX64, int256 nextEdgeDistE6)
  {
    if (path.referenceX64 == 0) return (priceX64, priceX64, Q64, edgeDistE6);
    // Lengths are uint16.
    // forge-lint: disable-next-line(unsafe-typecast)
    int256 length = int256(path.lengthsE6[i]);
    int256 nearDistE6;
    if (i == 0) {
      nextEdgeDistE6 = zeroForOne ? path.curBinDistE6 : path.curBinDistE6 + length;
    } else {
      nearDistE6 = edgeDistE6;
      nextEdgeDistE6 = zeroForOne ? edgeDistE6 - length : edgeDistE6 + length;
    }
    uint256 fee = FeeMath.binTotalFeeX64(0, path.addFeesE6[i], path.notionalFeeX64);
    keptX64 = Q64
      - Math.mulDiv(
        FeeMath.totalFeeOfGrossX64(fee),
        FeeMath.platformPartOfTotalFeeX64(fee, path.notionalFeeX64, path.spreadFeeE6),
        Q64
      );
    startX64 = i == 0 ? priceX64 : _effectiveX64(path.referenceX64, nearDistE6, fee, zeroForOne);
    endX64 = _effectiveX64(path.referenceX64, nextEdgeDistE6, fee, zeroForOne);
  }

  /// @dev Fee-inclusive price at a bin edge `distanceE6` from the reference, as the pool computes it; at least 1.
  function _effectiveX64(uint256 referenceX64, int256 distanceE6, uint256 feeX64, bool zeroForOne)
    private
    pure
    returns (uint256)
  {
    int256 factor = int256(E6) + distanceE6;
    if (factor <= 0) return 1;
    // forge-lint: disable-next-line(unsafe-typecast)
    uint256 edgeX64 = Math.mulDiv(referenceX64, uint256(factor), E6);
    if (edgeX64 > type(uint128).max) edgeX64 = type(uint128).max;
    uint256 priceX64 = FeeMath.effectivePriceX64(edgeX64, feeX64, zeroForOne);
    return priceX64 == 0 ? 1 : priceX64;
  }

  /// @dev The walk after taking the fraction `fractionX64` (of `Q64`) of the segment's output.
  function _cross(Walk memory walk, Segment memory segment, uint256 fractionX64, uint256 priceX64, bool zeroForOne)
    private
    pure
    returns (Walk memory next)
  {
    uint256 output = Math.mulDiv(segment.output, fractionX64, Q64);
    uint256 endX64 = segment.startX64 > segment.endX64
      ? segment.startX64 - Math.mulDiv(segment.startX64 - segment.endX64, fractionX64, Q64)
      : segment.startX64 + Math.mulDiv(segment.endX64 - segment.startX64, fractionX64, Q64);
    uint256 input = zeroForOne
      ? SwapMath.calculateRequiredToken0(output, segment.startX64, endX64)
      : SwapMath.calculateRequiredToken1(output, segment.startX64, endX64);
    uint256 outputValue = _outputValue(output, priceX64, zeroForOne);
    uint256 inputValue = zeroForOne ? _value(input, 0, priceX64) : _value(0, input, priceX64);
    uint256 moved = Math.mulDiv(segment.needValue, fractionX64, Q64);
    if (moved > walk.needOut) moved = walk.needOut;
    // The bin turns into the input token at its own prices, less the platform's part of the fee.
    uint256 movedIn = Math.mulDiv(
      _inputValueAt(moved, priceX64, segment.startX64, zeroForOne) + _inputValueAt(moved, priceX64, endX64, zeroForOne),
      segment.keptX64,
      2 * Q64
    );
    next.held = walk.held + outputValue > inputValue ? walk.held + outputValue - inputValue : 0;
    next.heldOut = walk.heldOut + outputValue;
    next.needOut = walk.needOut - moved;
    next.need = walk.need - moved + movedIn;
    next.amountIn = walk.amountIn + input;
  }

  /// @dev Value of the output token still to buy (`short`), or held beyond the shape's ratio (`over`).
  function _gap(Walk memory walk) private pure returns (uint256 short, uint256 over) {
    uint256 target = walk.need == 0 ? 0 : Math.mulDiv(walk.needOut, walk.held, walk.need);
    if (target > walk.heldOut) return (target - walk.heldOut, 0);
    return (0, walk.heldOut - target);
  }

  /// @dev Input that stops inside the segment where the walk reaches the shape's ratio: false position on the fraction
  ///      taken, between `before` (short) and `crossed` (whole segment, not short).
  function _solveInBin(
    Walk memory before,
    Walk memory crossed,
    Segment memory segment,
    uint256 priceX64,
    bool zeroForOne
  ) private pure returns (uint256) {
    (uint256 shortLow,) = _gap(before);
    (, uint256 overHigh) = _gap(crossed);
    uint256 low;
    uint256 high = Q64;
    Walk memory at = crossed;
    for (uint256 k; k < SOLVE_STEPS; k++) {
      uint256 fraction = low + Math.mulDiv(high - low, shortLow, shortLow + overHigh);
      at = _cross(before, segment, fraction, priceX64, zeroForOne);
      (uint256 short, uint256 over) = _gap(at);
      if (short != 0) (low, shortLow) = (fraction, short);
      else if (over != 0) (high, overHigh) = (fraction, over);
      else break;
    }
    return at.amountIn;
  }

  /// @dev Input that buys the rest of the gap at `lastPriceX64`, past the farthest shape bin where no requirement moves:
  ///      buying output worth `y` costs `r * y` and closes `y * (1 + needOut / need * (r - 1))` of the gap.
  function _tailInput(Walk memory walk, uint256 lastPriceX64, uint256 priceX64, bool zeroForOne)
    private
    pure
    returns (uint256)
  {
    (uint256 short,) = _gap(walk);
    if (short == 0) return 0;
    uint256 cost = _inputValueAt(short, priceX64, lastPriceX64, zeroForOne);
    uint256 denominator = cost >= short
      ? walk.need + Math.mulDiv(walk.needOut, cost - short, short)
      : walk.need - Math.mulDiv(walk.needOut, short - cost, short);
    if (denominator == 0) denominator = 1;
    uint256 bought = Math.mulDiv(short, walk.need, denominator);
    return _inputAmount(_inputValueAt(bought, priceX64, lastPriceX64, zeroForOne), priceX64, zeroForOne);
  }

  /// @dev Value at `priceX64` of the input that buys output worth `outputValue` (at `priceX64`) at `atX64`.
  function _inputValueAt(uint256 outputValue, uint256 priceX64, uint256 atX64, bool zeroForOne)
    private
    pure
    returns (uint256)
  {
    return zeroForOne ? Math.mulDiv(outputValue, priceX64, atX64) : Math.mulDiv(outputValue, atX64, priceX64);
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
