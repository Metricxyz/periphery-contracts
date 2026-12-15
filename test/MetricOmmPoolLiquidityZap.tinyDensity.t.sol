// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {IMetricOmmPoolLiquidityZap} from "../contracts/interfaces/IMetricOmmPoolLiquidityZap.sol";
import {LiquidityZapTestBase} from "./helpers/LiquidityZapTestBase.sol";

/// @notice Pool at the smallest initial densities (one scaled unit per 1e18 shares, so a share is worth 1e-18 scaled
///         units) with small integer weights: the zap scales weights to its cap, so the shape keeps its proportions.
contract MetricOmmPoolLiquidityZapTinyDensityTest is LiquidityZapTestBase {
  function _initialDensities() internal pure override returns (uint256, uint256) {
    return (1, PRICE);
  }

  function _seedSharesPerBin() internal pure override returns (uint256) {
    return 100e36;
  }

  function test_zapIn_smallWeightsOneSided() public {
    LiquidityDelta memory w = _uniform(2, 3, 1);
    w.shares[1] = 2;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 3 ether, 0, 0);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertEq(r.swapCount, 0, "no swap");
    assertEq(r.deviationE6, 0, "deviation");
    assertApproxEqRel(r.shares[1], 2 * r.shares[0], 1e9, "shares follow weights");
    assertLe(r.refund0, 10, "refund0");
    _assertSettled(p, r);
  }

  function test_zapIn_smallWeightsAroundPrice() public {
    LiquidityDelta memory w = _uniform(-3, 3, 1);
    for (uint256 i; i < w.shares.length; i++) {
      w.shares[i] = i + 1;
    }
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 4 ether, 0, 5000);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = _zap(p);

    assertGt(r.swapCount, 0, "swapped");
    assertLe(r.deviationE6, 5000, "deviation");
    assertLe(r.refund0, 10, "refund0");
    assertLe(r.refund1, 10, "refund1");
    _assertSettled(p, r);
  }
}
