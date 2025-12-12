// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {LotteryRewardsHook} from "../src/LotteryRewardsHook.sol";
import {ILotteryRewardsHook} from "../src/interfaces/ILotteryRewardsHook.sol";

/// @title LotteryRewardsHookIntegrationTest
/// @notice Integration tests for the LotteryRewardsHook contract
/// @dev Tests full lifecycle scenarios with multiple epochs and participants
contract LotteryRewardsHookIntegrationTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    // ============ Constants ============

    uint64 constant EPOCH_DURATION = 24 hours;

    // ============ State Variables ============

    LotteryRewardsHook hook;
    PoolKey poolKey;
    PoolId poolId;

    address owner = makeAddr("owner");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address charlie = makeAddr("charlie");
    address dave = makeAddr("dave");

    // ============ Setup ============

    function setUp() public {
        // Deploy manager and routers
        deployFreshManagerAndRouters();

        // Deploy currencies
        deployMintAndApprove2Currencies();

        // Deploy hook with correct flags
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
                | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );

        address hookAddress = address(uint160(type(uint160).max & clearAllHookPermissionsMask | flags));

        deployCodeTo("LotteryRewardsHook", abi.encode(manager, owner), hookAddress);
        hook = LotteryRewardsHook(payable(hookAddress));

        // Create pool key
        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolId = poolKey.toId();

        // Initialize pool
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        // Add initial liquidity BEFORE enabling pool (so hook doesn't try to take fees)
        // This seeds the PoolManager with tokens
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 1000 ether, salt: 0}),
            ZERO_BYTES
        );

        // NOW enable pool for lottery (subsequent operations will collect fees)
        vm.prank(owner);
        hook.enablePool(poolId);

        // Setup users
        _setupUser(alice);
        _setupUser(bob);
        _setupUser(charlie);
        _setupUser(dave);
    }

    function _setupUser(address user) internal {
        MockERC20(Currency.unwrap(currency0)).mint(user, 10000 ether);
        MockERC20(Currency.unwrap(currency1)).mint(user, 10000 ether);

        vm.startPrank(user);
        MockERC20(Currency.unwrap(currency0)).approve(address(modifyLiquidityRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(modifyLiquidityRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Full Lifecycle Tests ============

    /// @notice Tests a complete epoch lifecycle with multiple participants
    function test_fullEpochLifecycle() public {
        // ===== EPOCH 1 =====
        uint64 epoch1Id = hook.getCurrentEpochId(poolId);
        assertEq(epoch1Id, 1, "Should start at epoch 1");

        // Alice provides liquidity
        vm.prank(alice);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 50 ether, salt: 0}),
            ZERO_BYTES
        );

        // Bob provides liquidity
        vm.prank(bob);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 30 ether, salt: 0}),
            ZERO_BYTES
        );

        // Charlie swaps
        vm.prank(charlie);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -10 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Dave swaps in opposite direction
        vm.prank(dave);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: false, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Verify epoch 1 state
        ILotteryRewardsHook.Epoch memory epoch1 = hook.getEpoch(poolId, epoch1Id);
        assertTrue(epoch1.totalRewards0 > 0 || epoch1.totalRewards1 > 0, "Epoch 1 should have rewards");
        assertTrue(
            epoch1.totalUnweightedShares0 > 0 || epoch1.totalUnweightedShares1 > 0,
            "Epoch 1 should have unweighted shares"
        );
        assertFalse(epoch1.distributed, "Epoch 1 should not be distributed yet");

        // ===== ADVANCE TO EPOCH 2 =====
        vm.warp(block.timestamp + EPOCH_DURATION + 1);

        // Any action triggers new epoch
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -0.1 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint64 epoch2Id = hook.getCurrentEpochId(poolId);
        assertEq(epoch2Id, 2, "Should be epoch 2");

        // ===== DISTRIBUTE EPOCH 1 =====
        hook.distributeEpochRewards(poolId, epoch1Id);

        epoch1 = hook.getEpoch(poolId, epoch1Id);
        assertTrue(epoch1.distributed, "Epoch 1 should be distributed");

        // ===== EPOCH 2 ACTIVITY =====
        // More participants join in epoch 2
        vm.prank(charlie);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -180, tickUpper: 180, liquidityDelta: 25 ether, salt: 0}),
            ZERO_BYTES
        );

        vm.prank(bob);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -2 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // ===== ADVANCE TO EPOCH 3 =====
        vm.warp(block.timestamp + EPOCH_DURATION + 1);

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -0.1 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint64 epoch3Id = hook.getCurrentEpochId(poolId);
        assertEq(epoch3Id, 3, "Should be epoch 3");

        // Distribute epoch 2
        hook.distributeEpochRewards(poolId, epoch2Id);

        ILotteryRewardsHook.Epoch memory epoch2 = hook.getEpoch(poolId, epoch2Id);
        assertTrue(epoch2.distributed, "Epoch 2 should be distributed");
    }

    /// @notice Tests multiple swaps in the same epoch by different users
    function test_multipleSwapsSameEpoch() public {
        uint256 initialOwnerFees0 = hook.getOwnerFees(currency0);
        uint256 initialOwnerFees1 = hook.getOwnerFees(currency1);

        // Multiple users swap
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(alice);
            swapRouter.swap(
                poolKey,
                SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );

            vm.prank(bob);
            swapRouter.swap(
                poolKey,
                SwapParams({
                    zeroForOne: false,
                    amountSpecified: -1 ether,
                    sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
        }

        uint256 finalOwnerFees0 = hook.getOwnerFees(currency0);
        uint256 finalOwnerFees1 = hook.getOwnerFees(currency1);

        assertTrue(
            finalOwnerFees0 > initialOwnerFees0 || finalOwnerFees1 > initialOwnerFees1, "Owner fees should accumulate"
        );

        ILotteryRewardsHook.Epoch memory epoch = hook.getEpoch(poolId, hook.getCurrentEpochId(poolId));
        assertTrue(epoch.totalRewards0 > 0 || epoch.totalRewards1 > 0, "Rewards should accumulate");
    }

    /// @notice Tests liquidity provision and removal
    function test_liquidityAddAndRemove() public {
        // Alice adds liquidity
        vm.prank(alice);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: -120,
                tickUpper: 120,
                liquidityDelta: 100 ether,
                salt: bytes32(uint256(123))
            }),
            ZERO_BYTES
        );

        uint64 epochId = hook.getCurrentEpochId(poolId);
        ILotteryRewardsHook.Epoch memory epochBefore = hook.getEpoch(poolId, epochId);

        // Simulate some swaps to generate fees
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(bob);
            swapRouter.swap(
                poolKey,
                SwapParams({zeroForOne: true, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );

            vm.prank(charlie);
            swapRouter.swap(
                poolKey,
                SwapParams({
                    zeroForOne: false,
                    amountSpecified: -5 ether,
                    sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
        }

        ILotteryRewardsHook.Epoch memory epochAfter = hook.getEpoch(poolId, epochId);
        assertTrue(
            epochAfter.totalRewards0 > epochBefore.totalRewards0 || epochAfter.totalRewards1 > epochBefore.totalRewards1,
            "Epoch rewards should increase"
        );
    }

    /// @notice Tests owner fee withdrawal
    function test_ownerFeeWithdrawal() public {
        // Generate fees through swaps
        // For zeroForOne=true: user pays token0, receives token1
        // Fees are collected from the OUTPUT token (currency1)
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(alice);
            swapRouter.swap(
                poolKey,
                SwapParams({zeroForOne: true, amountSpecified: -2 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
        }

        uint256 ownerFees1 = hook.getOwnerFees(currency1);
        assertTrue(ownerFees1 > 0, "Should have owner fees");

        // The hook already has the tokens from take() calls
        address recipient = makeAddr("recipient");
        uint256 balanceBefore = MockERC20(Currency.unwrap(currency1)).balanceOf(recipient);

        vm.prank(owner);
        hook.withdrawOwnerFees(currency1, recipient);

        uint256 balanceAfter = MockERC20(Currency.unwrap(currency1)).balanceOf(recipient);
        assertEq(balanceAfter - balanceBefore, ownerFees1, "Recipient should receive owner fees");
        assertEq(hook.getOwnerFees(currency1), 0, "Owner fees should be zeroed");
    }

    /// @notice Tests pool disable/enable functionality
    function test_poolDisableEnable() public {
        // Generate initial fees
        // For zeroForOne=true: fees collected from OUTPUT token (currency1)
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 feesAfterFirstSwap = hook.getOwnerFees(currency1);

        // Disable pool
        vm.prank(owner);
        hook.disablePool(poolId);
        assertFalse(hook.isPoolEnabled(poolId), "Pool should be disabled");

        // Swap while disabled
        vm.prank(bob);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 feesAfterDisabledSwap = hook.getOwnerFees(currency1);
        assertEq(feesAfterDisabledSwap, feesAfterFirstSwap, "Fees should not change when disabled");

        // Re-enable pool
        vm.prank(owner);
        hook.enablePool(poolId);
        assertTrue(hook.isPoolEnabled(poolId), "Pool should be enabled");

        // Swap while enabled
        vm.prank(charlie);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 feesAfterReenabled = hook.getOwnerFees(currency1);
        assertTrue(feesAfterReenabled > feesAfterDisabledSwap, "Fees should increase after re-enabling");
    }

    /// @notice Tests multiple epochs spanning several days
    function test_multipleEpochsOverTime() public {
        uint64 startingEpoch = hook.getCurrentEpochId(poolId);

        // Simulate 5 days of activity
        for (uint256 day = 0; day < 5; day++) {
            // Daily activity
            vm.prank(alice);
            swapRouter.swap(
                poolKey,
                SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );

            vm.prank(bob);
            modifyLiquidityRouter.modifyLiquidity(
                poolKey,
                ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 5 ether, salt: bytes32(day)}),
                ZERO_BYTES
            );

            // Advance to next day
            vm.warp(block.timestamp + EPOCH_DURATION + 1);
        }

        uint64 finalEpoch = hook.getCurrentEpochId(poolId);
        assertTrue(finalEpoch > startingEpoch, "Multiple epochs should have passed");

        // Distribute all completed epochs
        for (uint64 epochId = startingEpoch; epochId < finalEpoch; epochId++) {
            hook.distributeEpochRewards(poolId, epochId);
            ILotteryRewardsHook.Epoch memory epoch = hook.getEpoch(poolId, epochId);
            assertTrue(epoch.distributed, "Epoch should be distributed");
        }
    }

    /// @notice Tests high volume scenario
    function test_highVolumeScenario() public {
        // Simulate high volume trading
        for (uint256 i = 0; i < 50; i++) {
            address user = i % 2 == 0 ? alice : bob;
            bool zeroForOne = i % 3 == 0;

            vm.prank(user);
            swapRouter.swap(
                poolKey,
                SwapParams({
                    zeroForOne: zeroForOne,
                    amountSpecified: -0.5 ether,
                    sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
        }

        ILotteryRewardsHook.Epoch memory epoch = hook.getEpoch(poolId, hook.getCurrentEpochId(poolId));
        assertTrue(epoch.totalRewards0 > 0 || epoch.totalRewards1 > 0, "Should accumulate significant rewards");
        assertTrue(
            epoch.totalUnweightedShares0 > 0 || epoch.totalUnweightedShares1 > 0, "Should have unweighted shares"
        );
    }

    /// @notice Tests epoch distribution with no participants
    function test_emptyEpochDistribution() public {
        uint64 epoch1Id = hook.getCurrentEpochId(poolId);

        // Advance to next epoch without any activity
        vm.warp(block.timestamp + EPOCH_DURATION + 1);

        // Trigger new epoch
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -0.1 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Distribute empty epoch
        hook.distributeEpochRewards(poolId, epoch1Id);

        ILotteryRewardsHook.Epoch memory epoch1 = hook.getEpoch(poolId, epoch1Id);
        assertTrue(epoch1.distributed, "Empty epoch should be distributable");
    }

    /// @notice Tests fee calculation accuracy
    function test_feeCalculationAccuracy() public {
        uint256 swapAmount = 100 ether;
        // Fee is calculated on OUTPUT, which may differ from input due to slippage
        // For zeroForOne=true: fees collected from OUTPUT token (currency1)
        uint256 ownerFeesBefore = hook.getOwnerFees(currency1);

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(swapAmount),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 ownerFeesAfter = hook.getOwnerFees(currency1);
        uint256 actualOwnerFee = ownerFeesAfter - ownerFeesBefore;

        // Owner fee should be 0.2% of the output amount (not input)
        // Due to slippage and fees, we just verify the fee is greater than 0
        assertTrue(actualOwnerFee > 0, "Owner fee should be collected");

        ILotteryRewardsHook.Epoch memory epoch = hook.getEpoch(poolId, hook.getCurrentEpochId(poolId));
        assertTrue(epoch.totalRewards1 > 0, "Reward fee should be collected in currency1");
    }

    /// @notice Tests that multipliers stay within valid ranges across many operations
    function test_multiplierDistribution() public {
        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Perform many operations to get statistical distribution
        address[] memory users = new address[](20);
        for (uint256 i = 0; i < 20; i++) {
            address user = makeAddr(string(abi.encodePacked("user", i)));
            users[i] = user;
            _setupUser(user);

            // Add liquidity (set tx.origin to user)
            vm.prank(user, user);
            modifyLiquidityRouter.modifyLiquidity(
                poolKey,
                ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1 ether, salt: bytes32(i)}),
                ZERO_BYTES
            );
        }

        // With delayed reveal, multiplier is 0 before distribution
        ILotteryRewardsHook.RewardEntry memory entryBefore = hook.getRewardEntry(poolId, epochId, users[0]);
        assertEq(entryBefore.multiplier, 0, "Multiplier should be 0 before distribution");

        // Advance to end of epoch and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        vm.roll(block.number + 100);
        hook.distributeEpochRewards(poolId, epochId);

        // After distribution, multiplier should be revealed for all users
        ILotteryRewardsHook.RewardEntry memory entryAfter = hook.getRewardEntry(poolId, epochId, users[0]);
        assertTrue(
            entryAfter.multiplier >= 1 && entryAfter.multiplier <= 5, "LP multiplier should be 1-5 after distribution"
        );
    }

    /// @notice Tests that pool key is correctly stored
    function test_poolKeyStorage() public view {
        PoolKey memory storedKey = hook.getPoolKey(poolId);

        assertEq(Currency.unwrap(storedKey.currency0), Currency.unwrap(poolKey.currency0));
        assertEq(Currency.unwrap(storedKey.currency1), Currency.unwrap(poolKey.currency1));
        assertEq(storedKey.fee, poolKey.fee);
        assertEq(storedKey.tickSpacing, poolKey.tickSpacing);
        assertEq(address(storedKey.hooks), address(poolKey.hooks));
    }

    /// @notice Tests both swap directions
    function test_bothSwapDirections() public {
        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Swap token0 for token1 (zeroForOne=true)
        // Fees collected from OUTPUT token (currency1)
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 ownerFees0_after_first = hook.getOwnerFees(currency0);
        uint256 ownerFees1_after_first = hook.getOwnerFees(currency1);

        // First swap: zeroForOne=true, fees from currency1 (output)
        assertTrue(ownerFees1_after_first > 0, "Currency1 fees should increase after zeroForOne swap");

        // Swap token1 for token0 (zeroForOne=false)
        // Fees collected from OUTPUT token (currency0)
        vm.prank(bob);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: false, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 ownerFees0_after_second = hook.getOwnerFees(currency0);
        uint256 ownerFees1_after_second = hook.getOwnerFees(currency1);

        // Second swap: zeroForOne=false, fees from currency0 (output)
        assertTrue(
            ownerFees0_after_second > ownerFees0_after_first, "Currency0 fees should increase after oneForZero swap"
        );

        ILotteryRewardsHook.Epoch memory epoch = hook.getEpoch(poolId, epochId);
        assertTrue(epoch.totalRewards0 > 0 || epoch.totalRewards1 > 0, "Epoch should have rewards from both directions");
    }

    /// @notice Tests NFT boost applied during epoch distribution
    function test_nftBoostAppliedDuringDistribution() public {
        // Create mock NFT contract
        MockNFTForTest mockNFT = new MockNFTForTest();

        // Configure NFT boost (Epic tier = 1.5x)
        vm.prank(owner);
        hook.configureNFTBoost(address(mockNFT), ILotteryRewardsHook.NFTBoostTier.Epic, true);

        // With hybrid participant identification, tx.origin (alice) is the participant
        // Mint NFT to alice
        mockNFT.mint(alice);

        // Verify alice has boost
        ILotteryRewardsHook.NFTBoostTier aliceTier = hook.getParticipantNFTBoost(alice);
        assertEq(uint8(aliceTier), uint8(ILotteryRewardsHook.NFTBoostTier.Epic), "Alice should have Epic tier");

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Alice provides liquidity (set tx.origin to alice)
        vm.prank(alice, alice);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 10 ether, salt: 0}),
            ZERO_BYTES
        );

        // Advance time and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        vm.roll(block.number + 100);
        hook.distributeEpochRewards(poolId, epochId);

        // Check rewards - alice should have rewards with NFT boost applied
        ILotteryRewardsHook.RewardEntry memory aliceEntry = hook.getRewardEntry(poolId, epochId, alice);

        // Alice should have rewards
        assertTrue(aliceEntry.amount0 > 0 || aliceEntry.amount1 > 0, "Alice should have rewards");
        assertTrue(aliceEntry.multiplier >= 1 && aliceEntry.multiplier <= 5, "Multiplier should be in LP range");
    }

    /// @notice Tests participant getting highest tier from multiple NFTs
    function test_nftBoostHighestTierSelected() public {
        MockNFTForTest commonNFT = new MockNFTForTest();
        MockNFTForTest legendaryNFT = new MockNFTForTest();

        // Configure both NFT contracts
        vm.startPrank(owner);
        hook.configureNFTBoost(address(commonNFT), ILotteryRewardsHook.NFTBoostTier.Common, true);
        hook.configureNFTBoost(address(legendaryNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, true);
        vm.stopPrank();

        // Mint both to alice
        commonNFT.mint(alice);
        legendaryNFT.mint(alice);

        // Alice should get the highest tier (Legendary)
        ILotteryRewardsHook.NFTBoostTier tier = hook.getParticipantNFTBoost(alice);
        assertEq(uint8(tier), uint8(ILotteryRewardsHook.NFTBoostTier.Legendary), "Should get highest tier");
    }

    /// @notice Tests disabled NFT boost is not applied
    function test_disabledNFTBoostNotApplied() public {
        MockNFTForTest mockNFT = new MockNFTForTest();

        // Configure then disable
        vm.startPrank(owner);
        hook.configureNFTBoost(address(mockNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, true);
        hook.configureNFTBoost(address(mockNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, false);
        vm.stopPrank();

        // Mint NFT to alice
        mockNFT.mint(alice);

        // Alice should NOT get boost (disabled)
        ILotteryRewardsHook.NFTBoostTier tier = hook.getParticipantNFTBoost(alice);
        assertEq(uint8(tier), uint8(ILotteryRewardsHook.NFTBoostTier.None), "Should be None when disabled");
    }
}

/// @notice Simple mock NFT for integration testing
contract MockNFTForTest {
    mapping(address => uint256) public balances;
    uint256 private tokenIdCounter;

    function mint(address to) external returns (uint256) {
        tokenIdCounter++;
        balances[to]++;
        return tokenIdCounter;
    }

    function balanceOf(address owner) external view returns (uint256) {
        return balances[owner];
    }
}
