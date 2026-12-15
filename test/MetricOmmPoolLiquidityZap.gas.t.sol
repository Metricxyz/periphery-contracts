// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/console2.sol";
import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {MetricOmmPoolLiquidityAdder} from "../contracts/MetricOmmPoolLiquidityAdder.sol";
import {IMetricOmmPoolLiquidityZap} from "../contracts/interfaces/IMetricOmmPoolLiquidityZap.sol";
import {IMetricOmmSimpleRouter} from "../contracts/interfaces/IMetricOmmSimpleRouter.sol";
import {LiquidityZapTestBase} from "./helpers/LiquidityZapTestBase.sol";

/// @notice Gas of `zapIn` by scenario, next to the same deposit made by hand: the zap's first swap through
///         `MetricOmmSimpleRouter.exactInputSingle`, then `MetricOmmPoolLiquidityAdder.addLiquidityWeighted` with
///         the resulting balances. Figures are execution gas of the calls, without the 21,000 a transaction adds (the
///         manual path is two transactions). Run with `-vv` to print the table; the assertions only bound the zap's
///         cost so a regression fails.
contract MetricOmmPoolLiquidityZapGasTest is LiquidityZapTestBase {
  MetricOmmPoolLiquidityAdder internal adder;

  function setUp() public override {
    super.setUp();
    adder = new MetricOmmPoolLiquidityAdder(address(factoryStub), address(weth));
    vm.startPrank(alice);
    weth.approve(address(adder), type(uint256).max);
    token1.approve(address(adder), type(uint256).max);
    vm.stopPrank();
  }

  // ============ Without a swap ============

  function test_gas_noSwap_oneBin() public {
    _measure("no swap, 1 bin", _params(_uniform(1, 1, 1e18), 10 ether, 0, 0), 300_000);
  }

  function test_gas_noSwap_fiveBins() public {
    _measure("no swap, 5 bins", _params(_uniform(1, 5, 1e18), 10 ether, 0, 0), 450_000);
  }

  function test_gas_noSwap_elevenBins() public {
    // Any deviation passes, so the zap deposits the input as it is.
    _measure("no swap, 11 bins", _params(_uniform(-5, 5, 1e18), 10 ether, _t1(20_000), 1e6), 700_000);
  }

  // ============ One swap ============

  function test_gas_swap_withinCurrentBin() public {
    _measure("swap within the current bin, 11 bins", _params(_uniform(-5, 5, 1e18), 10 ether, 0, 0), 950_000);
  }

  function test_gas_swap_acrossThreeBins() public {
    _measure("swap across ~3 bins, 11 bins", _params(_uniform(-5, 5, 1e18), 1000 ether, 0, 0), 1_000_000);
  }

  function test_gas_swap_acrossEightBins() public {
    // A token1-only shape below the seeded range: the swap sells the input through every bin on the way.
    _measure("swap across ~8 bins, 3 bins", _params(_uniform(-9, -7, 1e18), 1000 ether, 0, 0), 1_000_000);
  }

  function test_gas_swap_valueWeights() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 10 ether, 0, 0);
    p.valueWeights = true;
    _measure("swap, value weights, 11 bins", p, 950_000);
  }

  function test_gas_swap_limits() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 10 ether, 0, 1e6);
    p.maxRefundValue = _t1(1);
    p.maxScaleDiffE6 = 100;
    _measure("swap, refund and scale limits, 11 bins", p, 950_000);
  }

  function test_gas_swap_skipSmallBins() public {
    LiquidityDelta memory w = _uniform(-5, 5, 1e18);
    w.shares[3] = 900;
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(w, 10 ether, 0, 10_000);
    p.skipSmallBins = true;
    _measure("swap, skipSmallBins with a skipped bin, 11 bins", p, 950_000);
  }

  function test_gas_swap_nativeEth() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 10 ether, 0, 0);
    uint256 gasBefore = gasleft();
    vm.prank(alice);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = zap.zapIn{value: 10 ether}(p);
    uint256 zapGas = gasBefore - gasleft();
    console2.log("| native ETH, swap, 11 bins | %d | swaps %d |", zapGas, r.swapCount);
    assertLt(zapGas, 1_050_000, "zap gas");
  }

  // ============ A correcting swap ============

  /// @dev Bins with different added sell fees and a swap that ends inside a shape bin: the first swap is off by the
  ///      oracle's base fee times the fee difference, and the zap corrects with a second one.
  function test_gas_twoSwaps_correction() public {
    vm.startPrank(address(factoryStub));
    for (int16 bin = -10; bin < 10; bin++) {
      // forge-lint: disable-next-line(unsafe-typecast)
      pool.setBinAdditionalFees(bin, 1000, uint16((uint256(int256(bin) + 10) * 1291) % 3001));
    }
    vm.stopPrank();
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-7, -3, 1e18), 251.99 ether, _t1(95_996), 10);
    uint256 swaps = _measure("two swaps (correction), 5 bins", p, 1_100_000);
    assertEq(swaps, 2, "two swaps");
  }

  // ============ Estimate ============

  function test_gas_estimateZapSwap() public {
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(_uniform(-5, 5, 1e18), 1000 ether, 0, 0);
    uint256 gasBefore = gasleft();
    zap.estimateZapSwap(p);
    uint256 used = gasBefore - gasleft();
    console2.log("| estimateZapSwap, swap across ~3 bins, 11 bins | %d | - |", used);
    assertLt(used, 400_000, "estimate gas");
  }

  // ============ Helpers ============

  /// @dev Gas of the zap and of the manual path for `p` from the same state; logs one table row and returns the
  ///      zap's swap count.
  function _measure(string memory name, IMetricOmmPoolLiquidityZap.ZapInParams memory p, uint256 zapBudget)
    internal
    returns (uint256 swapCount)
  {
    (bool swapNeeded, bool zeroForOne, uint256 amountIn) = zap.estimateZapSwap(p);
    (int16 binBefore,) = _curBin();
    uint256 snapshot = vm.snapshotState();

    vm.prank(alice);
    uint256 gasBefore = gasleft();
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = zap.zapIn(p);
    uint256 zapGas = gasBefore - gasleft();
    (int16 binAfter,) = _curBin();
    swapCount = r.swapCount;
    vm.revertToState(snapshot);

    // A bin below the pool's minimum cannot be added by hand; the manual path does not apply.
    uint256 manualGas = p.skipSmallBins ? 0 : _manual(p, swapNeeded, zeroForOne, amountIn);
    int256 crossed = binAfter > binBefore ? binAfter - binBefore : binBefore - binAfter;
    console2.log(string.concat("| ", name, " | %d | %d | swaps %d"), zapGas, manualGas, r.swapCount);
    console2.log("    bins moved %d", uint256(crossed));
    assertLt(zapGas, zapBudget, "zap gas");
  }

  /// @dev The zap's first swap through the router, then a weighted add of what is left.
  function _manual(IMetricOmmPoolLiquidityZap.ZapInParams memory p, bool swapNeeded, bool zeroForOne, uint256 amountIn)
    internal
    returns (uint256 used)
  {
    uint256 balance0 = p.amount0In;
    uint256 balance1 = p.amount1In;
    if (swapNeeded) {
      uint256 w0 = weth.balanceOf(alice);
      uint256 t1 = token1.balanceOf(alice);
      vm.startPrank(alice);
      uint256 gasBefore = gasleft();
      router.exactInputSingle(
        IMetricOmmSimpleRouter.ExactInputSingleParams({
          pool: address(pool),
          tokenIn: zeroForOne ? address(weth) : address(token1),
          tokenOut: zeroForOne ? address(token1) : address(weth),
          zeroForOne: zeroForOne,
          // forge-lint: disable-next-line(unsafe-typecast)
          amountIn: uint128(amountIn),
          amountOutMinimum: 0,
          recipient: alice,
          deadline: type(uint256).max,
          priceLimitX64: zeroForOne ? 0 : type(uint128).max,
          extensionData: ""
        })
      );
      used = gasBefore - gasleft();
      vm.stopPrank();
      balance0 = uint256(int256(balance0) + int256(weth.balanceOf(alice)) - int256(w0));
      balance1 = uint256(int256(balance1) + int256(token1.balanceOf(alice)) - int256(t1));
    }
    vm.prank(alice);
    uint256 addBefore = gasleft();
    adder.addLiquidityWeighted(address(pool), alice, 7, p.weights, balance0, balance1, _openBounds(), "");
    used += addBefore - gasleft();
  }
}
