// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;
// forge-lint: disable-start(unsafe-typecast)

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MetricOmmPool} from "@metric-core/MetricOmmPool.sol";
import {PoolExtensions, ExtensionOrders} from "@metric-core/types/PoolExtensionsConfig.sol";
import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {BinState} from "@metric-core/types/PoolStorage.sol";
import {PoolFeeConfig} from "@metric-core/types/FactoryStorage.sol";
import {PoolStateLibrary} from "@metric-core/libraries/PoolStateLibrary.sol";
import {MockERC20} from "@metric-core-test/mocks/MockERC20.sol";
import {ZapMath} from "../../contracts/libraries/ZapMath.sol";
import {PoolInitPreprocessor} from "../../lib/metric-core/test/PoolInitPreprocessor.sol";
import {MetricOmmSimpleRouter} from "../../contracts/MetricOmmSimpleRouter.sol";
import {MetricOmmPoolLiquidityZap} from "../../contracts/MetricOmmPoolLiquidityZap.sol";
import {IMetricOmmSimpleRouter} from "../../contracts/interfaces/IMetricOmmSimpleRouter.sol";
import {IMetricOmmPoolLiquidityAdder} from "../../contracts/interfaces/IMetricOmmPoolLiquidityAdder.sol";
import {IMetricOmmPoolLiquidityZap} from "../../contracts/interfaces/IMetricOmmPoolLiquidityZap.sol";
import {MockWETH9} from "../mocks/MockWETH9.sol";
import {RouterTestFactory} from "../RouterTestFactory.sol";
import {MockPriceProviderRouter} from "./SimpleRouterTestBase.sol";
import {LiquidityHelper} from "./LiquidityHelper.sol";

/// @notice WETH/token pool with 0.2% bins (-10..9), seeded on -8..8 and moved to the middle of bin 0, plus a zap.
abstract contract LiquidityZapTestBase is Test, PoolInitPreprocessor {
  uint256 internal constant Q64 = 2 ** 64;
  uint256 internal constant PRICE = 2000;
  uint16 internal constant BIN_LENGTH_E6 = 2000;
  uint256 internal constant BINS_PER_SIDE = 10;
  int256 internal constant SEED_LOWER = -8;
  int256 internal constant SEED_UPPER = 8;
  uint104 internal constant MINIMAL_OPERATIONAL_LIQUIDITY = 1000;
  uint24 internal constant PROTOCOL_FEE = 1e4;
  uint24 internal constant ADMIN_FEE = 5e3;

  RouterTestFactory internal factoryStub;
  MockWETH9 internal weth;
  MockERC20 internal token1;
  MockPriceProviderRouter internal oracle;
  MetricOmmPool internal pool;
  MetricOmmSimpleRouter internal router;
  LiquidityHelper internal lpContract;
  MetricOmmPoolLiquidityZap internal zap;

  address internal alice = makeAddr("alice");
  address internal bob = makeAddr("bob");
  address internal trader = makeAddr("trader");

  function setUp() public virtual {
    factoryStub = new RouterTestFactory();
    weth = new MockWETH9();
    token1 = new MockERC20("Token1", "TK1", _token1Decimals());
    oracle = new MockPriceProviderRouter();
    oracle.setTokens(address(weth), address(token1));
    _setOraclePrice(PRICE * Q64);

    pool = _deployPool();
    router = new MetricOmmSimpleRouter(address(weth), address(factoryStub));
    lpContract = new LiquidityHelper();
    zap = new MetricOmmPoolLiquidityZap(address(factoryStub), address(weth));

    _seed();
    _fund(trader);
    _fund(alice);
    // Move the pool into the middle of bin 0 so the current bin holds both tokens.
    _buyToken0(_t1(100_000));
  }

  // ============ Setup helpers ============

  /// @dev Scaled token0 and token1 per 1e18 shares of an empty bin; equal share value at the deploy price.
  function _initialDensities() internal pure virtual returns (uint256 density0, uint256 density1) {
    return (1e18, PRICE * 1e18);
  }

  /// @dev Seed shares per bin: 100 token0 (or 200k token1) per bin at the default densities.
  function _seedSharesPerBin() internal pure virtual returns (uint256) {
    return 100e18;
  }

  /// @dev Length of the `i`-th bin on the non-negative (`nonNegative`) or negative side, in 1e6 of the price.
  function _binLengthE6(bool nonNegative, uint256 i) internal pure virtual returns (uint16) {
    (nonNegative, i);
    return BIN_LENGTH_E6;
  }

  function _token1Decimals() internal pure virtual returns (uint8) {
    return 18;
  }

  /// @dev Whole token1 in native units.
  function _t1(uint256 wholeTokens) internal pure returns (uint256) {
    return wholeTokens * 10 ** _token1Decimals();
  }

  function _setOraclePrice(uint256 priceX64) internal {
    oracle.setBidAndAskPrice(uint128(priceX64 * 9995 / 10000), uint128(priceX64 * 10005 / 10000));
  }

  function _deployPool() internal returns (MetricOmmPool deployed) {
    BinState[] memory nn = new BinState[](BINS_PER_SIDE);
    BinState[] memory neg = new BinState[](BINS_PER_SIDE);
    for (uint256 i; i < BINS_PER_SIDE; i++) {
      nn[i].lengthE6 = _binLengthE6(true, i);
      neg[i].lengthE6 = _binLengthE6(false, i);
    }
    (uint256 scale0, uint256 scale1) = _getScaleMultipliers(address(weth), address(token1));
    PoolExtensions memory extensions;
    ExtensionOrders memory extensionOrders;
    (uint256 density0, uint256 density1) = _initialDensities();
    deployed = new MetricOmmPool(
      address(factoryStub),
      address(weth),
      address(token1),
      address(oracle),
      extensions,
      extensionOrders,
      true,
      scale0,
      scale1,
      density0,
      density1,
      MINIMAL_OPERATIONAL_LIQUIDITY,
      PROTOCOL_FEE + ADMIN_FEE,
      0,
      nn,
      neg,
      0,
      type(uint16).max
    );
    factoryStub.registerPool(
      address(deployed),
      PoolFeeConfig({
        protocolSpreadFeeE6: PROTOCOL_FEE, adminSpreadFeeE6: ADMIN_FEE, protocolNotionalFeeE8: 0, adminNotionalFeeE8: 0
      }),
      makeAddr("adminFeeDest"),
      address(this)
    );
  }

  function _seed() internal {
    vm.deal(address(this), 10_000 ether);
    weth.deposit{value: 10_000 ether}();
    // forge-lint: disable-next-line(erc20-unchecked-transfer)
    weth.transfer(address(lpContract), 10_000 ether);
    token1.mint(address(lpContract), _t1(100_000_000));
    vm.startPrank(address(lpContract));
    weth.approve(address(pool), type(uint256).max);
    token1.approve(address(pool), type(uint256).max);
    vm.stopPrank();
    lpContract.addLiquidityRange(address(pool), 0, SEED_LOWER, SEED_UPPER, _seedSharesPerBin());
  }

  function _fund(address account) internal {
    vm.deal(account, 100_000 ether);
    vm.startPrank(account);
    weth.deposit{value: 50_000 ether}();
    weth.approve(address(zap), type(uint256).max);
    weth.approve(address(router), type(uint256).max);
    token1.approve(address(zap), type(uint256).max);
    token1.approve(address(router), type(uint256).max);
    vm.stopPrank();
    token1.mint(account, _t1(500_000_000));
  }

  function _buyToken0(uint256 token1In) internal {
    vm.prank(trader);
    router.exactInputSingle(
      IMetricOmmSimpleRouter.ExactInputSingleParams({
        pool: address(pool),
        tokenIn: address(token1),
        tokenOut: address(weth),
        zeroForOne: false,
        amountIn: uint128(token1In),
        amountOutMinimum: 0,
        recipient: trader,
        deadline: type(uint256).max,
        priceLimitX64: type(uint128).max,
        extensionData: ""
      })
    );
  }

  function _sellToken0(uint256 token0In) internal {
    vm.prank(trader);
    router.exactInputSingle(
      IMetricOmmSimpleRouter.ExactInputSingleParams({
        pool: address(pool),
        tokenIn: address(weth),
        tokenOut: address(token1),
        zeroForOne: true,
        amountIn: uint128(token0In),
        amountOutMinimum: 0,
        recipient: trader,
        deadline: type(uint256).max,
        priceLimitX64: 0,
        extensionData: ""
      })
    );
  }

  /// @dev Replaces the pool (and the zap) with one seeded `sharesPerBin[i]` in bin `SEED_LOWER + i`; zero leaves a
  ///      bin empty. The current bin stays where the deploy puts it.
  function _reseed(uint256[] memory sharesPerBin) internal {
    pool = _deployPool();
    zap = new MetricOmmPoolLiquidityZap(address(factoryStub), address(weth));
    vm.startPrank(address(lpContract));
    weth.approve(address(pool), type(uint256).max);
    token1.approve(address(pool), type(uint256).max);
    vm.stopPrank();
    for (uint256 i; i < sharesPerBin.length; i++) {
      int256 bin = SEED_LOWER + int256(i);
      if (sharesPerBin[i] != 0) lpContract.addLiquidityRange(address(pool), 1, bin, bin, sharesPerBin[i]);
    }
    _fund(trader);
    _fund(alice);
  }

  // ============ Zap helpers ============

  function _uniform(int256 lower, int256 upper, uint256 weight) internal pure returns (LiquidityDelta memory d) {
    uint256 n = uint256(upper - lower + 1);
    d.binIdxs = new int256[](n);
    d.shares = new uint256[](n);
    for (uint256 i; i < n; i++) {
      d.binIdxs[i] = lower + int256(i);
      d.shares[i] = weight;
    }
  }

  function _openBounds() internal pure returns (IMetricOmmPoolLiquidityAdder.BinPositionBounds memory) {
    return IMetricOmmPoolLiquidityAdder.BinPositionBounds({
      minimalCurBin: type(int16).min,
      minimalPosition: 0,
      maximalCurBin: type(int16).max,
      maximalPosition: type(uint104).max
    });
  }

  function _params(LiquidityDelta memory weights, uint256 amount0, uint256 amount1, uint32 maxDeviationE6)
    internal
    view
    returns (IMetricOmmPoolLiquidityZap.ZapInParams memory p)
  {
    p.pool = address(pool);
    p.owner = alice;
    p.salt = 7;
    p.weights = weights;
    p.amount0In = amount0;
    p.amount1In = amount1;
    p.minSellPriceX64 = 0;
    p.maxBuyPriceX64 = type(uint128).max;
    p.maxDeviationE6 = maxDeviationE6;
    p.binPositionBounds = _openBounds();
    p.refundTo = alice;
    p.deadline = type(uint256).max;
  }

  /// @dev `estimateZapSwap` request for `weights` and the inputs, with the deviation limit and `skipSmallBins`.
  function _estimateParams(
    LiquidityDelta memory weights,
    uint256 amount0,
    uint256 amount1,
    uint32 maxDeviationE6,
    bool skipSmallBins
  ) internal view returns (IMetricOmmPoolLiquidityZap.ZapInParams memory p) {
    p = _params(weights, amount0, amount1, maxDeviationE6);
    p.skipSmallBins = skipSmallBins;
  }

  function _zap(IMetricOmmPoolLiquidityZap.ZapInParams memory p)
    internal
    returns (IMetricOmmPoolLiquidityZap.ZapInResult memory r)
  {
    if (p.valueWeights) _recordEntryValuePerShare(p);
    vm.prank(alice);
    r = zap.zapIn(p);
  }

  /// @dev Checks the accounting of a finished zap: nothing stays on the zap, the owner holds the minted shares, inputs
  ///      plus swap flows equal deposits plus refunds, and the reported deviation matches the pool state.
  function _assertSettled(
    IMetricOmmPoolLiquidityZap.ZapInParams memory p,
    IMetricOmmPoolLiquidityZap.ZapInResult memory r
  ) internal {
    assertEq(weth.balanceOf(address(zap)), 0, "zap weth");
    assertEq(token1.balanceOf(address(zap)), 0, "zap token1");
    assertEq(address(zap).balance, 0, "zap eth");
    for (uint256 i; i < p.weights.binIdxs.length; i++) {
      int16 bin = int16(p.weights.binIdxs[i]);
      assertGe(PoolStateLibrary._positionBinShares(address(pool), p.owner, p.salt, bin), r.shares[i], "shares");
    }
    assertEq(int256(r.amount0Deposited + r.refund0), int256(p.amount0In) + r.swapDelta0, "token0 conservation");
    assertEq(int256(r.amount1Deposited + r.refund1), int256(p.amount1In) + r.swapDelta1, "token1 conservation");
    assertApproxEqAbs(r.deviationE6, _deviationFromPoolE6(p, r), 2, "deviation matches pool state");
  }

  /// @dev Value per share of each shape bin before the zap, at the pool's mid price, times `2^64`: value weights are
  ///      proportions of value at that price.
  uint256[] internal entryValuePerShare;

  function _recordEntryValuePerShare(IMetricOmmPoolLiquidityZap.ZapInParams memory p) internal {
    (uint128 sell, uint128 buy) = pool.getSellAndBuyPrices();
    uint256 mid = (uint256(sell) + uint256(buy)) / 2;
    (int16 curBinIdx, uint104 curPosInBin) = _curBin();
    (uint256 density0, uint256 density1) = _initialDensities();
    uint256 n = p.weights.binIdxs.length;
    entryValuePerShare = new uint256[](n);
    for (uint256 i; i < n; i++) {
      int16 bin = int16(p.weights.binIdxs[i]);
      (uint104 t0, uint104 t1,,,) = PoolStateLibrary._binState(address(pool), bin);
      ZapMath.BinComposition memory c = ZapMath.binComposition(
        t0, t1, PoolStateLibrary._binTotalShares(address(pool), bin), bin, curBinIdx, curPosInBin, density0, density1
      );
      entryValuePerShare[i] = Math.mulDiv(c.num0, mid, c.den) + Math.mulDiv(c.num1, Q64, c.den);
    }
  }

  /// @dev Deviation recomputed from pool state after the deposit, at the pool's current mid price: the position's value
  ///      per bin (its shares times the bin's value per share, unchanged by a proportional add) against the weights
  ///      times the same value per share (or the weights themselves with `valueWeights`), plus the refund.
  function _deviationFromPoolE6(
    IMetricOmmPoolLiquidityZap.ZapInParams memory p,
    IMetricOmmPoolLiquidityZap.ZapInResult memory r
  ) internal returns (uint256) {
    (uint128 sell, uint128 buy) = pool.getSellAndBuyPrices();
    uint256 mid = (uint256(sell) + uint256(buy)) / 2;
    (uint256 scale0, uint256 scale1) = _getScaleMultipliers(address(weth), address(token1));
    uint256 n = p.weights.binIdxs.length;
    uint256[] memory actual = new uint256[](n);
    uint256[] memory wanted = new uint256[](n);
    uint256 refund = Math.mulDiv(r.refund0 * scale0, mid, Q64) + r.refund1 * scale1;
    uint256 total = refund;
    uint256 wantedTotal;
    for (uint256 i; i < n; i++) {
      int16 bin = int16(p.weights.binIdxs[i]);
      (uint104 t0, uint104 t1,,,) = PoolStateLibrary._binState(address(pool), bin);
      uint256 binShares = PoolStateLibrary._binTotalShares(address(pool), bin);
      uint256 binValue = Math.mulDiv(t0, mid, Q64) + t1;
      actual[i] = Math.mulDiv(r.shares[i], binValue, binShares);
      // Share weights request shares at the bin's value per share. Value weights request their own proportions of
      // value at the entry price, so shares in proportion to the weights over the entry value per share; those shares
      // are valued now. Weights may be small integers, and 2^96 keeps those values from rounding to zero.
      wanted[i] = p.valueWeights
        ? Math.mulDiv(p.weights.shares[i] << 96, Math.mulDiv(binValue, Q64, binShares), entryValuePerShare[i])
        : Math.mulDiv(p.weights.shares[i] << 96, binValue, binShares);
      total += actual[i];
      wantedTotal += wanted[i];
    }
    uint256 sumWad = Math.mulDiv(refund, 1e18, total);
    for (uint256 i; i < n; i++) {
      uint256 a = Math.mulDiv(actual[i], 1e18, total);
      uint256 b = Math.mulDiv(wanted[i], 1e18, wantedTotal);
      sumWad += a > b ? a - b : b - a;
    }
    return sumWad * 1e6 / 2e18;
  }

  function _curBin() internal view returns (int16 curBinIdx, uint104 curPosInBin) {
    (, curBinIdx, curPosInBin,,,,) = PoolStateLibrary._slot0(address(pool));
  }
}
