// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;
// forge-lint: disable-start(unsafe-typecast)

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IMetricOmmPool, PoolImmutables} from "@metric-core/interfaces/IMetricOmmPool/IMetricOmmPool.sol";
import {LiquidityDelta} from "@metric-core/types/PoolOperation.sol";
import {PoolStateLibrary} from "@metric-core/libraries/PoolStateLibrary.sol";
import {MetricOmmPoolLiquidityZap} from "../../contracts/MetricOmmPoolLiquidityZap.sol";
import {IMetricOmmPoolLiquidityAdder} from "../../contracts/interfaces/IMetricOmmPoolLiquidityAdder.sol";
import {IMetricOmmPoolLiquidityZap} from "../../contracts/interfaces/IMetricOmmPoolLiquidityZap.sol";
import {IPeripheryPayments} from "../../contracts/interfaces/IPeripheryPayments.sol";

/// @notice Zap against live Ethereum pools of the production factory on a local fork.
/// @dev Runs only with `ZAP_FORK_RPC_URL` set; without it every test is skipped. The pools' providers reject quotes
///      older than a few seconds, so fork at a block right after a price push, for example:
///        anvil --fork-url <ethereum rpc> --fork-block-number <block> --port 8547
///        ZAP_FORK_RPC_URL=http://127.0.0.1:8547 forge test --match-path test/fork/MetricOmmPoolLiquidityZap.fork.t.sol -vv
///      A pool that is paused or whose provider does not answer at that block is skipped.
contract MetricOmmPoolLiquidityZapForkTest is Test {
  address internal constant FACTORY = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;
  address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

  address internal constant WETH_USDC = 0xE9c19e5Bd10E5096519fe1D2a9D783F79B8211Da;
  address internal constant WETH_USDT = 0x99125A7187D8a730345b0BF9Ba5aF7465e58292E;
  address internal constant WBTC_USDC = 0x3DBD8a4ceD0BaC16e9068DA6924A1f1F872754bb;
  address internal constant CBBTC_USDC = 0x4569F53B00f3250BDA1328240e8e713AFbd1f787;
  address internal constant LINK_USDC = 0xDa1264B94dc91b38b02fa4B15c3c2dD254113A92;
  address internal constant AAVE_USDC = 0xB983153F242aed756Ba7B6f03536a6fbAB31779a;
  address internal constant QNT_USDC = 0x8a6f55e8dAB9cc15F6E1b9B1C33B4B999784e60E;

  uint256 internal constant Q64 = 2 ** 64;
  uint32 internal constant TOLERANCE_E6 = 5000;

  enum Input {
    Token0,
    Token1,
    Mixed
  }

  /// @dev Live pool data the scenarios need.
  struct PoolCtx {
    address pool;
    address token0;
    address token1;
    uint256 dec0;
    uint256 dec1;
    uint256 midX64;
    uint256 tvl1;
    int256 lowest;
    int256 highest;
    int256 cur;
    string name;
  }

  MetricOmmPoolLiquidityZap internal zap;
  address internal alice = makeAddr("alice");
  bool internal forked;

  function setUp() public {
    string memory rpc = vm.envOr("ZAP_FORK_RPC_URL", string(""));
    if (bytes(rpc).length == 0) return;
    vm.createSelectFork(rpc);
    forked = true;
    zap = new MetricOmmPoolLiquidityZap(FACTORY, WETH);
  }

  // ============ Pools ============

  function test_fork_wethUsdc() public {
    _runPool(WETH_USDC);
  }

  function test_fork_wethUsdt() public {
    _runPool(WETH_USDT);
  }

  function test_fork_wbtcUsdc() public {
    _runPool(WBTC_USDC);
  }

  function test_fork_cbbtcUsdc() public {
    _runPool(CBBTC_USDC);
  }

  function test_fork_linkUsdc() public {
    _runPool(LINK_USDC);
  }

  function test_fork_aaveUsdc() public {
    _runPool(AAVE_USDC);
  }

  function test_fork_qntUsdc() public {
    _runPool(QNT_USDC);
  }

  /// @dev Half of each pool's value from one token into the current bin +-1: exercises corrections and pool guards.
  function test_fork_stress_halfOfPoolValue() public {
    address[7] memory pools = [WETH_USDC, WETH_USDT, WBTC_USDC, CBBTC_USDC, LINK_USDC, AAVE_USDC, QNT_USDC];
    for (uint256 i; i < pools.length; i++) {
      PoolCtx memory c = _ctx(pools[i]);
      uint256 snapshot = vm.snapshotState();
      _scenario(c, Input.Token0, c.tvl1 / 2, 1);
      vm.revertToState(snapshot);
      _scenario(c, Input.Token1, c.tvl1 / 2, 1);
      vm.revertToState(snapshot);
    }
  }

  function test_fork_wethUsdc_nativeEth() public {
    PoolCtx memory c = _ctx(WETH_USDC);
    uint256 amount0 = _toToken0(c, c.tvl1 / 50);
    LiquidityDelta memory w = _shape(c, 3);
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(c, w, amount0, 0);
    p.refundTo = address(zap);
    bytes[] memory calls = new bytes[](4);
    calls[0] = abi.encodeCall(IMetricOmmPoolLiquidityZap.zapIn, (p));
    calls[1] = abi.encodeCall(IPeripheryPayments.unwrapWETH9, (0, alice));
    calls[2] = abi.encodeCall(IPeripheryPayments.sweepToken, (c.token1, 0, alice));
    calls[3] = abi.encodeCall(IPeripheryPayments.refundETH, ());

    vm.deal(alice, amount0 + 1 ether);
    vm.prank(alice);
    bytes[] memory results = zap.multicall{value: amount0 + 1 ether}(calls);
    IMetricOmmPoolLiquidityZap.ZapInResult memory r = abi.decode(results[0], (IMetricOmmPoolLiquidityZap.ZapInResult));

    assertEq(IERC20Metadata(WETH).balanceOf(address(zap)), 0, "zap weth");
    assertEq(IERC20Metadata(c.token1).balanceOf(address(zap)), 0, "zap token1");
    assertEq(address(zap).balance, 0, "zap eth");
    _assertDust(c, r, c.tvl1 / 50);
    _log(c, "ETH multicall", c.tvl1 / 50, r);
  }

  // ============ Scenarios ============

  function _runPool(address pool) internal {
    PoolCtx memory c = _ctx(pool);
    uint256 snapshot = vm.snapshotState();
    // 2% of the pool's value into the current bin +-3, from each input mix.
    _scenario(c, Input.Token0, c.tvl1 / 50, 3);
    vm.revertToState(snapshot);
    _scenario(c, Input.Token1, c.tvl1 / 50, 3);
    vm.revertToState(snapshot);
    _scenario(c, Input.Mixed, c.tvl1 / 50, 3);
    vm.revertToState(snapshot);
    // 10% of the pool's value into the current bin +-1.
    _scenario(c, Input.Token1, c.tvl1 / 10, 1);
  }

  function _scenario(PoolCtx memory c, Input input, uint256 value1, int256 halfWidth) internal {
    (uint256 amount0, uint256 amount1) = _amounts(c, input, value1);
    LiquidityDelta memory w = _shape(c, halfWidth);
    _fund(c, amount0, amount1);

    (bool swapNeeded,, uint256 estimate) =
      zap.estimateZapSwap(_estimateParams(c, w, amount0, amount1, TOLERANCE_E6, false));
    IMetricOmmPoolLiquidityZap.ZapInParams memory p = _params(c, w, amount0, amount1);
    _protect(c, p);

    vm.prank(alice);
    uint256 gasBefore = gasleft();
    try zap.zapIn(p) returns (IMetricOmmPoolLiquidityZap.ZapInResult memory r) {
      uint256 gasUsed = gasBefore - gasleft();
      _assertSettled(c, p, r);
      _assertDust(c, r, value1);
      _assertReportedDeviation(c, p, r);
      if (r.swapCount == 1) {
        assertTrue(swapNeeded, "estimate saw the swap");
        assertEq(estimate, uint256(r.swapDelta0 < 0 ? -r.swapDelta0 : -r.swapDelta1), "estimate");
      }
      _log(c, _label(input, halfWidth), value1, r);
      console2.log("  gas", gasUsed);
    } catch (bytes memory reason) {
      // Only a deviation miss or a pool guard may stop a zap; anything else would be a zap defect. The simulation ran
      // on the same state, so the slippage guards must pass.
      bytes4 selector = bytes4(reason);
      assertTrue(
        selector != IMetricOmmPoolLiquidityZap.MaxAmountExceeded.selector
          && selector != IMetricOmmPoolLiquidityZap.LeftoverAboveDustBound.selector
          && selector != IMetricOmmPoolLiquidityZap.InsufficientDeposit.selector
          && selector != IMetricOmmPoolLiquidityAdder.BinPositionOutOfBounds.selector && selector != bytes4(0x4e487b71),
        "zap defect"
      );
      console2.log(string.concat(c.name, " | ", _label(input, halfWidth), " | reverted:"));
      console2.logBytes(reason);
    }
  }

  /// @dev Frontend flow: simulate, then bound the real call to the current bin and to deposits 0.5% under the
  ///      simulation.
  function _protect(PoolCtx memory c, IMetricOmmPoolLiquidityZap.ZapInParams memory p) internal {
    uint256 snapshot = vm.snapshotState();
    vm.prank(alice);
    try zap.zapIn(p) returns (IMetricOmmPoolLiquidityZap.ZapInResult memory simulated) {
      p.minAmount0Deposited = simulated.amount0Deposited * 995 / 1000;
      p.minAmount1Deposited = simulated.amount1Deposited * 995 / 1000;
    } catch {}
    vm.revertToState(snapshot);
    (, int16 curBinIdx,,,,,) = PoolStateLibrary._slot0(c.pool);
    p.binPositionBounds.minimalCurBin = curBinIdx;
    p.binPositionBounds.maximalCurBin = curBinIdx;
  }

  // ============ Checks ============

  function _assertSettled(
    PoolCtx memory c,
    IMetricOmmPoolLiquidityZap.ZapInParams memory p,
    IMetricOmmPoolLiquidityZap.ZapInResult memory r
  ) internal view {
    assertEq(IERC20Metadata(c.token0).balanceOf(address(zap)), 0, "zap token0");
    assertEq(IERC20Metadata(c.token1).balanceOf(address(zap)), 0, "zap token1");
    assertLe(r.deviationE6, TOLERANCE_E6, "deviation");
    assertEq(int256(r.amount0Deposited + r.refund0), int256(p.amount0In) + r.swapDelta0, "token0 conservation");
    assertEq(int256(r.amount1Deposited + r.refund1), int256(p.amount1In) + r.swapDelta1, "token1 conservation");
    for (uint256 i; i < p.weights.binIdxs.length; i++) {
      uint256 held = PoolStateLibrary._positionBinShares(c.pool, alice, p.salt, int16(p.weights.binIdxs[i]));
      assertEq(held, r.shares[i], "shares");
    }
  }

  /// @dev Recomputes the deviation from pool state after the deposit, at the pool's current mid price: the position's
  ///      value per bin (its shares times the bin's value per share, unchanged by a proportional add) against the
  ///      weights times the same value per share, plus the refund. Must match what the zap reported within rounding.
  function _assertReportedDeviation(
    PoolCtx memory c,
    IMetricOmmPoolLiquidityZap.ZapInParams memory p,
    IMetricOmmPoolLiquidityZap.ZapInResult memory r
  ) internal {
    PoolImmutables memory imm = IMetricOmmPool(c.pool).getImmutables();
    (uint128 sell, uint128 buy) = IMetricOmmPool(c.pool).getSellAndBuyPrices();
    uint256 mid = (uint256(sell) + uint256(buy)) / 2;
    uint256 n = p.weights.binIdxs.length;
    uint256[] memory actual = new uint256[](n);
    uint256[] memory wanted = new uint256[](n);
    uint256 refund =
      Math.mulDiv(r.refund0 * imm.token0ScaleMultiplier, mid, Q64) + r.refund1 * imm.token1ScaleMultiplier;
    uint256 total = refund;
    uint256 wantedTotal;
    for (uint256 i; i < n; i++) {
      int16 bin = int16(p.weights.binIdxs[i]);
      (uint104 t0, uint104 t1,,,) = PoolStateLibrary._binState(c.pool, bin);
      uint256 binShares = PoolStateLibrary._binTotalShares(c.pool, bin);
      uint256 binValue = Math.mulDiv(t0, mid, Q64) + t1;
      actual[i] = Math.mulDiv(r.shares[i], binValue, binShares);
      wanted[i] = Math.mulDiv(p.weights.shares[i], binValue, binShares);
      total += actual[i];
      wantedTotal += wanted[i];
    }
    uint256 sumWad = Math.mulDiv(refund, 1e18, total);
    for (uint256 i; i < n; i++) {
      uint256 a = Math.mulDiv(actual[i], 1e18, total);
      uint256 b = Math.mulDiv(wanted[i], 1e18, wantedTotal);
      sumWad += a > b ? a - b : b - a;
    }
    assertApproxEqAbs(sumWad * 1e6 / 2e18, r.deviationE6, 2, "deviation matches pool state");
  }

  /// @dev Refunds are rounding dust: below one millionth of the deposit's value.
  function _assertDust(PoolCtx memory c, IMetricOmmPoolLiquidityZap.ZapInResult memory r, uint256 value1)
    internal
    pure
  {
    uint256 refundValue = _toToken1(c, r.refund0) + r.refund1;
    assertLe(refundValue * 1e6, value1, "refund is dust");
  }

  // ============ Helpers ============

  function _ctx(address pool) internal returns (PoolCtx memory c) {
    if (!forked) vm.skip(true, "ZAP_FORK_RPC_URL not set");
    c.pool = pool;
    PoolImmutables memory imm = IMetricOmmPool(pool).getImmutables();
    c.token0 = imm.token0;
    c.token1 = imm.token1;
    c.dec0 = IERC20Metadata(imm.token0).decimals();
    c.dec1 = IERC20Metadata(imm.token1).decimals();
    c.lowest = imm.lowestBin;
    c.highest = imm.highestBin;
    c.name = string.concat(IERC20Metadata(imm.token0).symbol(), "/", IERC20Metadata(imm.token1).symbol());

    (uint8 pauseLevel, int16 cur,,,,,) = PoolStateLibrary._slot0(pool);
    if (pauseLevel != 0) vm.skip(true, string.concat(c.name, " paused"));
    c.cur = cur;
    try IMetricOmmPool(pool).getSellAndBuyPrices() returns (uint128 sell, uint128 buy) {
      c.midX64 = (uint256(sell) + uint256(buy)) / 2;
    } catch {
      vm.skip(true, string.concat(c.name, " provider does not answer at this block"));
    }
    (uint128 scaled0, uint128 scaled1) = PoolStateLibrary._slot1(pool);
    c.tvl1 = _toToken1(c, scaled0 / imm.token0ScaleMultiplier) + scaled1 / imm.token1ScaleMultiplier;
  }

  function _amounts(PoolCtx memory c, Input input, uint256 value1)
    internal
    pure
    returns (uint256 amount0, uint256 amount1)
  {
    if (input == Input.Token0) return (_toToken0(c, value1), 0);
    if (input == Input.Token1) return (0, value1);
    return (_toToken0(c, value1 * 3 / 10), value1 * 7 / 10);
  }

  function _shape(PoolCtx memory c, int256 halfWidth) internal pure returns (LiquidityDelta memory w) {
    int256 lower = c.cur - halfWidth < c.lowest ? c.lowest : c.cur - halfWidth;
    int256 upper = c.cur + halfWidth > c.highest ? c.highest : c.cur + halfWidth;
    uint256 n = uint256(upper - lower + 1);
    w.binIdxs = new int256[](n);
    w.shares = new uint256[](n);
    for (uint256 i; i < n; i++) {
      w.binIdxs[i] = lower + int256(i);
      w.shares[i] = 1e18;
    }
  }

  function _estimateParams(
    PoolCtx memory c,
    LiquidityDelta memory w,
    uint256 amount0,
    uint256 amount1,
    uint32 maxDeviationE6,
    bool skipSmallBins
  ) internal view returns (IMetricOmmPoolLiquidityZap.ZapInParams memory p) {
    p = _params(c, w, amount0, amount1);
    p.maxDeviationE6 = maxDeviationE6;
    p.skipSmallBins = skipSmallBins;
  }

  function _params(PoolCtx memory c, LiquidityDelta memory w, uint256 amount0, uint256 amount1)
    internal
    view
    returns (IMetricOmmPoolLiquidityZap.ZapInParams memory p)
  {
    p.pool = c.pool;
    p.owner = alice;
    p.salt = 1;
    p.weights = w;
    p.amount0In = amount0;
    p.amount1In = amount1;
    p.maxBuyPriceX64 = type(uint128).max;
    p.maxDeviationE6 = TOLERANCE_E6;
    p.binPositionBounds = IMetricOmmPoolLiquidityAdder.BinPositionBounds({
      minimalCurBin: type(int16).min,
      minimalPosition: 0,
      maximalCurBin: type(int16).max,
      maximalPosition: type(uint104).max
    });
    p.refundTo = alice;
    p.deadline = block.timestamp;
  }

  function _fund(PoolCtx memory c, uint256 amount0, uint256 amount1) internal {
    if (amount0 != 0) deal(c.token0, alice, amount0);
    if (amount1 != 0) deal(c.token1, alice, amount1);
    vm.startPrank(alice);
    _approve(c.token0);
    _approve(c.token1);
    vm.stopPrank();
  }

  /// @dev USDT-style tokens return nothing from `approve`, so the call is low-level.
  function _approve(address token) internal {
    (bool ok,) = token.call(abi.encodeWithSignature("approve(address,uint256)", address(zap), type(uint256).max));
    assertTrue(ok, "approve");
  }

  function _toToken1(PoolCtx memory c, uint256 amount0) internal pure returns (uint256) {
    return Math.mulDiv(amount0 * 10 ** c.dec1, c.midX64, Q64 * 10 ** c.dec0);
  }

  function _toToken0(PoolCtx memory c, uint256 amount1) internal pure returns (uint256) {
    return Math.mulDiv(amount1 * 10 ** c.dec0, Q64, c.midX64 * 10 ** c.dec1);
  }

  function _label(Input input, int256 halfWidth) internal pure returns (string memory) {
    string memory width = halfWidth == 1 ? " +-1 bin" : " +-3 bins";
    if (input == Input.Token0) return string.concat("token0 only", width);
    if (input == Input.Token1) return string.concat("token1 only", width);
    return string.concat("30/70 mix", width);
  }

  /// @dev Value lost to the swaps, valued at the mid before the zap, in basis points of the deposit.
  function _log(PoolCtx memory c, string memory label, uint256 value1, IMetricOmmPoolLiquidityZap.ZapInResult memory r)
    internal
    pure
  {
    uint256 deposited = _toToken1(c, r.amount0Deposited) + r.amount1Deposited;
    uint256 costBps = deposited >= value1 ? 0 : Math.mulDiv(value1 - deposited, 1e4, value1, Math.Rounding.Ceil);
    console2.log(string.concat(c.name, " | ", label));
    console2.log("  deposit value (token1 units)", value1);
    console2.log("  pool value (token1 units)", c.tvl1);
    console2.log("  swaps", r.swapCount);
    console2.log("  deviationE6", r.deviationE6);
    console2.log("  refund0", r.refund0);
    console2.log("  refund1", r.refund1);
    console2.log("  swap cost, bps", costBps);
  }
}
