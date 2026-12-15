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

  function test_initialCapsApplyWithoutAnyAdminCall() public {
    int16[] memory binIdxs = new int16[](1);
    binIdxs[0] = 1;
    uint256[] memory binMaxShares = new uint256[](1);
    binMaxShares[0] = 120_000;
    _initializeCaps(abi.encode(uint256(110_000), binIdxs, binMaxShares, new address[](0)));

    vm.expectRevert(
      abi.encodeWithSelector(IBinShareCapExtension.BinShareCapExceeded.selector, int16(1), 130_000, 120_000)
    );
    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 30_000);
    vm.expectRevert(
      abi.encodeWithSelector(IBinShareCapExtension.BinShareCapExceeded.selector, int16(2), 120_000, 110_000)
    );
    lpContract.addLiquidityRange(address(cappedPool), 2, 2, 2, 20_000);
  }

  function test_initialExemptOwnersCanExceedTheInitialCaps() public {
    address[] memory exempt = new address[](1);
    exempt[0] = address(lpContract);
    _initializeCaps(abi.encode(uint256(0), new int16[](0), new uint256[](0), exempt));

    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 1e12);
  }

  function test_emptyInitDataLeavesThePoolUncapped() public {
    _initializeCaps("");

    assertEq(extension.defaultMaxBinShares(address(cappedPool)), type(uint256).max);
    lpContract.addLiquidityRange(address(cappedPool), 2, 1, 1, 1e12);
  }

  function test_initializeRejectsBinCapsOfAnotherLength() public {
    vm.prank(address(factoryStub));
    vm.expectRevert(IBinShareCapExtension.InitialBinCapsLengthMismatch.selector);
    extension.initialize(
      address(cappedPool), abi.encode(uint256(0), new int16[](1), new uint256[](0), new address[](0))
    );
  }

  function test_onlyTheFactoryCanInitialize() public {
    vm.prank(poolAdmin);
    vm.expectRevert(abi.encodeWithSelector(BaseMetricExtension.OnlyFactory.selector, poolAdmin, address(factoryStub)));
    extension.initialize(address(cappedPool), "");
  }

  function _initializeCaps(bytes memory data) internal {
    vm.prank(address(factoryStub));
    extension.initialize(address(cappedPool), data);
  }

  /// @dev Bins 0..2 hold 100_000 shares each and bin 10 none: the default cap leaves 10_000 in bin 0, an override
  ///      below the total leaves none in bin 1, an uncapped bin 2 leaves the rest of uint256, and bin 10 the full cap.
  function test_binCapacities_capsAndRoom() public {
    vm.startPrank(poolAdmin);
    extension.setDefaultMaxBinShares(address(cappedPool), 110_000);
    extension.setMaxBinShares(address(cappedPool), 1, 50_000);
    extension.setMaxBinShares(address(cappedPool), 2, type(uint256).max - 1);
    vm.stopPrank();

    int16[] memory bins = new int16[](4);
    (bins[0], bins[1], bins[2], bins[3]) = (0, 1, 2, 10);
    (uint256[] memory caps, uint256[] memory room) = extension.binCapacities(address(cappedPool), bins);
    for (uint256 i; i < bins.length; i++) {
      assertEq(caps[i], extension.maxBinShares(address(cappedPool), bins[i]), "cap");
    }
    assertEq(room[0], 10_000, "default cap");
    assertEq(room[1], 0, "override below the total");
    assertEq(room[2], type(uint256).max - 1 - 100_000, "uncapped");
    assertEq(room[3], 110_000, "empty bin");

    lpContract.addLiquidityRange(address(cappedPool), 2, 0, 0, room[0]);
    (, room) = extension.binCapacities(address(cappedPool), bins);
    assertEq(room[0], 0, "filled to the cap");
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
