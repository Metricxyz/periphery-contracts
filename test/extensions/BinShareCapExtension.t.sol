// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {MetricOmmPool} from "@metric-core/MetricOmmPool.sol";
import {PoolExtensions, ExtensionOrders} from "@metric-core/types/PoolExtensionsConfig.sol";
import {BinState} from "@metric-core/types/PoolStorage.sol";
import {PoolFeeConfig} from "@metric-core/types/FactoryStorage.sol";
import {ExtensionOrderTestLib} from "@metric-core-test/ExtensionOrderTestLib.sol";
import {BaseMetricExtension} from "../../contracts/extensions/base/BaseMetricExtension.sol";
import {BinShareCapExtension} from "../../contracts/extensions/BinShareCapExtension.sol";
import {IBinShareCapExtension} from "../../contracts/interfaces/extensions/IBinShareCapExtension.sol";
import {SimpleRouterTestBase} from "../helpers/SimpleRouterTestBase.sol";

/// @notice Exercises `BinShareCapExtension` through real `addLiquidity` calls on a pool seeded with 100_000 shares
///         in bins -4..4.
contract BinShareCapExtensionTest is SimpleRouterTestBase {
  BinShareCapExtension internal extension;
  MetricOmmPool internal cappedPool;
  address internal poolAdmin = makeAddr("poolAdmin");
  address internal notAdmin = makeAddr("notAdmin");

  function setUp() public override {
    super.setUp();
    extension = new BinShareCapExtension(address(factoryStub));
    cappedPool = _deployPoolWithExtension();
    _seedLiquidityPool(cappedPool, address(weth), address(token1), 2);
  }

  function test_onlyPoolAdminCanSetDefaultMaxBinShares() public {
    vm.prank(notAdmin);
    vm.expectRevert(
      abi.encodeWithSelector(BaseMetricExtension.OnlyPoolAdmin.selector, address(cappedPool), notAdmin, poolAdmin)
    );
    extension.setDefaultMaxBinShares(address(cappedPool), 1);
  }

  function test_onlyPoolAdminCanSetMaxBinShares() public {
    vm.prank(notAdmin);
    vm.expectRevert(
      abi.encodeWithSelector(BaseMetricExtension.OnlyPoolAdmin.selector, address(cappedPool), notAdmin, poolAdmin)
    );
    extension.setMaxBinShares(address(cappedPool), 0, 1);
  }

  function test_onlyPoolAdminCanSetCanExceedCap() public {
    vm.prank(notAdmin);
    vm.expectRevert(
      abi.encodeWithSelector(BaseMetricExtension.OnlyPoolAdmin.selector, address(cappedPool), notAdmin, poolAdmin)
    );
    extension.setCanExceedCap(address(cappedPool), address(lpContract), true);
  }

  function test_allowedOwnerCanExceedCap() public {
    vm.startPrank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 0);
    extension.setCanExceedCap(address(cappedPool), address(lpContract), true);
    vm.stopPrank();

    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 1e12);
  }

  function test_addLiquiditySucceedsAtCap() public {
    vm.prank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 150_000);

    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 50_000);
  }

  function test_addLiquidityFailsAtCapPlus1() public {
    vm.prank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 150_000);

    vm.expectRevert(
      abi.encodeWithSelector(IBinShareCapExtension.BinShareCapExceeded.selector, int16(1), 150_001, 150_000)
    );
    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 50_001);
  }

  function test_addLiquidityRevertsAboveDefaultCapForBinWithoutCap() public {
    vm.startPrank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 0);
    extension.setMaxBinShares(address(cappedPool), 1, 120_000);
    vm.stopPrank();

    vm.expectRevert(abi.encodeWithSelector(IBinShareCapExtension.BinShareCapExceeded.selector, int16(2), 120_000, 0));
    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 2, 20_000);
  }

  function test_addLiquidityRevertsAboveBinCapOverridingDefault() public {
    vm.startPrank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 110_000);
    extension.setMaxBinShares(address(cappedPool), 1, 120_000);
    vm.stopPrank();

    vm.expectRevert(
      abi.encodeWithSelector(IBinShareCapExtension.BinShareCapExceeded.selector, int16(1), 130_000, 120_000)
    );
    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 30_000);
  }

  function test_maxUintClearsBinCap() public {
    vm.startPrank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 110_000);
    extension.setMaxBinShares(address(cappedPool), 1, 120_000);
    extension.setMaxBinShares(address(cappedPool), 1, type(uint256).max);
    vm.stopPrank();

    assertEq(extension.maxBinShares(address(cappedPool), 1), 110_000);
  }

  function test_maxUintMinusOneLeavesBinUncappedDespiteDefault() public {
    vm.startPrank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 0);
    extension.setMaxBinShares(address(cappedPool), 1, type(uint256).max - 1);
    vm.stopPrank();

    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 1e12);
  }

  function _deployPoolWithExtension() internal returns (MetricOmmPool deployed) {
    (uint256[] memory nnPacked, uint256[] memory negPacked) = _binPackedArrays();
    (BinState[] memory nnStates, BinState[] memory negStates) = _unpackBinStates(nnPacked, negPacked);
    (uint256 token0ScaleMultiplier, uint256 token1ScaleMultiplier) =
      _getScaleMultipliers(address(weth), address(token1));

    PoolExtensions memory extensions;
    extensions.extension1 = address(extension);
    ExtensionOrders memory extensionOrders;
    extensionOrders.afterAddLiquidity = ExtensionOrderTestLib.encodeExtensionOrder(1, 0, 0, 0, 0, 0, 0);

    deployed = new MetricOmmPool(
      address(factoryStub),
      address(weth),
      address(token1),
      address(oracle),
      extensions,
      extensionOrders,
      true,
      token0ScaleMultiplier,
      token1ScaleMultiplier,
      INITIAL_TOKEN_0_DENSITY,
      INITIAL_TOKEN_1_DENSITY,
      MINIMAL_OPERATIONAL_LIQUIDITY,
      PROTOCOL_FEE + ADMIN_FEE,
      0,
      nnStates,
      negStates,
      0,
      type(uint16).max
    );

    factoryStub.registerPool(
      address(deployed),
      PoolFeeConfig({
        protocolSpreadFeeE6: PROTOCOL_FEE, adminSpreadFeeE6: ADMIN_FEE, protocolNotionalFeeE8: 0, adminNotionalFeeE8: 0
      }),
      makeAddr("cappedAdminFeeDest"),
      poolAdmin
    );
  }
}
