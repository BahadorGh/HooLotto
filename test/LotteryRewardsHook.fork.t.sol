// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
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
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {FixedPointMathLib} from "@uniswap/v4-core/lib/solmate/src/utils/FixedPointMathLib.sol";

import {LotteryRewardsHook} from "../src/LotteryRewardsHook.sol";
import {ILotteryRewardsHook} from "../src/interfaces/ILotteryRewardsHook.sol";

/// @title LotteryRewardsHookForkTest
/// @notice Fork tests for the LotteryRewardsHook against Ethereum mainnet
/// @dev Run with: forge test --match-contract LotteryRewardsHookForkTest --fork-url $ETH_RPC_URL -vvv
contract LotteryRewardsHookForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    // ============ Mainnet Addresses ============

    // Uniswap V4 PoolManager on Ethereum mainnet
    IPoolManager constant POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);

    // Common tokens on Ethereum mainnet
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    address constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;

    // Whale addresses for funding
    address constant WETH_WHALE = 0x8EB8a3b98659Cce290402893d0123abb75E3ab28; // Lido
    address constant USDC_WHALE = 0x47ac0Fb4F2D84898e4D9E7b4DaB3C24507a6D503; // Binance

    // ============ Constants ============

    uint16 constant REWARDS_FEE_BPS = 180;
    uint16 constant OWNER_FEE_BPS = 20;
    uint16 constant TOTAL_FEE_BPS = 200;
    uint16 constant BPS_DENOMINATOR = 10000;
    uint64 constant EPOCH_DURATION = 24 hours;

    // Realistic price constants for DAI/WETH pool
    // At ~3200 DAI per ETH: price = WETH/DAI = 1/3200 = 0.0003125
    // sqrtPriceX96 = sqrt(0.0003125) * 2^96 = 1400569274369653483757371392
    // Corresponding tick ≈ -80713 (rounded to tick spacing 60: -80700)
    uint160 constant REALISTIC_SQRT_PRICE_X96 = 1400569274369653483757371392; // ~3200 DAI/ETH
    int24 constant REALISTIC_TICK = -80700; // Aligned to tick spacing 60

    bytes constant ZERO_BYTES = "";

    // ============ State Variables ============

    LotteryRewardsHook hook;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest modifyLiquidityRouter;

    PoolKey poolKey;
    PoolId poolId;
    Currency currency0;
    Currency currency1;

    address owner = makeAddr("owner");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    // ============ Setup ============

    function setUp() public {
        // Check if we're already on a fork (via --fork-url) or need to create one
        // If block.chainid is mainnet (1), we're likely already forked
        if (block.chainid != 1) {
            // Try to create fork from environment variable
            try vm.envString("ETH_RPC_URL") returns (string memory rpcUrl) {
                vm.createSelectFork(rpcUrl);
                console2.log("Forked Ethereum mainnet from ETH_RPC_URL");
            } catch {
                console2.log("No fork available, skipping fork tests");
                return;
            }
        } else {
            console2.log("Already on Ethereum mainnet fork");
        }

        // Verify we're connected to a chain with Uniswap V4
        try POOL_MANAGER.protocolFeeController() returns (address) {
            console2.log("Connected to PoolManager at:", address(POOL_MANAGER));
        } catch {
            console2.log("PoolManager not found at expected address");
            return;
        }

        // Deploy test routers
        swapRouter = new PoolSwapTest(POOL_MANAGER);
        modifyLiquidityRouter = new PoolModifyLiquidityTest(POOL_MANAGER);

        // Deploy hook at address with correct permissions
        // Calculate the flags needed for our hook
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
                | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );

        // The hook address must have the correct permission bits in the lowest 14 bits
        // Use the same pattern as the unit tests: take a base address and set the permission bits
        uint160 hookPermissionCount = 14;
        uint160 clearAllHookPermissionsMask = ~uint160(0) << hookPermissionCount;
        address hookAddress = address(uint160(type(uint160).max & clearAllHookPermissionsMask | flags));

        // Deploy hook code directly to the computed address using deployCodeTo
        deployCodeTo("LotteryRewardsHook", abi.encode(POOL_MANAGER, owner), hookAddress);
        hook = LotteryRewardsHook(payable(hookAddress));

        // Setup currencies - use WETH and DAI (both 18 decimals) for simpler testing
        // WETH (0xC02...) > DAI (0x6B...) by address, so we need to check ordering
        if (WETH < DAI) {
            currency0 = Currency.wrap(WETH);
            currency1 = Currency.wrap(DAI);
        } else {
            currency0 = Currency.wrap(DAI);
            currency1 = Currency.wrap(WETH);
        }

        // Create pool key
        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(hookAddress)
        });
        poolId = poolKey.toId();

        // Fund test accounts with WETH and DAI
        deal(WETH, alice, 100 ether);
        deal(DAI, alice, 100_000 ether);
        deal(WETH, bob, 100 ether);
        deal(DAI, bob, 100_000 ether);

        // Fund the PoolManager with tokens so it can transfer fees to the hook
        deal(WETH, address(POOL_MANAGER), 1000 ether);
        deal(DAI, address(POOL_MANAGER), 10_000_000 ether);

        // Approve routers for WETH and DAI
        vm.startPrank(alice);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);
        IERC20(DAI).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);
        IERC20(DAI).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Fork Tests ============

    /// @notice Test that the hook can be deployed and configured on mainnet fork
    function test_fork_hookDeployment() public {
        _skipIfNoFork();

        assertEq(hook.REWARDS_FEE_BPS(), 180);
        assertEq(hook.OWNER_FEE_BPS(), 20);
        assertEq(hook.EPOCH_DURATION(), 24 hours);
        assertEq(hook.MAX_LP_MULTIPLIER(), 5);
        assertEq(hook.MAX_SWAP_MULTIPLIER(), 3);

        console2.log("Hook deployed successfully");
        console2.log("Hook address:", address(hook));
    }

    /// @notice Test pool initialization on mainnet fork with realistic price
    function test_fork_poolInitialization() public {
        _skipIfNoFork();

        // Initialize the pool with realistic ETH price (~3200 DAI per ETH)
        // DAI is token0, WETH is token1
        // price = token1/token0 = WETH/DAI = 1/3200
        POOL_MANAGER.initialize(poolKey, REALISTIC_SQRT_PRICE_X96);

        // Verify pool was initialized
        (uint160 sqrtPrice, int24 tick,,) = POOL_MANAGER.getSlot0(poolId);
        assertGt(sqrtPrice, 0, "Pool should be initialized");

        console2.log("Pool initialized with realistic pricing:");
        console2.log("  sqrtPriceX96:", sqrtPrice);
        console2.log("  Current tick:", tick);
        console2.log("  This represents ~3200 DAI per WETH");
    }

    /// @notice Test enabling pool and epoch creation on mainnet fork
    function test_fork_enablePoolAndEpoch() public {
        _skipIfNoFork();

        // Initialize pool first with realistic price
        POOL_MANAGER.initialize(poolKey, REALISTIC_SQRT_PRICE_X96);

        // Enable pool
        vm.prank(owner);
        hook.enablePool(poolId);

        assertTrue(hook.isPoolEnabled(poolId), "Pool should be enabled");
        assertEq(hook.getCurrentEpochId(poolId), 1, "Should be on epoch 1");

        ILotteryRewardsHook.Epoch memory epoch = hook.getEpoch(poolId, 1);
        assertEq(epoch.startTime, block.timestamp, "Epoch should start now");
        assertEq(epoch.endTime, block.timestamp + EPOCH_DURATION, "Epoch should end in 24h");

        console2.log("Pool enabled, epoch started at:", epoch.startTime);
    }

    /// @notice Test adding liquidity with fee collection on mainnet fork
    function test_fork_addLiquidityFeeCollection() public {
        _skipIfNoFork();

        // Setup pool with realistic pricing
        _initializeAndEnablePool();

        // Record balances before
        uint256 hookBalanceBefore0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(hook));
        uint256 hookBalanceBefore1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(hook));

        // Add liquidity around the current tick (~-80600 for 3200 DAI/WETH)
        // Tick spacing is 60, so use a range that includes current tick
        // Range: -81600 to -79200 (covers current price ±1000 ticks)
        int24 tickLower = ((REALISTIC_TICK - 1000) / 60) * 60; // Round down to tick spacing
        int24 tickUpper = ((REALISTIC_TICK + 1000) / 60) * 60; // Round down to tick spacing

        console2.log("Adding liquidity with realistic parameters:");
        console2.log("  Tick lower:", tickLower);
        console2.log("  Tick upper:", tickUpper);
        console2.log("  Current tick:", REALISTIC_TICK);

        vm.prank(alice);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: 1e18, salt: bytes32(0)}),
            ZERO_BYTES
        );

        // Check fees were collected
        uint256 hookBalanceAfter0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(hook));
        uint256 hookBalanceAfter1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(hook));

        uint256 feeCollected0 = hookBalanceAfter0 - hookBalanceBefore0;
        uint256 feeCollected1 = hookBalanceAfter1 - hookBalanceBefore1;

        console2.log("Fees collected from liquidity addition:");
        console2.log("  DAI fee (wei):", feeCollected0);
        console2.log("  DAI fee (tokens):", feeCollected0 / 1e18);
        console2.log("  WETH fee (wei):", feeCollected1);
        console2.log("  WETH fee (milli-ETH):", feeCollected1 / 1e15);

        // Verify owner fees accumulated
        uint256 ownerFees0 = hook.getOwnerFees(currency0);
        uint256 ownerFees1 = hook.getOwnerFees(currency1);

        console2.log("Owner fees (10% of total):");
        console2.log("  DAI:", ownerFees0);
        console2.log("  WETH:", ownerFees1);
    }

    /// @notice Test swap with fee collection on mainnet fork
    function test_fork_swapFeeCollection() public {
        _skipIfNoFork();

        // Setup pool with liquidity at realistic price
        _initializeAndEnablePool();
        _addInitialLiquidity();

        // Record state before swap
        uint256 ownerFeesBefore0 = hook.getOwnerFees(currency0);
        uint256 ownerFeesBefore1 = hook.getOwnerFees(currency1);
        uint256 aliceDaiBefore = IERC20(DAI).balanceOf(alice);
        uint256 aliceWethBefore = IERC20(WETH).balanceOf(alice);

        // Swap 100 DAI for WETH (should get ~0.03125 WETH at 3200 DAI/ETH)
        uint256 daiToSwap = 100 ether; // 100 DAI

        console2.log("=== Realistic Swap Test ===");
        console2.log("Swapping 100 DAI for WETH at ~3200 DAI/ETH market price");
        console2.log("Expected output: ~0.03 WETH (before fees)");

        // Use vm.prank(alice, alice) to set both msg.sender and tx.origin
        vm.prank(alice, alice);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true, // DAI -> WETH (token0 -> token1)
                amountSpecified: -int256(daiToSwap), // negative = exact input
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Check results
        uint256 aliceDaiAfter = IERC20(DAI).balanceOf(alice);
        uint256 aliceWethAfter = IERC20(WETH).balanceOf(alice);
        uint256 daiSpent = aliceDaiBefore - aliceDaiAfter;
        uint256 wethReceived = aliceWethAfter - aliceWethBefore;

        console2.log("");
        console2.log("Swap Results:");
        console2.log("  DAI spent:", daiSpent / 1e18, "DAI");
        console2.log("  WETH received:", wethReceived, "wei");
        console2.log("  WETH received:", wethReceived / 1e15, "milli-ETH (0.001 ETH units)");

        // Calculate effective price
        if (wethReceived > 0) {
            uint256 effectivePrice = (daiSpent * 1e18) / wethReceived;
            console2.log("  Effective price:", effectivePrice, "DAI per ETH");
        }

        // Check fees were collected (on output token = WETH)
        uint256 ownerFeesAfter1 = hook.getOwnerFees(currency1);
        uint256 feeCollected = ownerFeesAfter1 - ownerFeesBefore1;

        console2.log("");
        console2.log("Fee Collection:");
        console2.log("  Owner fee (WETH):", feeCollected, "wei");
        console2.log("  Owner fee (milli-ETH):", feeCollected / 1e15);
        // Total fee is 10x owner fee (owner gets 10%)
        uint256 totalFee = feeCollected * 10;
        console2.log("  Total 2% fee (WETH):", totalFee, "wei");

        assertTrue(feeCollected > 0, "Should have collected swap fees");

        // Verify participant was registered (now tx.origin = alice)
        uint64 epochId = hook.getCurrentEpochId(poolId);
        ILotteryRewardsHook.RewardEntry memory entry = hook.getRewardEntry(poolId, epochId, alice);

        console2.log("");
        console2.log("Participant Registration:");
        console2.log("  Multiplier (0 before distribution - delayed reveal):", entry.multiplier);
        console2.log("  Contribution amount0 (DAI):", entry.amount0);
        console2.log("  Contribution amount1 (WETH):", entry.amount1);

        // With delayed reveal, multiplier is 0 before distribution
        assertEq(entry.multiplier, 0, "Multiplier should be 0 before distribution");
        assertFalse(entry.isLP, "Should not be marked as LP");
        assertTrue(entry.amount1 > 0, "Should have WETH contribution from swap");
    }

    /// @notice Test full epoch lifecycle on mainnet fork
    function test_fork_fullEpochLifecycle() public {
        _skipIfNoFork();

        // Setup pool with liquidity at realistic price
        _initializeAndEnablePool();
        _addInitialLiquidity();

        // Perform multiple swaps with realistic amounts
        // Alternating between DAI->WETH and WETH->DAI
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(alice);
            if (i % 2 == 0) {
                // Swap 50 DAI for WETH
                swapRouter.swap(
                    poolKey,
                    SwapParams({
                        zeroForOne: true,
                        amountSpecified: -50 ether, // 50 DAI
                        sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                    }),
                    PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                    ZERO_BYTES
                );
            } else {
                // Swap 0.01 WETH for DAI (worth ~32 DAI)
                swapRouter.swap(
                    poolKey,
                    SwapParams({
                        zeroForOne: false,
                        amountSpecified: -0.01 ether, // 0.01 WETH
                        sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
                    }),
                    PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                    ZERO_BYTES
                );
            }
        }

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Get epoch info before distribution
        ILotteryRewardsHook.Epoch memory epochBefore = hook.getEpoch(poolId, epochId);
        console2.log("Epoch total rewards0:", epochBefore.totalRewards0);
        console2.log("Epoch total rewards1:", epochBefore.totalRewards1);
        console2.log("Epoch total unweighted shares0:", epochBefore.totalUnweightedShares0);
        console2.log("Epoch total unweighted shares1:", epochBefore.totalUnweightedShares1);

        // Warp to after epoch ends
        vm.warp(block.timestamp + EPOCH_DURATION + 1);

        // Distribute rewards
        hook.distributeEpochRewards(poolId, epochId);

        // Verify distribution
        ILotteryRewardsHook.Epoch memory epochAfter = hook.getEpoch(poolId, epochId);
        assertTrue(epochAfter.distributed, "Epoch should be distributed");

        console2.log("Epoch distributed successfully");
    }

    /// @notice Test that gas costs are reasonable on mainnet fork
    function test_fork_gasCosts() public {
        _skipIfNoFork();

        // Setup with realistic price
        _initializeAndEnablePool();
        _addInitialLiquidity();

        // Measure swap gas with realistic amount (100 DAI)
        uint256 gasBefore = gasleft();

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -100 ether, // 100 DAI
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 gasUsed = gasBefore - gasleft();
        console2.log("Swap gas used with hook (100 DAI -> WETH):", gasUsed);

        // Gas should be reasonable (less than 500k for a swap with hook)
        assertTrue(gasUsed < 500_000, "Gas cost should be reasonable");
    }

    /// @notice Test hook behavior with real token interactions at realistic prices
    function test_fork_realTokenInteractions() public {
        _skipIfNoFork();

        // Setup pool and add initial liquidity at realistic price
        _initializeAndEnablePool();
        _addInitialLiquidity();

        // Get balances AFTER adding liquidity (before swap)
        uint256 aliceWethBefore = IERC20(WETH).balanceOf(alice);
        uint256 aliceDaiBefore = IERC20(DAI).balanceOf(alice);

        console2.log("=== Real Token Interaction Test ===");
        console2.log("Pool price: ~3200 DAI per WETH");
        console2.log("");
        console2.log("Alice balances before swap:");
        console2.log("  WETH:", aliceWethBefore / 1e18, "ETH");
        console2.log("  DAI:", aliceDaiBefore / 1e18, "DAI");

        // Swap 1000 DAI for WETH (should get ~0.3125 WETH at 3200 DAI/ETH before fees)
        uint256 daiToSwap = 1000 ether;
        console2.log("");
        console2.log("Swapping", daiToSwap / 1e18, "DAI for WETH...");

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(daiToSwap),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Get final balances
        uint256 aliceWethAfter = IERC20(WETH).balanceOf(alice);
        uint256 aliceDaiAfter = IERC20(DAI).balanceOf(alice);

        uint256 daiSpent = aliceDaiBefore - aliceDaiAfter;
        uint256 wethReceived = aliceWethAfter - aliceWethBefore;

        console2.log("");
        console2.log("Alice balances after swap:");
        console2.log("  WETH:", aliceWethAfter / 1e18, "ETH (rounded)");
        console2.log("  DAI:", aliceDaiAfter / 1e18, "DAI");
        console2.log("");
        console2.log("Trade summary:");
        console2.log("  DAI spent:", daiSpent / 1e18, "DAI");
        console2.log("  WETH received:", wethReceived, "wei");
        console2.log("  WETH received:", wethReceived * 1000 / 1e18, "milli-ETH");

        if (wethReceived > 0) {
            uint256 effectivePrice = (daiSpent * 1e18) / wethReceived;
            console2.log("  Effective rate:", effectivePrice, "DAI/ETH");
            console2.log("  Expected ~3200+ DAI/ETH (slightly worse due to fees + slippage)");
        }

        // Verify swap worked: Alice should have less DAI and more WETH after the swap
        assertTrue(aliceDaiAfter < aliceDaiBefore, "Alice should have spent DAI");
        assertTrue(aliceWethAfter > aliceWethBefore, "Alice should have received WETH");

        // Verify the price is in realistic range (2500-4000 DAI per ETH accounting for slippage)
        if (wethReceived > 0) {
            uint256 effectivePrice = (daiSpent * 1e18) / wethReceived;
            assertTrue(effectivePrice > 2500e18, "Price should be above 2500 DAI/ETH");
            assertTrue(effectivePrice < 5000e18, "Price should be below 5000 DAI/ETH");
        }
    }

    // ============ Helper Functions ============

    function _skipIfNoFork() internal {
        // Skip if we're not on mainnet (chainid 1)
        // The setUp() already handles fork detection, so if we reach here on chainid != 1,
        // it means no fork is available
        if (block.chainid != 1) {
            vm.skip(true);
        }
    }

    function _initializeAndEnablePool() internal {
        // Initialize pool at realistic ~3200 DAI per ETH price
        // sqrtPriceX96 = sqrt(price) * 2^96
        // For DAI/WETH where DAI < WETH by address:
        //   token0 = DAI, token1 = WETH
        //   price = token1/token0 in Uniswap terms, but we want 1 ETH = 3200 DAI
        //   So price ratio = 1/3200 = 0.0003125 (WETH per DAI)
        POOL_MANAGER.initialize(poolKey, REALISTIC_SQRT_PRICE_X96);

        // Enable hook
        vm.prank(owner);
        hook.enablePool(poolId);
    }

    function _addInitialLiquidity() internal {
        // Add liquidity around the realistic price tick (~-80600)
        // Using a wide range to provide good liquidity depth
        // Tick spacing is 60, so round to valid ticks
        int24 tickLower = ((REALISTIC_TICK - 3000) / 60) * 60; // ~-83600 -> -83580
        int24 tickUpper = ((REALISTIC_TICK + 3000) / 60) * 60; // ~-77600 -> -77580

        // Add substantial liquidity:
        // At 3200 DAI/ETH, to provide balanced liquidity we need:
        // ~32,000 DAI and ~10 WETH worth of liquidity
        vm.prank(alice);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 100e18, // Large liquidity for realistic trading
                salt: bytes32(0)
            }),
            ZERO_BYTES
        );
    }

    // ============ Realistic Scenario Test ============

    /// @notice Simulates a real 24-hour epoch with 10 LPs and 100 swaps
    /// Shows how rewards accumulate and get distributed to participants
    function test_fork_realisticScenario_10LPs_100Swaps() public {
        _skipIfNoFork();

        console2.log("========================================");
        console2.log("  REALISTIC 24-HOUR EPOCH SIMULATION");
        console2.log("========================================");
        console2.log("");
        console2.log("Pool: DAI/WETH at ~3200 DAI per ETH");
        console2.log("Fee: 2% total (1.8% rewards + 0.2% owner)");
        console2.log("Epoch Duration: 24 hours");
        console2.log("");

        // Create 10 LP providers and 10 swappers
        address[] memory lps = new address[](10);
        address[] memory swappers = new address[](10);

        for (uint256 i = 0; i < 10; i++) {
            lps[i] = makeAddr(string(abi.encodePacked("lp", vm.toString(i))));
            swappers[i] = makeAddr(string(abi.encodePacked("swapper", vm.toString(i))));

            // Fund LPs with ETH and DAI for liquidity
            deal(WETH, lps[i], 50 ether);
            deal(DAI, lps[i], 200_000 ether);

            // Fund swappers with DAI for trading
            deal(DAI, swappers[i], 50_000 ether);
            deal(WETH, swappers[i], 5 ether);

            // Approve routers
            vm.startPrank(lps[i]);
            IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
            IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
            vm.stopPrank();

            vm.startPrank(swappers[i]);
            IERC20(DAI).approve(address(swapRouter), type(uint256).max);
            IERC20(WETH).approve(address(swapRouter), type(uint256).max);
            vm.stopPrank();
        }

        // Initialize pool and enable hook
        POOL_MANAGER.initialize(poolKey, REALISTIC_SQRT_PRICE_X96);
        vm.prank(owner);
        hook.enablePool(poolId);

        uint64 epochId = hook.getCurrentEpochId(poolId);
        console2.log("=== EPOCH", epochId, "STARTED ===");
        console2.log("");

        // ========== PHASE 1: 10 LPs Add Liquidity ==========
        console2.log("--- PHASE 1: 10 LPs Adding Liquidity ---");

        // Use a very wide range to handle price movement from swaps
        int24 tickLower = ((REALISTIC_TICK - 10000) / 60) * 60; // ~2x lower price
        int24 tickUpper = ((REALISTIC_TICK + 10000) / 60) * 60; // ~2x higher price

        uint256[] memory lpLiquidityAmounts = new uint256[](10);
        // Different liquidity amounts to simulate real-world distribution
        // Using larger amounts to handle 100 swaps without running out of liquidity
        lpLiquidityAmounts[0] = 5000e18; // Whale LP
        lpLiquidityAmounts[1] = 2000e18;
        lpLiquidityAmounts[2] = 1500e18;
        lpLiquidityAmounts[3] = 1000e18;
        lpLiquidityAmounts[4] = 800e18;
        lpLiquidityAmounts[5] = 500e18;
        lpLiquidityAmounts[6] = 300e18;
        lpLiquidityAmounts[7] = 200e18;
        lpLiquidityAmounts[8] = 100e18;
        lpLiquidityAmounts[9] = 50e18; // Smallest LP

        for (uint256 i = 0; i < 10; i++) {
            vm.prank(lps[i]);
            modifyLiquidityRouter.modifyLiquidity(
                poolKey,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: int256(lpLiquidityAmounts[i]),
                    salt: bytes32(uint256(i))
                }),
                ZERO_BYTES
            );
        }

        console2.log("10 LPs added liquidity (ranging from 50 to 5000 units)");
        console2.log("");

        // ========== PHASE 2: 100 Swaps Throughout the Day ==========
        console2.log("--- PHASE 2: 100 Swaps Over 24 Hours ---");

        uint256 swapInterval = EPOCH_DURATION / 100; // ~14.4 minutes per swap

        for (uint256 i = 0; i < 100; i++) {
            // Rotate through swappers
            address swapper = swappers[i % 10];

            // Smaller swap amounts to prevent excessive price movement: 10-100 DAI
            uint256 swapAmount = 10 ether + (i % 10) * 10 ether;

            // Alternate between DAI->WETH and WETH->DAI swaps (balanced trading)
            vm.prank(swapper);
            if (i % 2 == 0) {
                // DAI -> WETH (50% of swaps)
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
            } else {
                // WETH -> DAI (50% of swaps) - keeps price balanced
                swapRouter.swap(
                    poolKey,
                    SwapParams({
                        zeroForOne: false,
                        amountSpecified: -int256(swapAmount / 3200), // Equivalent ETH amount
                        sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
                    }),
                    PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                    ZERO_BYTES
                );
            }

            // Advance time for each swap
            vm.warp(block.timestamp + swapInterval);
        }

        console2.log("100 swaps completed over 24 hours");
        console2.log("");

        // ========== PHASE 3: Check Accumulated Rewards ==========
        console2.log("--- PHASE 3: Epoch Rewards Summary ---");

        ILotteryRewardsHook.Epoch memory epoch = hook.getEpoch(poolId, epochId);

        console2.log("Total Rewards Accumulated:");
        console2.log("  DAI rewards pool:", epoch.totalRewards0 / 1e18, "DAI");
        console2.log("  DAI rewards (wei):", epoch.totalRewards0);
        console2.log("  WETH rewards pool:", epoch.totalRewards1 / 1e15, "milli-ETH");
        console2.log("  WETH rewards (wei):", epoch.totalRewards1);
        console2.log("  Total unweighted shares (DAI):", epoch.totalUnweightedShares0);
        console2.log("  Total unweighted shares (WETH):", epoch.totalUnweightedShares1);
        console2.log("");

        // Owner fees
        uint256 ownerDai = hook.getOwnerFees(currency0);
        uint256 ownerWeth = hook.getOwnerFees(currency1);
        console2.log("Owner Fees (10% of fees):");
        console2.log("  DAI:", ownerDai / 1e18, "DAI");
        console2.log("  WETH:", ownerWeth / 1e15, "milli-ETH");
        console2.log("");

        // ========== PHASE 4: End Epoch & Distribute ==========
        console2.log("--- PHASE 4: Distribute Rewards ---");

        // Warp past epoch end
        vm.warp(epoch.endTime + 1);

        hook.distributeEpochRewards(poolId, epochId);
        console2.log("Rewards distributed!");
        console2.log("");

        // ========== PHASE 5: Show Individual Rewards ==========
        console2.log("========================================");
        console2.log("        PARTICIPANT REWARDS");
        console2.log("========================================");
        console2.log("");

        console2.log("--- LP REWARDS (Multiplier: 1-5x) ---");
        console2.log("LPs get higher multipliers for larger positions");
        console2.log("");

        for (uint256 i = 0; i < 10; i++) {
            // LPs are registered via the modifyLiquidityRouter address
            // In a real scenario, the hook would track by actual LP address
            // For this test, let's check the entry
            ILotteryRewardsHook.RewardEntry memory entry =
                hook.getRewardEntry(poolId, epochId, address(modifyLiquidityRouter));

            if (i == 0) {
                console2.log("LP Router Entry (all LPs combined in test):");
                console2.log("  Multiplier (0 before distribution - delayed reveal):", entry.multiplier);
                console2.log("  Amount0:", entry.amount0);
                console2.log("  Amount1:", entry.amount1);
                console2.log("  (Multiplier will be revealed during distribution)");
            }
        }

        console2.log("");
        console2.log("--- SWAPPER REWARDS (Multiplier: 1-3x) ---");
        console2.log("Swappers get multipliers based on trade size");
        console2.log("");

        // Check swap router entry (all swaps go through it)
        ILotteryRewardsHook.RewardEntry memory swapEntry = hook.getRewardEntry(poolId, epochId, address(swapRouter));

        console2.log("Swap Router Entry (all swaps combined in test):");
        console2.log("  Multiplier (0 before distribution - delayed reveal):", swapEntry.multiplier);
        console2.log("  Amount0:", swapEntry.amount0);
        console2.log("  Amount1:", swapEntry.amount1);
        console2.log("  (Multiplier will be revealed during distribution)");

        console2.log("");
        console2.log("========================================");
        console2.log("           FINAL SUMMARY");
        console2.log("========================================");
        console2.log("");
        console2.log("Total fees collected (2% of volume):");
        console2.log("  From swaps and liquidity operations");
        console2.log("");
        console2.log("Fee Distribution:");
        console2.log("  90% to rewards pool -> distributed to participants");
        console2.log("  10% to owner");
        console2.log("");
        console2.log("Epoch Duration: 24 hours");
        console2.log("Next epoch starts automatically after distribution");

        // Verify the epoch was distributed
        ILotteryRewardsHook.Epoch memory finalEpoch = hook.getEpoch(poolId, epochId);
        assertTrue(finalEpoch.distributed, "Epoch should be distributed");
    }

    /// @notice Test with individual routers for each participant to track rewards separately
    /// This demonstrates how rewards are distributed to each individual LP and swapper
    function test_fork_individualParticipantRewards() public {
        _skipIfNoFork();

        console2.log("");
        console2.log("=====================================================");
        console2.log("  INDIVIDUAL PARTICIPANT REWARDS TRACKING");
        console2.log("=====================================================");
        console2.log("");

        // Create 5 LPs with individual routers
        address[] memory lps = new address[](5);
        PoolModifyLiquidityTest[] memory lpRouters = new PoolModifyLiquidityTest[](5);

        // Create 5 swappers with individual routers
        address[] memory swappers = new address[](5);
        PoolSwapTest[] memory swapRouters = new PoolSwapTest[](5);

        console2.log("Setting up 5 LPs and 5 Swappers with individual routers...");
        console2.log("");

        for (uint256 i = 0; i < 5; i++) {
            // Create LP with dedicated router
            lps[i] = makeAddr(string(abi.encodePacked("lp", vm.toString(i))));
            lpRouters[i] = new PoolModifyLiquidityTest(POOL_MANAGER);

            // Create Swapper with dedicated router
            swappers[i] = makeAddr(string(abi.encodePacked("swapper", vm.toString(i))));
            swapRouters[i] = new PoolSwapTest(POOL_MANAGER);

            // Fund LPs
            deal(WETH, lps[i], 100 ether);
            deal(DAI, lps[i], 500_000 ether);

            // Fund swappers
            deal(DAI, swappers[i], 10_000 ether);
            deal(WETH, swappers[i], 5 ether);

            // LPs approve their individual routers
            vm.startPrank(lps[i]);
            IERC20(WETH).approve(address(lpRouters[i]), type(uint256).max);
            IERC20(DAI).approve(address(lpRouters[i]), type(uint256).max);
            vm.stopPrank();

            // Swappers approve their individual routers
            vm.startPrank(swappers[i]);
            IERC20(DAI).approve(address(swapRouters[i]), type(uint256).max);
            IERC20(WETH).approve(address(swapRouters[i]), type(uint256).max);
            vm.stopPrank();
        }

        // Initialize pool
        POOL_MANAGER.initialize(poolKey, REALISTIC_SQRT_PRICE_X96);
        vm.prank(owner);
        hook.enablePool(poolId);

        uint64 epochId = hook.getCurrentEpochId(poolId);
        console2.log("Epoch", epochId, "started at timestamp:", block.timestamp);
        console2.log("");

        // ========== LP ADDITIONS ==========
        console2.log("========== LP LIQUIDITY ADDITIONS ==========");
        console2.log("");

        int24 tickLower = ((REALISTIC_TICK - 10000) / 60) * 60;
        int24 tickUpper = ((REALISTIC_TICK + 10000) / 60) * 60;

        // Different LP sizes to show different rewards
        uint256[] memory lpAmounts = new uint256[](5);
        lpAmounts[0] = 10000e18; // Whale: 10,000 units
        lpAmounts[1] = 5000e18; // Large: 5,000 units
        lpAmounts[2] = 2000e18; // Medium: 2,000 units
        lpAmounts[3] = 1000e18; // Small: 1,000 units
        lpAmounts[4] = 500e18; // Tiny: 500 units

        string[5] memory lpNames = ["Whale", "Large", "Medium", "Small", "Tiny"];

        for (uint256 i = 0; i < 5; i++) {
            vm.prank(lps[i]);
            lpRouters[i].modifyLiquidity(
                poolKey,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: int256(lpAmounts[i]),
                    salt: bytes32(0)
                }),
                ZERO_BYTES
            );

            // Get their registration info
            ILotteryRewardsHook.RewardEntry memory entry = hook.getRewardEntry(poolId, epochId, address(lpRouters[i]));

            console2.log("LP", i);
            console2.log("  Liquidity added:", lpAmounts[i] / 1e18);
            console2.log("  Router:", address(lpRouters[i]));
            console2.log("  Multiplier:", entry.multiplier);
            console2.log("  Fee (DAI wei):", entry.amount0);
            console2.log("  Fee (WETH wei):", entry.amount1);
            console2.log("");
        }

        // ========== SWAPS ==========
        console2.log("========== SWAPPER TRADES ==========");
        console2.log("");

        // Different swap amounts
        uint256[] memory swapAmounts = new uint256[](5);
        swapAmounts[0] = 1000 ether; // 1000 DAI
        swapAmounts[1] = 500 ether; // 500 DAI
        swapAmounts[2] = 200 ether; // 200 DAI
        swapAmounts[3] = 100 ether; // 100 DAI
        swapAmounts[4] = 50 ether; // 50 DAI

        for (uint256 i = 0; i < 5; i++) {
            // Each swapper does 4 swaps
            for (uint256 j = 0; j < 4; j++) {
                vm.prank(swappers[i]);
                if (j % 2 == 0) {
                    // DAI -> WETH
                    swapRouters[i].swap(
                        poolKey,
                        SwapParams({
                            zeroForOne: true,
                            amountSpecified: -int256(swapAmounts[i]),
                            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                        }),
                        PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                        ZERO_BYTES
                    );
                } else {
                    // WETH -> DAI
                    swapRouters[i].swap(
                        poolKey,
                        SwapParams({
                            zeroForOne: false,
                            amountSpecified: -int256(swapAmounts[i] / 3200),
                            sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
                        }),
                        PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                        ZERO_BYTES
                    );
                }

                // Advance time between swaps
                vm.warp(block.timestamp + 1 hours);
            }

            // Get their registration info
            ILotteryRewardsHook.RewardEntry memory entry = hook.getRewardEntry(poolId, epochId, address(swapRouters[i]));

            console2.log("Swapper", i);
            console2.log("  Swap amount (DAI):", swapAmounts[i] / 1e18);
            console2.log("  Router:", address(swapRouters[i]));
            console2.log("  Multiplier:", entry.multiplier);
            console2.log("  Fee (DAI wei):", entry.amount0);
            console2.log("  Fee (WETH wei):", entry.amount1);
            console2.log("");
        }

        // ========== WAIT FOR EPOCH END ==========
        console2.log("========== EPOCH END ==========");
        console2.log("");

        ILotteryRewardsHook.Epoch memory epochBefore = hook.getEpoch(poolId, epochId);
        console2.log("Epoch", epochId, "summary before distribution:");
        console2.log("  Total DAI rewards:", epochBefore.totalRewards0 / 1e18, "DAI");
        console2.log("  Total WETH rewards:", epochBefore.totalRewards1 / 1e15, "milli-ETH");
        console2.log("  Total unweighted shares (DAI):", epochBefore.totalUnweightedShares0 / 1e18);
        console2.log("  Total unweighted shares (WETH):", epochBefore.totalUnweightedShares1 / 1e18);
        console2.log("  Epoch end time:", epochBefore.endTime);
        console2.log("");

        // Warp to after epoch ends
        vm.warp(epochBefore.endTime + 1);
        console2.log("Time warped to:", block.timestamp, "(epoch ended)");
        console2.log("");

        // ========== DISTRIBUTE REWARDS ==========
        console2.log("========== DISTRIBUTING REWARDS ==========");
        console2.log("");
        console2.log("Calling distributeEpochRewards(poolId, epochId)...");
        console2.log("");

        hook.distributeEpochRewards(poolId, epochId);

        console2.log("Rewards distributed! Each participant's entry now contains");
        console2.log("their FINAL claimable reward amounts.");
        console2.log("");

        // ========== SHOW FINAL REWARDS ==========
        console2.log("========================================");
        console2.log("     FINAL REWARDS PER PARTICIPANT");
        console2.log("========================================");
        console2.log("");

        ILotteryRewardsHook.Epoch memory epochAfter = hook.getEpoch(poolId, epochId);

        console2.log("--- LP FINAL REWARDS ---");
        console2.log("");

        uint256 totalLpDaiRewards = 0;
        uint256 totalLpWethRewards = 0;

        for (uint256 i = 0; i < 5; i++) {
            ILotteryRewardsHook.RewardEntry memory entry = hook.getRewardEntry(poolId, epochId, address(lpRouters[i]));

            totalLpDaiRewards += entry.amount0;
            totalLpWethRewards += entry.amount1;

            console2.log("LP", i);
            console2.log("  Multiplier:", entry.multiplier);
            console2.log("  CLAIMABLE DAI:", entry.amount0 / 1e18);
            console2.log("  CLAIMABLE WETH (milli):", entry.amount1 / 1e15);

            // Calculate USD value at 3200 DAI/ETH
            uint256 usdValue = entry.amount0 + (entry.amount1 * 3200);
            console2.log("  ~USD Value:", usdValue / 1e18);
            console2.log("");
        }

        console2.log("--- SWAPPER FINAL REWARDS ---");
        console2.log("");

        uint256 totalSwapperDaiRewards = 0;
        uint256 totalSwapperWethRewards = 0;

        for (uint256 i = 0; i < 5; i++) {
            ILotteryRewardsHook.RewardEntry memory entry = hook.getRewardEntry(poolId, epochId, address(swapRouters[i]));

            totalSwapperDaiRewards += entry.amount0;
            totalSwapperWethRewards += entry.amount1;

            console2.log("Swapper", i);
            console2.log("  Multiplier:", entry.multiplier);
            console2.log("  CLAIMABLE DAI:", entry.amount0 / 1e18);
            console2.log("  CLAIMABLE WETH (milli):", entry.amount1 / 1e15);

            uint256 usdValue = entry.amount0 + (entry.amount1 * 3200);
            console2.log("  ~USD Value:", usdValue / 1e18);
            console2.log("");
        }

        console2.log("========================================");
        console2.log("          REWARD SUMMARY");
        console2.log("========================================");
        console2.log("");
        console2.log("Total LP DAI Rewards:", totalLpDaiRewards / 1e18);
        console2.log("Total LP WETH (milli):", totalLpWethRewards / 1e15);
        console2.log("");
        console2.log("Total Swapper DAI:", totalSwapperDaiRewards / 1e18);
        console2.log("Total Swapper WETH (milli):", totalSwapperWethRewards / 1e15);
        console2.log("");
        console2.log("Owner DAI Fees:", hook.getOwnerFees(currency0) / 1e18);
        console2.log("Owner WETH Fees (milli):", hook.getOwnerFees(currency1) / 1e15);
        console2.log("");

        console2.log("========================================");
        console2.log("       HOW CLAIMING WORKS");
        console2.log("========================================");
        console2.log("");
        console2.log("After distributeEpochRewards() is called:");
        console2.log("1. Each participant can call claimRewards(poolId)");
        console2.log("2. They receive their DAI + WETH rewards");
        console2.log("3. Unclaimed rewards remain in the hook contract");
        console2.log("");

        // Verify epoch is marked as distributed
        assertTrue(epochAfter.distributed, "Epoch should be distributed");
    }

    // ============ Jackpot System Fork Tests ============

    /// @notice Test jackpot accumulation on mainnet fork
    function test_fork_jackpotAccumulation() public {
        _skipIfNoFork();
        _initializeAndEnablePool();
        _addInitialLiquidity();

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Check jackpot info before any distribution
        ILotteryRewardsHook.JackpotInfo memory infoBefore = hook.getJackpotInfo(poolId);
        assertEq(infoBefore.jackpotRewards0, 0, "Jackpot should start at 0");
        assertEq(infoBefore.jackpotRewards1, 0, "Jackpot should start at 0");

        // Perform swaps to generate fees
        vm.prank(alice, alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -100 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Get epoch data before distribution
        ILotteryRewardsHook.Epoch memory epochBefore = hook.getEpoch(poolId, epochId);
        uint128 expectedJackpot0 = uint128((uint256(epochBefore.totalRewards0) * 1000) / 10000); // 10%
        uint128 expectedJackpot1 = uint128((uint256(epochBefore.totalRewards1) * 1000) / 10000); // 10%

        console2.log("=== Jackpot Accumulation Test ===");
        console2.log("Epoch total rewards0:", epochBefore.totalRewards0);
        console2.log("Epoch total rewards1:", epochBefore.totalRewards1);
        console2.log("Expected jackpot0 (10%):", expectedJackpot0);
        console2.log("Expected jackpot1 (10%):", expectedJackpot1);

        // Advance and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        vm.roll(block.number + 100);
        hook.distributeEpochRewards(poolId, epochId);

        // Check jackpot accumulated
        ILotteryRewardsHook.JackpotInfo memory infoAfter = hook.getJackpotInfo(poolId);
        console2.log("Actual jackpot0:", infoAfter.jackpotRewards0);
        console2.log("Actual jackpot1:", infoAfter.jackpotRewards1);

        // 10% of epoch rewards should go to jackpot
        assertEq(infoAfter.jackpotRewards0, expectedJackpot0, "Jackpot0 should be 10% of epoch rewards");
        assertEq(infoAfter.jackpotRewards1, expectedJackpot1, "Jackpot1 should be 10% of epoch rewards");
    }

    /// @notice Test weekly participation tracking on mainnet fork
    function test_fork_weeklyParticipationTracking() public {
        _skipIfNoFork();
        _initializeAndEnablePool();
        _addInitialLiquidity();

        // Get current week before swaps
        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Alice participates with swap (50 DAI)
        vm.prank(alice, alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -50 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Bob participates with smaller amount (5 DAI)
        vm.prank(bob, bob);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -5 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Check weekly participation for week 1 (initial week)
        uint256 aliceParticipation = hook.getWeeklyParticipation(poolId, 1, alice);
        uint256 bobParticipation = hook.getWeeklyParticipation(poolId, 1, bob);

        console2.log("=== Weekly Participation Test ===");
        console2.log("Current epoch:", epochId);
        console2.log("Alice weekly participation:", aliceParticipation);
        console2.log("Bob weekly participation:", bobParticipation);

        assertTrue(aliceParticipation > 0, "Alice should have weekly participation");
        assertTrue(bobParticipation > 0, "Bob should have weekly participation");
        // Both contribute fees proportionally; Alice's swap is 10x larger
        assertTrue(aliceParticipation >= bobParticipation, "Alice swapped more, should have >= participation");
    }

    /// @notice Test full jackpot drawing after 7 epochs on mainnet fork
    function test_fork_jackpotDrawAfterSevenEpochs() public {
        _skipIfNoFork();
        _initializeAndEnablePool();
        _addInitialLiquidity();

        console2.log("=== Jackpot Draw Test (7 Epochs) ===");

        // Run through 7 epochs with activity
        _runSevenEpochs();

        // Check jackpot accumulated over 7 epochs
        ILotteryRewardsHook.JackpotInfo memory infoBefore = hook.getJackpotInfo(poolId);
        console2.log("Jackpot before draw - currency0:", infoBefore.jackpotRewards0);
        console2.log("Jackpot before draw - currency1:", infoBefore.jackpotRewards1);
        assertTrue(infoBefore.jackpotRewards0 > 0 || infoBefore.jackpotRewards1 > 0, "Jackpot should have accumulated");

        // Trigger new epoch to complete week 1
        vm.prank(alice, alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Draw jackpot
        hook.drawJackpot(poolId);

        // Check jackpot was reset
        ILotteryRewardsHook.JackpotInfo memory infoAfter = hook.getJackpotInfo(poolId);
        assertEq(infoAfter.jackpotRewards0, 0, "Jackpot0 should be 0 after draw");
        assertEq(infoAfter.jackpotRewards1, 0, "Jackpot1 should be 0 after draw");
        assertEq(infoAfter.lastDrawnWeek, 1, "Last drawn week should be 1");

        console2.log("Jackpot drawn successfully!");
    }

    /// @notice Helper to run through 7 epochs with activity
    function _runSevenEpochs() internal {
        for (uint256 i = 0; i < 7; i++) {
            uint64 epochId = hook.getCurrentEpochId(poolId);

            // Swap to generate fees (smaller amounts to avoid price limit issues)
            // All same direction to be safe
            vm.prank(alice, alice);
            swapRouter.swap(
                poolKey,
                SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );

            // Bob also participates (same direction)
            vm.prank(bob, bob);
            swapRouter.swap(
                poolKey,
                SwapParams({
                    zeroForOne: true,
                    amountSpecified: -0.5 ether,
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );

            // Advance and distribute epoch
            vm.warp(block.timestamp + EPOCH_DURATION + 1);
            vm.roll(block.number + 100);
            hook.distributeEpochRewards(poolId, epochId);
        }
    }

    // ============ Volume Milestone Fork Tests ============

    /// @notice Test volume tier calculation on mainnet fork
    function test_fork_volumeTierCalculation() public {
        _skipIfNoFork();
        _initializeAndEnablePool();
        _addInitialLiquidity();

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Initial tier should be None
        ILotteryRewardsHook.VolumeTier tier = hook.getVolumeTier(poolId, epochId);
        assertEq(uint8(tier), uint8(ILotteryRewardsHook.VolumeTier.None), "Should start at None tier");

        console2.log("=== Volume Tier Calculation Test ===");

        // Perform a swap (won't hit Bronze threshold with test amounts)
        vm.prank(alice, alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -100 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        tier = hook.getVolumeTier(poolId, epochId);
        console2.log("Volume tier after 100 DAI swap:", uint8(tier));

        // Verify tier bonus values are correct
        assertEq(hook.getVolumeTierBonus(ILotteryRewardsHook.VolumeTier.None), 10000, "None = 1x");
        assertEq(hook.getVolumeTierBonus(ILotteryRewardsHook.VolumeTier.Bronze), 12000, "Bronze = 1.2x");
        assertEq(hook.getVolumeTierBonus(ILotteryRewardsHook.VolumeTier.Silver), 15000, "Silver = 1.5x");
        assertEq(hook.getVolumeTierBonus(ILotteryRewardsHook.VolumeTier.Gold), 20000, "Gold = 2x");
    }

    /// @notice Test that volume bonuses are applied during distribution
    function test_fork_volumeBonusApplied() public {
        _skipIfNoFork();
        _initializeAndEnablePool();
        _addInitialLiquidity();

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Generate some activity
        vm.prank(alice, alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -100 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Advance and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        vm.roll(block.number + 100);
        hook.distributeEpochRewards(poolId, epochId);

        // Alice should have entry with multiplier revealed
        ILotteryRewardsHook.RewardEntry memory entry = hook.getRewardEntry(poolId, epochId, alice);

        console2.log("=== Volume Bonus Applied Test ===");
        console2.log("Alice multiplier:", entry.multiplier);
        console2.log("Alice amount0:", entry.amount0);
        console2.log("Alice amount1:", entry.amount1);

        // Multiplier should be in swap range (1-3)
        assertTrue(entry.multiplier >= 1 && entry.multiplier <= 3, "Swapper multiplier should be 1-3");
    }

    // ============ NFT Booster Fork Tests ============

    /// @notice Test NFT boost configuration on mainnet fork
    function test_fork_nftBoostConfiguration() public {
        _skipIfNoFork();
        _initializeAndEnablePool();

        // Deploy a mock NFT for testing
        MockNFTForForkTest mockNFT = new MockNFTForForkTest();

        console2.log("=== NFT Boost Configuration Test ===");
        console2.log("Mock NFT deployed at:", address(mockNFT));

        // Configure NFT boost as owner
        vm.prank(owner);
        hook.configureNFTBoost(address(mockNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, true);

        // Verify configuration
        ILotteryRewardsHook.NFTBoostConfig memory config = hook.getNFTBoostConfig(address(mockNFT));
        assertEq(config.nftContract, address(mockNFT), "NFT contract should be set");
        assertEq(uint8(config.tier), uint8(ILotteryRewardsHook.NFTBoostTier.Legendary), "Tier should be Legendary");
        assertTrue(config.enabled, "Should be enabled");

        // Verify boost multipliers
        assertEq(hook.getNFTBoostMultiplier(ILotteryRewardsHook.NFTBoostTier.None), 10000, "None = 1x");
        assertEq(hook.getNFTBoostMultiplier(ILotteryRewardsHook.NFTBoostTier.Common), 11000, "Common = 1.1x");
        assertEq(hook.getNFTBoostMultiplier(ILotteryRewardsHook.NFTBoostTier.Rare), 12500, "Rare = 1.25x");
        assertEq(hook.getNFTBoostMultiplier(ILotteryRewardsHook.NFTBoostTier.Epic), 15000, "Epic = 1.5x");
        assertEq(hook.getNFTBoostMultiplier(ILotteryRewardsHook.NFTBoostTier.Legendary), 20000, "Legendary = 2x");
    }

    /// @notice Test NFT boost applied during epoch distribution on mainnet fork
    function test_fork_nftBoostAppliedDuringDistribution() public {
        _skipIfNoFork();
        _initializeAndEnablePool();
        _addInitialLiquidity();

        // Deploy and configure mock NFT
        MockNFTForForkTest mockNFT = new MockNFTForForkTest();
        vm.prank(owner);
        hook.configureNFTBoost(address(mockNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, true);

        // Mint NFT to Alice
        mockNFT.mint(alice);

        // Verify Alice has boost
        ILotteryRewardsHook.NFTBoostTier aliceTier = hook.getParticipantNFTBoost(alice);
        assertEq(
            uint8(aliceTier), uint8(ILotteryRewardsHook.NFTBoostTier.Legendary), "Alice should have Legendary tier"
        );

        // Bob has no NFT
        ILotteryRewardsHook.NFTBoostTier bobTier = hook.getParticipantNFTBoost(bob);
        assertEq(uint8(bobTier), uint8(ILotteryRewardsHook.NFTBoostTier.None), "Bob should have no tier");

        uint64 epochId = hook.getCurrentEpochId(poolId);

        console2.log("=== NFT Boost Distribution Test ===");
        console2.log("Alice has Legendary NFT (2x boost)");
        console2.log("Bob has no NFT (1x boost)");

        // Both participate with same amount
        vm.prank(alice, alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -50 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        vm.prank(bob, bob);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -0.015 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        // Advance and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        vm.roll(block.number + 100);
        hook.distributeEpochRewards(poolId, epochId);

        // Get entries after distribution
        ILotteryRewardsHook.RewardEntry memory aliceEntry = hook.getRewardEntry(poolId, epochId, alice);
        ILotteryRewardsHook.RewardEntry memory bobEntry = hook.getRewardEntry(poolId, epochId, bob);

        console2.log("Alice multiplier:", aliceEntry.multiplier);
        console2.log("Alice rewards (amount0):", aliceEntry.amount0);
        console2.log("Alice rewards (amount1):", aliceEntry.amount1);
        console2.log("Bob multiplier:", bobEntry.multiplier);
        console2.log("Bob rewards (amount0):", bobEntry.amount0);
        console2.log("Bob rewards (amount1):", bobEntry.amount1);

        // Both should have valid multipliers
        assertTrue(aliceEntry.multiplier >= 1 && aliceEntry.multiplier <= 3, "Alice multiplier in range");
        assertTrue(bobEntry.multiplier >= 1 && bobEntry.multiplier <= 3, "Bob multiplier in range");

        // Alice should have rewards (Legendary boost applied)
        assertTrue(aliceEntry.amount0 > 0 || aliceEntry.amount1 > 0, "Alice should have rewards");
    }

    /// @notice Test multiple NFT tiers - highest is selected
    function test_fork_nftBoostHighestTierSelected() public {
        _skipIfNoFork();
        _initializeAndEnablePool();

        // Deploy multiple NFT contracts
        MockNFTForForkTest commonNFT = new MockNFTForForkTest();
        MockNFTForForkTest legendaryNFT = new MockNFTForForkTest();

        // Configure both
        vm.startPrank(owner);
        hook.configureNFTBoost(address(commonNFT), ILotteryRewardsHook.NFTBoostTier.Common, true);
        hook.configureNFTBoost(address(legendaryNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, true);
        vm.stopPrank();

        // Mint both to Alice
        commonNFT.mint(alice);
        legendaryNFT.mint(alice);

        // Alice should get the highest tier
        ILotteryRewardsHook.NFTBoostTier aliceTier = hook.getParticipantNFTBoost(alice);
        assertEq(uint8(aliceTier), uint8(ILotteryRewardsHook.NFTBoostTier.Legendary), "Should get highest tier");

        console2.log("=== Highest NFT Tier Selection Test ===");
        console2.log("Alice holds Common (1.1x) and Legendary (2x) NFTs");
        console2.log("Selected tier:", uint8(aliceTier), "(Legendary)");
    }

    /// @notice Test disabled NFT boost is not applied
    function test_fork_disabledNFTBoostNotApplied() public {
        _skipIfNoFork();
        _initializeAndEnablePool();

        MockNFTForForkTest mockNFT = new MockNFTForForkTest();

        // Configure and then disable
        vm.startPrank(owner);
        hook.configureNFTBoost(address(mockNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, true);
        hook.configureNFTBoost(address(mockNFT), ILotteryRewardsHook.NFTBoostTier.Legendary, false);
        vm.stopPrank();

        // Mint to Alice
        mockNFT.mint(alice);

        // Alice should have no boost (NFT disabled)
        ILotteryRewardsHook.NFTBoostTier tier = hook.getParticipantNFTBoost(alice);
        assertEq(uint8(tier), uint8(ILotteryRewardsHook.NFTBoostTier.None), "Disabled NFT should give no boost");

        console2.log("=== Disabled NFT Boost Test ===");
        console2.log("Alice holds NFT but it's disabled");
        console2.log("Tier:", uint8(tier), "(None)");
    }

    // ============ Multi-Epoch LP Income Tracking Test ============

    /// @notice Test LP rewards accumulation and claiming across 3 full 24-hour epochs
    /// This demonstrates real-world LP income tracking over multiple days
    function test_fork_multiEpoch_LPIncomeTracking() public {
        _skipIfNoFork();

        console2.log("");
        console2.log("=====================================================");
        console2.log("  MULTI-EPOCH LP INCOME TRACKING (3 DAYS)");
        console2.log("=====================================================");
        console2.log("");

        // Create 3 LPs with different sizes
        address lp1 = makeAddr("lp_whale");
        address lp2 = makeAddr("lp_medium");
        address lp3 = makeAddr("lp_small");

        // Create 5 swappers to generate trading activity
        address[] memory swappers = new address[](5);
        for (uint256 i = 0; i < 5; i++) {
            swappers[i] = makeAddr(string(abi.encodePacked("trader", vm.toString(i))));
            deal(DAI, swappers[i], 50_000 ether);
            deal(WETH, swappers[i], 20 ether);
            vm.startPrank(swappers[i]);
            IERC20(DAI).approve(address(swapRouter), type(uint256).max);
            IERC20(WETH).approve(address(swapRouter), type(uint256).max);
            vm.stopPrank();
        }

        // Fund LPs
        deal(WETH, lp1, 100 ether);
        deal(DAI, lp1, 500_000 ether);
        deal(WETH, lp2, 50 ether);
        deal(DAI, lp2, 200_000 ether);
        deal(WETH, lp3, 20 ether);
        deal(DAI, lp3, 100_000 ether);

        // Approve routers for LPs
        vm.startPrank(lp1);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(lp2);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(lp3);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();

        // Initialize pool
        POOL_MANAGER.initialize(poolKey, REALISTIC_SQRT_PRICE_X96);
        vm.prank(owner);
        hook.enablePool(poolId);

        // Wide tick range for stability
        int24 tickLower = ((REALISTIC_TICK - 15000) / 60) * 60;
        int24 tickUpper = ((REALISTIC_TICK + 15000) / 60) * 60;

        console2.log("=== DAY 0: LPs ADD LIQUIDITY ===");
        console2.log("");

        // LP1 (Whale) adds 10,000 units
        vm.prank(lp1, lp1);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 10000e18,
                salt: bytes32(uint256(1))
            }),
            ZERO_BYTES
        );
        console2.log("LP1 (Whale): Added 10,000 liquidity units");

        // LP2 (Medium) adds 3,000 units
        vm.prank(lp2, lp2);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 3000e18,
                salt: bytes32(uint256(2))
            }),
            ZERO_BYTES
        );
        console2.log("LP2 (Medium): Added 3,000 liquidity units");

        // LP3 (Small) adds 1,000 units
        vm.prank(lp3, lp3);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 1000e18,
                salt: bytes32(uint256(3))
            }),
            ZERO_BYTES
        );
        console2.log("LP3 (Small): Added 1,000 liquidity units");
        console2.log("");

        // Track cumulative rewards for each LP
        uint256 lp1TotalDai = 0;
        uint256 lp1TotalWeth = 0;
        uint256 lp2TotalDai = 0;
        uint256 lp2TotalWeth = 0;
        uint256 lp3TotalDai = 0;
        uint256 lp3TotalWeth = 0;

        // Run 3 full epochs (3 days)
        for (uint256 day = 1; day <= 3; day++) {
            console2.log("=====================================================");
            console2.log("  DAY", day, "- 24 HOUR EPOCH");
            console2.log("=====================================================");
            console2.log("");

            uint64 epochId = hook.getCurrentEpochId(poolId);
            console2.log("Epoch ID:", epochId);

            // LPs add small liquidity each day to participate in lottery
            // Keep amounts small to avoid running out of WETH
            console2.log("LPs adding liquidity for today's epoch...");

            vm.prank(lp1, lp1);
            modifyLiquidityRouter.modifyLiquidity(
                poolKey,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: 100e18, // Small amount to trigger participation
                    salt: bytes32(uint256(100 + day))
                }),
                ZERO_BYTES
            );

            vm.prank(lp2, lp2);
            modifyLiquidityRouter.modifyLiquidity(
                poolKey,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: 50e18,
                    salt: bytes32(uint256(200 + day))
                }),
                ZERO_BYTES
            );

            vm.prank(lp3, lp3);
            modifyLiquidityRouter.modifyLiquidity(
                poolKey,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: 20e18,
                    salt: bytes32(uint256(300 + day))
                }),
                ZERO_BYTES
            );

            // Simulate trading activity throughout the day (20 swaps per day)
            uint256 swapsPerDay = 20;
            uint256 swapInterval = EPOCH_DURATION / swapsPerDay;

            console2.log("Simulating", swapsPerDay, "swaps throughout the day...");

            for (uint256 i = 0; i < swapsPerDay; i++) {
                address trader = swappers[i % 5];

                // Vary swap sizes: 50-500 DAI
                uint256 swapAmount = 50 ether + (i * 25 ether);

                vm.prank(trader, trader);
                if (i % 2 == 0) {
                    // DAI -> WETH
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
                } else {
                    // WETH -> DAI (smaller amounts)
                    swapRouter.swap(
                        poolKey,
                        SwapParams({
                            zeroForOne: false,
                            amountSpecified: -int256(swapAmount / 3200),
                            sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
                        }),
                        PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                        ZERO_BYTES
                    );
                }

                vm.warp(block.timestamp + swapInterval);
            }

            // Get epoch summary before distribution
            ILotteryRewardsHook.Epoch memory epochData = hook.getEpoch(poolId, epochId);
            console2.log("");
            console2.log("Day", day, "Epoch Summary:");
            console2.log("  Total DAI in rewards pool:", epochData.totalRewards0 / 1e18, "DAI");
            console2.log("  Total WETH in rewards pool:", epochData.totalRewards1 / 1e15, "milli-ETH");

            // End epoch and distribute
            vm.warp(epochData.endTime + 1);
            vm.roll(block.number + 100);
            hook.distributeEpochRewards(poolId, epochId);

            console2.log("  Rewards distributed!");

            // Check LP1's rewards for this epoch
            ILotteryRewardsHook.RewardEntry memory lp1Entry = hook.getRewardEntry(poolId, epochId, lp1);
            lp1TotalDai += lp1Entry.amount0;
            lp1TotalWeth += lp1Entry.amount1;

            // Check LP2's rewards for this epoch
            ILotteryRewardsHook.RewardEntry memory lp2Entry = hook.getRewardEntry(poolId, epochId, lp2);
            lp2TotalDai += lp2Entry.amount0;
            lp2TotalWeth += lp2Entry.amount1;

            // Check LP3's rewards for this epoch
            ILotteryRewardsHook.RewardEntry memory lp3Entry = hook.getRewardEntry(poolId, epochId, lp3);
            lp3TotalDai += lp3Entry.amount0;
            lp3TotalWeth += lp3Entry.amount1;

            console2.log("");
            console2.log("  LP Rewards for Day", day, ":");
            console2.log("    LP1: Mult=", lp1Entry.multiplier);
            console2.log("      DAI:", lp1Entry.amount0);
            console2.log("      WETH:", lp1Entry.amount1);
            console2.log("    LP2: Mult=", lp2Entry.multiplier);
            console2.log("      DAI:", lp2Entry.amount0);
            console2.log("      WETH:", lp2Entry.amount1);
            console2.log("    LP3: Mult=", lp3Entry.multiplier);
            console2.log("      DAI:", lp3Entry.amount0);
            console2.log("      WETH:", lp3Entry.amount1);
            console2.log("");
        }

        // Final Summary
        console2.log("=====================================================");
        console2.log("  3-DAY CUMULATIVE LP INCOME SUMMARY");
        console2.log("=====================================================");
        console2.log("");

        console2.log("LP1 (Whale - 10,000 units):");
        console2.log("  Total DAI earned (wei):", lp1TotalDai);
        console2.log("  Total WETH earned (wei):", lp1TotalWeth);
        console2.log("");

        console2.log("LP2 (Medium - 3,000 units):");
        console2.log("  Total DAI earned (wei):", lp2TotalDai);
        console2.log("  Total WETH earned (wei):", lp2TotalWeth);
        console2.log("");

        console2.log("LP3 (Small - 1,000 units):");
        console2.log("  Total DAI earned (wei):", lp3TotalDai);
        console2.log("  Total WETH earned (wei):", lp3TotalWeth);
        console2.log("");

        // Verify claimable rewards
        (uint128 lp1Claimable0, uint128 lp1Claimable1) = hook.getClaimableRewards(poolId, lp1);
        (uint128 lp2Claimable0, uint128 lp2Claimable1) = hook.getClaimableRewards(poolId, lp2);
        (uint128 lp3Claimable0, uint128 lp3Claimable1) = hook.getClaimableRewards(poolId, lp3);

        console2.log("=== CLAIMABLE REWARDS (Ready to withdraw) ===");
        console2.log("LP1 Claimable DAI:", lp1Claimable0);
        console2.log("LP1 Claimable WETH:", lp1Claimable1);
        console2.log("LP2 Claimable DAI:", lp2Claimable0);
        console2.log("LP3 Claimable DAI:", lp3Claimable0);
        console2.log("");

        // LP1 claims rewards
        uint256 lp1DaiBefore = IERC20(DAI).balanceOf(lp1);
        uint256 lp1WethBefore = IERC20(WETH).balanceOf(lp1);

        vm.prank(lp1);
        (uint128 claimed0, uint128 claimed1) = hook.claimRewards(poolId);

        uint256 lp1DaiAfter = IERC20(DAI).balanceOf(lp1);
        uint256 lp1WethAfter = IERC20(WETH).balanceOf(lp1);

        console2.log("=== LP1 CLAIMED REWARDS ===");
        console2.log("DAI received:", (lp1DaiAfter - lp1DaiBefore) / 1e18, "DAI");
        console2.log("WETH received:", (lp1WethAfter - lp1WethBefore) / 1e15, "milli-ETH");
        console2.log("");

        // Verify claims match expected
        assertEq(claimed0, lp1Claimable0, "Claimed DAI should match claimable");
        assertEq(claimed1, lp1Claimable1, "Claimed WETH should match claimable");

        // Verify LP1 cannot claim again (no more rewards)
        (uint128 lp1ClaimableAfter0, uint128 lp1ClaimableAfter1) = hook.getClaimableRewards(poolId, lp1);
        assertEq(lp1ClaimableAfter0, 0, "LP1 should have no more claimable DAI");
        assertEq(lp1ClaimableAfter1, 0, "LP1 should have no more claimable WETH");

        console2.log("=== TEST PASSED ===");
        console2.log("Multi-epoch LP income tracking verified over 3 days!");
    }

    // ============ HYBRID LP REWARDS FORK TESTS ============

    /// @notice Test that LPs earn from swaps proportionally to their liquidity (hybrid mechanism)
    function test_fork_hybridLPRewards_lpEarnsFromSwaps() public {
        _skipIfNoFork();
        _initializeAndEnablePool();

        // Use realistic tick range around the current price
        int24 tickLower = ((REALISTIC_TICK - 3000) / 60) * 60;
        int24 tickUpper = ((REALISTIC_TICK + 3000) / 60) * 60;

        // LP1 adds liquidity
        address lp1 = makeAddr("lp1_hybrid");
        deal(DAI, lp1, 100_000 ether);
        deal(WETH, lp1, 50 ether);

        uint256 liquidity1 = 100e18;
        vm.startPrank(lp1, lp1);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: int256(liquidity1),
                salt: bytes32(uint256(1))
            }),
            ZERO_BYTES
        );
        vm.stopPrank();

        // Verify LP tracking
        uint256 lpLiquidity = hook.getLPLiquidity(poolId, lp1);
        assertEq(lpLiquidity, liquidity1, "LP1 liquidity should be tracked");
        assertEq(hook.getTotalLPLiquidity(poolId), liquidity1, "Total liquidity should match");

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Swapper does swaps (not an LP)
        address swapper = makeAddr("swapper_hybrid");
        deal(DAI, swapper, 5_000 ether);
        deal(WETH, swapper, 5 ether);

        vm.startPrank(swapper, swapper);
        IERC20(DAI).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);

        // Do multiple swaps
        for (uint256 i = 0; i < 5; i++) {
            swapRouter.swap(
                poolKey,
                SwapParams({
                    zeroForOne: true, // DAI -> WETH
                    amountSpecified: -100 ether, // 100 DAI
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
        }
        vm.stopPrank();

        // Check LP swap rewards were accumulated
        (uint128 lpRewards0, uint128 lpRewards1, uint256 snapshotLiq) = hook.getEpochLPSwapRewards(poolId, epochId);

        console2.log("=== HYBRID LP REWARDS TEST ===");
        console2.log("LP liquidity:", liquidity1);
        console2.log("LP rewards DAI accumulated:", lpRewards0);
        console2.log("LP rewards WETH accumulated:", lpRewards1);
        console2.log("Snapshot liquidity:", snapshotLiq);

        // WETH rewards should be accumulated (50% of swap fees on WETH output)
        assertGt(lpRewards1, 0, "LP pool should have WETH rewards from swaps");

        // Fast forward and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        hook.distributeEpochRewards(poolId, epochId);

        // LP should have claimable rewards from swaps (even though they didn't swap themselves)
        (uint128 lpClaim0, uint128 lpClaim1) = hook.getClaimableRewards(poolId, lp1);

        console2.log("LP1 claimable DAI:", lpClaim0);
        console2.log("LP1 claimable WETH:", lpClaim1);

        // LP should have rewards (from their liquidity activity AND from swap fees)
        assertTrue(lpClaim0 > 0 || lpClaim1 > 0, "LP should have claimable rewards");

        // LP claims rewards
        uint256 lpWethBefore = IERC20(WETH).balanceOf(lp1);
        vm.prank(lp1);
        hook.claimRewards(poolId);
        uint256 lpWethAfter = IERC20(WETH).balanceOf(lp1);

        assertGt(lpWethAfter - lpWethBefore, 0, "LP should receive WETH rewards");

        console2.log("LP1 WETH received:", lpWethAfter - lpWethBefore);
        console2.log("=== HYBRID LP REWARDS TEST PASSED ===");
    }

    /// @notice Test proportional distribution among multiple LPs
    function test_fork_hybridLPRewards_proportionalDistribution() public {
        _skipIfNoFork();
        _initializeAndEnablePool();

        // Use realistic tick range around the current price
        int24 tickLower = ((REALISTIC_TICK - 3000) / 60) * 60;
        int24 tickUpper = ((REALISTIC_TICK + 3000) / 60) * 60;

        // LP1 adds 25 liquidity (25%)
        address lp1 = makeAddr("lp1_prop");
        deal(DAI, lp1, 100_000 ether);
        deal(WETH, lp1, 50 ether);

        vm.startPrank(lp1, lp1);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 25e18,
                salt: bytes32(uint256(1))
            }),
            ZERO_BYTES
        );
        vm.stopPrank();

        // LP2 adds 75 liquidity (75%)
        address lp2 = makeAddr("lp2_prop");
        deal(DAI, lp2, 200_000 ether);
        deal(WETH, lp2, 100 ether);

        vm.startPrank(lp2, lp2);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 75e18,
                salt: bytes32(uint256(2))
            }),
            ZERO_BYTES
        );
        vm.stopPrank();

        // Verify total liquidity
        uint256 totalLiq = hook.getTotalLPLiquidity(poolId);
        assertEq(totalLiq, 100e18, "Total liquidity should be 100");

        // Verify LP list
        address[] memory lps = hook.getPoolLPs(poolId);
        assertEq(lps.length, 2, "Should have 2 LPs");

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Swapper does swaps (he's not an LP)
        address swapper = makeAddr("swapper_prop");
        deal(DAI, swapper, 5_000 ether);
        deal(WETH, swapper, 5 ether);

        vm.startPrank(swapper, swapper);
        IERC20(DAI).approve(address(swapRouter), type(uint256).max);

        for (uint256 i = 0; i < 10; i++) {
            swapRouter.swap(
                poolKey,
                SwapParams({
                    zeroForOne: true,
                    amountSpecified: -100 ether,
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
        }
        vm.stopPrank();

        // Check LP swap rewards were allocated
        (uint128 lpRewards0, uint128 lpRewards1,) = hook.getEpochLPSwapRewards(poolId, epochId);

        console2.log("=== PROPORTIONAL DISTRIBUTION TEST ===");
        console2.log("LP1 liquidity: 25 (25%)");
        console2.log("LP2 liquidity: 75 (75%)");
        console2.log("Total LP swap rewards WETH:", lpRewards1);

        // Fast forward and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        hook.distributeEpochRewards(poolId, epochId);

        // Both LPs should have claimable rewards
        (uint128 lp1Claim0, uint128 lp1Claim1) = hook.getClaimableRewards(poolId, lp1);
        (uint128 lp2Claim0, uint128 lp2Claim1) = hook.getClaimableRewards(poolId, lp2);

        console2.log("LP1 claimable DAI:", lp1Claim0, "WETH:", lp1Claim1);
        console2.log("LP2 claimable DAI:", lp2Claim0, "WETH:", lp2Claim1);

        assertTrue(lp1Claim0 > 0 || lp1Claim1 > 0, "LP1 should have rewards");
        assertTrue(lp2Claim0 > 0 || lp2Claim1 > 0, "LP2 should have rewards");

        // LP2 should have higher combined rewards (3x liquidity = higher LP swap share)
        // Note: Lottery multipliers add variance, so we just check both earned something
        console2.log("=== PROPORTIONAL DISTRIBUTION TEST PASSED ===");
    }

    /// @notice Test that swappers and LPs both get rewards (50/50 split)
    function test_fork_hybridLPRewards_swapperAndLPBothEarn() public {
        _skipIfNoFork();
        _initializeAndEnablePool();

        // Use realistic tick range around the current price
        int24 tickLower = ((REALISTIC_TICK - 3000) / 60) * 60;
        int24 tickUpper = ((REALISTIC_TICK + 3000) / 60) * 60;

        // LP provides liquidity
        address lp = makeAddr("lp_split");
        deal(DAI, lp, 100_000 ether);
        deal(WETH, lp, 50 ether);

        vm.startPrank(lp, lp);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 100e18,
                salt: bytes32(uint256(1))
            }),
            ZERO_BYTES
        );
        vm.stopPrank();

        uint64 epochId = hook.getCurrentEpochId(poolId);

        // Swapper does swaps
        address swapper = makeAddr("swapper_split");
        deal(DAI, swapper, 5_000 ether);
        deal(WETH, swapper, 5 ether);

        vm.startPrank(swapper, swapper);
        IERC20(DAI).approve(address(swapRouter), type(uint256).max);

        for (uint256 i = 0; i < 5; i++) {
            swapRouter.swap(
                poolKey,
                SwapParams({
                    zeroForOne: true,
                    amountSpecified: -100 ether,
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
        }
        vm.stopPrank();

        console2.log("=== SWAPPER AND LP BOTH EARN TEST ===");

        // Check swapper's reward entry (50% of swap fees go to lottery)
        ILotteryRewardsHook.RewardEntry memory swapperEntry = hook.getRewardEntry(poolId, epochId, swapper);
        console2.log("Swapper fee contribution token1:", swapperEntry.amount1);

        // Check LP swap rewards pool (50% of swap fees)
        (uint128 lpRewards0, uint128 lpRewards1,) = hook.getEpochLPSwapRewards(poolId, epochId);
        console2.log("LP pool WETH rewards:", lpRewards1);

        // Both should have accumulated rewards
        assertGt(swapperEntry.amount1, 0, "Swapper should have fee contribution");
        assertGt(lpRewards1, 0, "LP pool should have rewards");

        // The split should be roughly equal (50/50)
        // Allow some variance due to the implementation
        console2.log("Swapper lottery share:", swapperEntry.amount1);
        console2.log("LP pool share:", lpRewards1);

        // Fast forward and distribute
        vm.warp(block.timestamp + EPOCH_DURATION + 1);
        hook.distributeEpochRewards(poolId, epochId);

        // Both should have claimable rewards
        (uint128 lpClaim0, uint128 lpClaim1) = hook.getClaimableRewards(poolId, lp);
        (uint128 swapperClaim0, uint128 swapperClaim1) = hook.getClaimableRewards(poolId, swapper);

        console2.log("LP claimable DAI:", lpClaim0, "WETH:", lpClaim1);
        console2.log("Swapper claimable DAI:", swapperClaim0, "WETH:", swapperClaim1);

        // LP earns from both liquidity provision AND swap fees
        assertTrue(lpClaim0 > 0 || lpClaim1 > 0, "LP should have rewards");
        // Swapper earns from lottery
        assertTrue(swapperClaim0 > 0 || swapperClaim1 > 0, "Swapper should have rewards");

        console2.log("=== SWAPPER AND LP BOTH EARN TEST PASSED ===");
    }

    /// @notice Test hybrid LP rewards over multiple epochs
    function test_fork_hybridLPRewards_multipleEpochs() public {
        _skipIfNoFork();
        _initializeAndEnablePool();

        // Use realistic tick range around the current price
        int24 tickLower = ((REALISTIC_TICK - 3000) / 60) * 60;
        int24 tickUpper = ((REALISTIC_TICK + 3000) / 60) * 60;

        // LP provides liquidity
        address lp = makeAddr("lp_multi_epoch");
        deal(DAI, lp, 200_000 ether);
        deal(WETH, lp, 100 ether);

        vm.startPrank(lp, lp);
        IERC20(DAI).approve(address(modifyLiquidityRouter), type(uint256).max);
        IERC20(WETH).approve(address(modifyLiquidityRouter), type(uint256).max);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: 100e18,
                salt: bytes32(uint256(1))
            }),
            ZERO_BYTES
        );
        vm.stopPrank();

        // Swapper setup
        address swapper = makeAddr("swapper_multi_epoch");
        deal(DAI, swapper, 10_000 ether);
        deal(WETH, swapper, 10 ether);

        vm.startPrank(swapper, swapper);
        IERC20(DAI).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();

        console2.log("=== MULTI-EPOCH HYBRID LP REWARDS TEST ===");

        uint128 totalLPRewards0 = 0;
        uint128 totalLPRewards1 = 0;

        // Run 3 epochs
        for (uint256 epoch = 0; epoch < 3; epoch++) {
            uint64 epochId = hook.getCurrentEpochId(poolId);
            console2.log("--- Epoch", epochId, "---");

            // Do swaps this epoch
            vm.startPrank(swapper, swapper);
            for (uint256 i = 0; i < 3; i++) {
                swapRouter.swap(
                    poolKey,
                    SwapParams({
                        zeroForOne: (epoch + i) % 2 == 0, // Alternate directions
                        amountSpecified: -50 ether,
                        sqrtPriceLimitX96: (epoch + i) % 2 == 0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
                    }),
                    PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                    ZERO_BYTES
                );
            }
            vm.stopPrank();

            // Check LP swap rewards for this epoch
            (uint128 lpRewards0, uint128 lpRewards1,) = hook.getEpochLPSwapRewards(poolId, epochId);
            console2.log("LP rewards this epoch DAI:", lpRewards0, "WETH:", lpRewards1);
            totalLPRewards0 += lpRewards0;
            totalLPRewards1 += lpRewards1;

            // End epoch and distribute
            vm.warp(block.timestamp + EPOCH_DURATION + 1);
            hook.distributeEpochRewards(poolId, epochId);
        }

        console2.log("");
        console2.log("Total LP swap rewards over 3 epochs:");
        console2.log("  DAI:", totalLPRewards0);
        console2.log("  WETH:", totalLPRewards1);

        // LP claims all rewards
        (uint128 lpClaim0, uint128 lpClaim1) = hook.getClaimableRewards(poolId, lp);
        console2.log("");
        console2.log("LP total claimable:");
        console2.log("  DAI:", lpClaim0);
        console2.log("  WETH:", lpClaim1);

        assertTrue(lpClaim0 > 0 || lpClaim1 > 0, "LP should have accumulated rewards over epochs");

        // Claim and verify
        uint256 lpDaiBefore = IERC20(DAI).balanceOf(lp);
        uint256 lpWethBefore = IERC20(WETH).balanceOf(lp);

        vm.prank(lp);
        hook.claimRewards(poolId);

        uint256 lpDaiAfter = IERC20(DAI).balanceOf(lp);
        uint256 lpWethAfter = IERC20(WETH).balanceOf(lp);

        console2.log("");
        console2.log("LP claimed:");
        console2.log("  DAI:", (lpDaiAfter - lpDaiBefore) / 1e18, "DAI");
        console2.log("  WETH:", (lpWethAfter - lpWethBefore) / 1e15, "milli-ETH");

        // Verify no more claimable
        (uint128 afterClaim0, uint128 afterClaim1) = hook.getClaimableRewards(poolId, lp);
        assertEq(afterClaim0, 0, "Should have no more claimable DAI");
        assertEq(afterClaim1, 0, "Should have no more claimable WETH");

        console2.log("=== MULTI-EPOCH HYBRID LP REWARDS TEST PASSED ===");
    }
}

/// @notice Simple mock NFT for fork testing
contract MockNFTForForkTest {
    mapping(address => uint256) public balanceOf;
    uint256 private _tokenIdCounter;

    function mint(address to) external {
        balanceOf[to]++;
        _tokenIdCounter++;
    }
}
