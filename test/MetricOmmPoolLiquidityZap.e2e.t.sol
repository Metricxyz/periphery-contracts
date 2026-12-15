// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MetricOmmPool} from "@metric-core/MetricOmmPool.sol";
import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {IMetricOmmPoolLiquidityZap} from "../contracts/interfaces/IMetricOmmPoolLiquidityZap.sol";
import {LiquidityZapTestBase} from "./helpers/LiquidityZapTestBase.sol";

/// @notice End-to-end zaps on a pool configured as in production: an oracle spread (the base fee), a platform share,
///         a notional fee, its own added fees per bin and side, and bins of different lengths. Each run picks a shape,
///         an input and the options, and checks that the zap lands the deposit on the shape within tolerance, that its
///         first swap is the one `estimateZapSwap` reports, that every token is accounted for, and that the swap costs
///         no more than its fees and the price it moves.
/// @dev The swap is sized without the oracle's base fee, which is not readable outside a swap: where the crossed bins'
///      added fees differ it is off by about `baseFee * addFeeDifference` of its size (here up to 1.5 ppm). When the
///      swap ends inside a shape bin, that bin becomes the current one and forms a group of its own, and the deposit's
///      deviation is far more sensitive to the swap size (about 2e4 ppm per bp here), so that error can leave more
///      than 10 ppm and the zap corrects with a second swap. With the same added fee in every bin the first swap
///      lands within tolerance.
contract MetricOmmPoolLiquidityZapE2ETest is LiquidityZapTestBase {
  /// @dev Notional fee in 1e8 units (3 bp).
  uint24 internal constant NOTIONAL_FEE_E8 = 300;
  /// @dev Largest added fee per bin and side in 1e6 units (30 bp).
  uint16 internal constant MAX_ADD_FEE_E6 = 3000;
  /// @dev Oracle half-spread (5 bp) plus the largest fee a bin charges: base, added and notional, in 1e6 units.
  uint256 internal constant MAX_SWAP_COST_E6 = 500 + 500 + MAX_ADD_FEE_E6 + 30;

  function setUp() public virtual override {
    super.setUp();
    vm.startPrank(address(factoryStub));
    pool.setPoolFees(PROTOCOL_FEE + ADMIN_FEE, NOTIONAL_FEE_E8);
    for (int16 bin = -10; bin < 10; bin++) {
      // forge-lint: disable-next-line(unsafe-typecast)
      uint256 k = uint256(int256(bin) + 10);
      // forge-lint: disable-next-line(unsafe-typecast)
      pool.setBinAdditionalFees(
        bin, uint16((k * 733) % (MAX_ADD_FEE_E6 + 1)), uint16((k * 1291) % (MAX_ADD_FEE_E6 + 1))
      );
    }
    vm.stopPrank();
  }

  /// @dev Lengths from 0.1% to 0.34% of the price, different on each side.
  function _binLengthE6(bool nonNegative, uint256 i) internal pure virtual override returns (uint16) {
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint16(1000 + ((i * (nonNegative ? 7 : 3)) % 7) * 400);
  }

  struct Case {
    uint256 seed;
    bool sellToken0;
    uint256 inputValueE18;
    uint256 otherTokenPct;
    bool valueWeights;
    bool skipSmallBins;
    bool limits;
    bool flatFees;
    uint256 toleranceE6;
  }

  function testFuzz_zapIn_reachesShape(
    uint256 seed,
    bool sellToken0,
    uint256 inputValueE18,
    uint256 otherTokenPct,
    bool valueWeights,
    bool skipSmallBins,
    bool limits,
    bool flatFees,
    uint256 toleranceSel
  ) public {
    Case memory c = Case({
      seed: seed,
      sellToken0: sellToken0,
      // 0.01 to 300 ETH worth; the pool holds about 1,700 ETH worth across its seeded bins.
      inputValueE18: bound(inputValueE18, 0.01 ether, 300 ether),
      otherTokenPct: bound(otherTokenPct, 0, 40),
      valueWeights: valueWeights,
      skipSmallBins: skipSmallBins,
      limits: limits,
      flatFees: flatFees,
      toleranceE6: [uint256(10), 1000, 10_000][toleranceSel % 3]
    });
    _run(c);
  }

  function _run(Case memory c) internal {
    if (c.flatFees) {
      vm.startPrank(address(factoryStub));
      for (int16 bin = -10; bin < 10; bin++) {
        pool.setBinAdditionalFees(bin, 1700, 2300);
      }
      vm.stopPrank();
    }
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _case(c);
    (bool swapNeeded, bool zeroForOne, uint256 amountIn) = zap.estimateZapSwap(p);
    uint256 midBefore = _mid();

    // The first swap is the estimate's, to the wei.
    if (swapNeeded) {
      vm.expectCall(
        address(pool),
        // forge-lint: disable-next-line(unsafe-typecast)
        abi.encodeWithSelector(MetricOmmPool.swap.selector, address(zap), zeroForOne, int128(int256(amountIn)))
      );
    }
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(swapNeeded, r.swapCount != 0, "estimate: swap needed");
    assertLe(r.swapCount, c.flatFees ? 1 : 2, "one swap, a second for the base fee's error");
    // On the shape within tolerance; nothing stays on the zap and every token is accounted for.
    assertLe(r.deviationE6, p.maxDeviationE6, "deviation");
    _assertSettled(p, r);

    // The swaps cost their fees and the price they move, no more.
    if (r.swapCount != 0 && (r.swapDelta0 < 0) == zeroForOne) {
      uint256 midAfter = _mid();
      uint256 moveE6 = (midAfter > midBefore ? midAfter - midBefore : midBefore - midAfter) * 1e6 / midBefore;
      (uint256 paidValue, uint256 gotValue) = r.swapDelta0 < 0
        ? (_value1(uint256(-r.swapDelta0), 0, midBefore), _value1(0, uint256(r.swapDelta1), midBefore))
        : (_value1(0, uint256(-r.swapDelta1), midBefore), _value1(uint256(r.swapDelta0), 0, midBefore));
      uint256 cost = paidValue > gotValue ? paidValue - gotValue : 0;
      assertLe(cost * 1e6, paidValue * (MAX_SWAP_COST_E6 + moveE6) + 1e6, "swap cost within fees and price move");
    }
  }

  function _case(Case memory c) internal view returns (IMetricOmmPoolLiquidityZap.ZapInParams memory p) {
    // A shape of 1 to 11 bins within the seeded range [-8, 8]: below, around or above the current bin.
    int256 lower = -8 + int256(c.seed % 9);
    uint256 width = 1 + (c.seed >> 8) % 11;
    int256 upper = lower + int256(width) - 1;
    if (upper > 8) upper = 8;
    LiquidityDelta memory w = _uniform(lower, upper, 1e18);
    if ((c.seed >> 16) % 2 == 1) {
      for (uint256 i; i < w.shares.length; i++) {
        w.shares[i] = 1e18 * (1 + (c.seed >> (17 + 2 * i)) % 4);
      }
    }

    // The input mostly in one token, with up to 40% of its value in the other.
    uint256 mainValue = c.inputValueE18 * (100 - c.otherTokenPct) / 100;
    uint256 otherValue = c.inputValueE18 - mainValue;
    uint256 amount0 = c.sellToken0 ? mainValue : otherValue;
    uint256 amount1 = _t1(PRICE) * (c.sellToken0 ? otherValue : mainValue) / 1e18;

    // forge-lint: disable-next-line(unsafe-typecast)
    p = _params(w, amount0, amount1, uint32(c.toleranceE6));
    p.valueWeights = c.valueWeights;
    p.skipSmallBins = c.skipSmallBins;
    if (c.limits) {
      // Refund at most 0.1% of the input, and the two groups' scales within 1% of each other.
      p.maxRefundValue = _t1(PRICE) * c.inputValueE18 / 1e18 / 1000;
      p.maxScaleDiffE6 = 10_000;
    }
  }

  function _mid() internal returns (uint256) {
    (uint128 sell, uint128 buy) = pool.getSellAndBuyPrices();
    return (uint256(sell) + uint256(buy)) / 2;
  }

  /// @dev Value in native token1 at `midX64` (scaled token1 per scaled token0 with 64 fractional bits).
  function _value1(uint256 amount0, uint256 amount1, uint256 midX64) internal view returns (uint256) {
    (uint256 scale0, uint256 scale1) = _getScaleMultipliers(address(weth), address(token1));
    return Math.mulDiv(amount0 * scale0, midX64, Q64) / scale1 + amount1;
  }
}

/// @notice The same runs with a 6-decimal token1, so native and scaled units differ.
contract MetricOmmPoolLiquidityZapE2ESixDecimalsTest is MetricOmmPoolLiquidityZapE2ETest {
  function _token1Decimals() internal pure override returns (uint8) {
    return 6;
  }
}
