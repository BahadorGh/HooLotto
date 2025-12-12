// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "openzeppelin-contracts/contracts/token/ERC721/IERC721.sol";

import {ILotteryRewardsHook} from "./interfaces/ILotteryRewardsHook.sol";

/// @title LotteryRewardsHook
/// @notice A Uniswap V4 hook that implements a lottery-based rewards system for LPs and swappers
/// @dev Collects 2% total fees (1.8% for rewards, 0.2% for owner) and distributes with random multipliers
/// @author HooLotto Team
contract LotteryRewardsHook is BaseHook, Ownable, ReentrancyGuard, ILotteryRewardsHook {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using SafeCast for int256;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    // ============ Constants ============

    /// @inheritdoc ILotteryRewardsHook
    uint16 public constant override REWARDS_FEE_BPS = 180; // 1.8%

    /// @inheritdoc ILotteryRewardsHook
    uint16 public constant override OWNER_FEE_BPS = 20; // 0.2%

    /// @notice Total fee in basis points (2%)
    uint16 public constant TOTAL_FEE_BPS = 200;

    /// @notice Basis points denominator
    uint16 public constant BPS_DENOMINATOR = 10000;

    /// @inheritdoc ILotteryRewardsHook
    uint64 public constant override EPOCH_DURATION = 24 hours;

    /// @inheritdoc ILotteryRewardsHook
    uint8 public constant override MAX_LP_MULTIPLIER = 5;

    /// @inheritdoc ILotteryRewardsHook
    uint8 public constant override MAX_SWAP_MULTIPLIER = 3;

    /// @notice Number of epochs per jackpot week (7 days = 7 epochs)
    uint8 public constant EPOCHS_PER_WEEK = 7;

    /// @notice Percentage of epoch rewards that go to jackpot (10%)
    uint16 public constant JACKPOT_PERCENTAGE_BPS = 1000;

    /// @notice Percentage of swap fees that go to LP pool (50%)
    /// @inheritdoc ILotteryRewardsHook
    uint16 public constant override LP_SWAP_FEE_SHARE_BPS = 5000;

    /// @notice Volume milestone thresholds (in USD value, scaled by 1e18)
    uint256 public constant VOLUME_TIER_BRONZE = 100_000e18; // $100K
    uint256 public constant VOLUME_TIER_SILVER = 500_000e18; // $500K
    uint256 public constant VOLUME_TIER_GOLD = 1_000_000e18; // $1M

    /// @notice Volume tier bonus multipliers (in basis points, 10000 = 1x)
    uint16 public constant VOLUME_BONUS_NONE = 10000; // 1x
    uint16 public constant VOLUME_BONUS_BRONZE = 12000; // 1.2x
    uint16 public constant VOLUME_BONUS_SILVER = 15000; // 1.5x
    uint16 public constant VOLUME_BONUS_GOLD = 20000; // 2x

    /// @notice NFT boost multipliers (in basis points, 10000 = 1x)
    uint16 public constant NFT_BOOST_NONE = 10000; // 1x
    uint16 public constant NFT_BOOST_COMMON = 11000; // 1.1x
    uint16 public constant NFT_BOOST_RARE = 12500; // 1.25x
    uint16 public constant NFT_BOOST_EPIC = 15000; // 1.5x
    uint16 public constant NFT_BOOST_LEGENDARY = 20000; // 2x

    // ============ State Variables ============

    /// @notice Pool configuration and state
    mapping(PoolId => PoolConfig) public poolConfigs;

    /// @notice Epoch data per pool: poolId => epochId => Epoch
    mapping(PoolId => mapping(uint64 => Epoch)) public epochs;

    /// @notice Reward entries per pool per epoch: poolId => epochId => participant => RewardEntry
    mapping(PoolId => mapping(uint64 => mapping(address => RewardEntry))) public rewardEntries;

    /// @notice List of participants per epoch: poolId => epochId => participants[]
    mapping(PoolId => mapping(uint64 => address[])) public epochParticipants;

    /// @notice Track if participant is already registered in epoch: poolId => epochId => participant => bool
    mapping(PoolId => mapping(uint64 => mapping(address => bool))) public isParticipantRegistered;

    /// @notice Last claimed epoch per participant: poolId => participant => lastClaimedEpochId
    mapping(PoolId => mapping(address => uint64)) public lastClaimedEpoch;

    /// @notice Accumulated owner fees per currency
    mapping(Currency => uint256) public ownerFees;

    /// @notice Pool rewards balances: poolId => currency => amount
    mapping(PoolId => mapping(Currency => uint256)) public poolRewardsBalance;

    /// @notice Store pool keys for claim operations
    mapping(PoolId => PoolKey) public poolKeys;

    /// @notice Jackpot information per pool
    mapping(PoolId => JackpotInfo) public jackpotInfo;

    /// @notice Weekly participation per pool: poolId => weekNumber => participant => participation
    mapping(PoolId => mapping(uint64 => mapping(address => uint256))) public weeklyParticipation;

    /// @notice Total weekly participation per pool: poolId => weekNumber => WeeklyParticipation
    mapping(PoolId => mapping(uint64 => WeeklyParticipation)) public weeklyTotals;

    /// @notice List of participants per week: poolId => weekNumber => participants[]
    mapping(PoolId => mapping(uint64 => address[])) public weeklyParticipants;

    /// @notice Track if participant is registered for week: poolId => weekNumber => participant => bool
    mapping(PoolId => mapping(uint64 => mapping(address => bool))) public isWeeklyParticipantRegistered;

    /// @notice Volume tracking per epoch: poolId => epochId => totalVolume
    mapping(PoolId => mapping(uint64 => uint256)) public epochVolume;

    /// @notice NFT boost configurations: nftContract => NFTBoostConfig
    mapping(address => NFTBoostConfig) public nftBoostConfigs;

    /// @notice List of configured NFT boost contracts
    address[] public nftBoostContracts;

    /// @notice LP liquidity tracking per pool: poolId => lp => liquidity
    mapping(PoolId => mapping(address => uint128)) public lpLiquidity;

    /// @notice Total LP liquidity per pool: poolId => totalLiquidity
    mapping(PoolId => uint256) public totalLPLiquidity;

    /// @notice List of LPs per pool: poolId => lps[]
    mapping(PoolId => address[]) public poolLPs;

    /// @notice Track if LP is already in the list: poolId => lp => bool
    mapping(PoolId => mapping(address => bool)) public isLPRegistered;

    /// @notice LP swap rewards per epoch: poolId => epochId => EpochLPSwapRewards
    mapping(PoolId => mapping(uint64 => EpochLPSwapRewards)) public epochLPSwapRewards;

    // ============ Constructor ============

    /// @notice Constructs the LotteryRewardsHook
    /// @param _poolManager The Uniswap V4 PoolManager
    /// @param _owner The initial owner address
    constructor(IPoolManager _poolManager, address _owner) BaseHook(_poolManager) Ownable(_owner) {}

    // ============ Hook Permissions ============

    /// @inheritdoc BaseHook
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: true,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: true,
            afterRemoveLiquidityReturnDelta: true
        });
    }

    // ============ Hook Callbacks ============

    /// @notice Extracts the actual participant address from hookData or falls back to tx.origin
    /// @dev If hookData contains an encoded address (20+ bytes), use it. Otherwise use tx.origin.
    ///      This allows custom routers to pass the user address while maintaining compatibility
    ///      with standard Uniswap routers that don't pass hookData.
    /// @param hookData The hook data passed from the router
    /// @return participant The resolved participant address
    function _resolveParticipant(bytes calldata hookData) internal view returns (address participant) {
        if (hookData.length >= 20) {
            // Custom router passed user address in hookData
            participant = abi.decode(hookData, (address));
            // Validate it's not zero address
            if (participant == address(0)) {
                participant = tx.origin;
            }
        } else {
            // Standard router - fallback to tx.origin (the EOA that initiated the transaction)
            // Note: This won't work correctly for smart contract wallets
            participant = tx.origin;
        }
    }

    /// @notice Called after pool initialization to store pool key
    function _afterInitialize(address, PoolKey calldata key, uint160, int24) internal override returns (bytes4) {
        PoolId poolId = key.toId();
        poolKeys[poolId] = key;
        return IHooks.afterInitialize.selector;
    }

    /// @notice Called after liquidity is added - collects fees and registers LP for lottery rewards
    function _afterAddLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta,
        bytes calldata hookData
    ) internal override returns (bytes4, BalanceDelta) {
        PoolId poolId = key.toId();

        // If pool not enabled, skip
        if (!poolConfigs[poolId].enabled) {
            return (IHooks.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
        }

        // Only process if tokens are being added (negative amounts mean user is paying)
        int128 amt0 = delta.amount0();
        int128 amt1 = delta.amount1();
        if (amt0 >= 0 && amt1 >= 0) {
            return (IHooks.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
        }

        // Calculate fee amounts (2% total: 1.8% rewards + 0.2% owner)
        uint128 contribution0 = amt0 < 0 ? uint128(uint256(int256(-amt0))) : 0;
        uint128 contribution1 = amt1 < 0 ? uint128(uint256(int256(-amt1))) : 0;

        uint128 totalFee0 = uint128((uint256(contribution0) * TOTAL_FEE_BPS) / BPS_DENOMINATOR);
        uint128 totalFee1 = uint128((uint256(contribution1) * TOTAL_FEE_BPS) / BPS_DENOMINATOR);
        uint128 rewardFee0 = uint128((uint256(contribution0) * REWARDS_FEE_BPS) / BPS_DENOMINATOR);
        uint128 rewardFee1 = uint128((uint256(contribution1) * REWARDS_FEE_BPS) / BPS_DENOMINATOR);
        uint128 ownerFee0 = totalFee0 - rewardFee0;
        uint128 ownerFee1 = totalFee1 - rewardFee1;

        // Take fees from the pool to this hook
        if (totalFee0 > 0) {
            poolManager.take(key.currency0, address(this), totalFee0);
        }
        if (totalFee1 > 0) {
            poolManager.take(key.currency1, address(this), totalFee1);
        }

        // Accumulate fees
        ownerFees[key.currency0] += ownerFee0;
        ownerFees[key.currency1] += ownerFee1;
        poolRewardsBalance[poolId][key.currency0] += rewardFee0;
        poolRewardsBalance[poolId][key.currency1] += rewardFee1;

        _ensureCurrentEpoch(poolId);

        // Resolve actual participant (from hookData or tx.origin)
        address participant = _resolveParticipant(hookData);

        // Track LP position for hybrid rewards (LP earns from swaps too)
        if (params.liquidityDelta > 0) {
            _updateLPPosition(poolId, participant, uint128(uint256(params.liquidityDelta)), true);
        }

        // Register participant (multiplier will be revealed at epoch distribution)
        _registerParticipant(poolId, participant, rewardFee0, rewardFee1, true);

        // Return the delta representing what we took (positive means we took tokens)
        return (IHooks.afterAddLiquidity.selector, toBalanceDelta(int128(totalFee0), int128(totalFee1)));
    }

    /// @notice Called after liquidity is removed - collects fees from LP fees and registers for lottery
    function _afterRemoveLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta feesAccrued,
        bytes calldata hookData
    ) internal override returns (bytes4, BalanceDelta) {
        PoolId poolId = key.toId();

        // Resolve actual participant first (needed for LP tracking even if pool disabled)
        address participant = _resolveParticipant(hookData);

        // Track LP position removal (do this even if pool is disabled to keep accurate tracking)
        if (params.liquidityDelta < 0) {
            _updateLPPosition(poolId, participant, uint128(uint256(-params.liquidityDelta)), false);
        }

        // If pool not enabled, skip fee processing
        if (!poolConfigs[poolId].enabled) {
            return (IHooks.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
        }

        // Only process if there are fees (positive amounts going to LP)
        int128 feeAmt0 = feesAccrued.amount0();
        int128 feeAmt1 = feesAccrued.amount1();
        if (feeAmt0 <= 0 && feeAmt1 <= 0) {
            return (IHooks.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
        }

        // Calculate fee amounts from the LP fees being withdrawn
        uint128 contribution0 = feeAmt0 > 0 ? uint128(uint256(int256(feeAmt0))) : 0;
        uint128 contribution1 = feeAmt1 > 0 ? uint128(uint256(int256(feeAmt1))) : 0;

        uint128 totalFee0 = uint128((uint256(contribution0) * TOTAL_FEE_BPS) / BPS_DENOMINATOR);
        uint128 totalFee1 = uint128((uint256(contribution1) * TOTAL_FEE_BPS) / BPS_DENOMINATOR);
        uint128 rewardFee0 = uint128((uint256(contribution0) * REWARDS_FEE_BPS) / BPS_DENOMINATOR);
        uint128 rewardFee1 = uint128((uint256(contribution1) * REWARDS_FEE_BPS) / BPS_DENOMINATOR);
        uint128 ownerFee0 = totalFee0 - rewardFee0;
        uint128 ownerFee1 = totalFee1 - rewardFee1;

        // Take fees from the fees that would go to the LP
        // Negative delta means we're taking from what the LP would receive
        if (totalFee0 > 0) {
            poolManager.take(key.currency0, address(this), totalFee0);
        }
        if (totalFee1 > 0) {
            poolManager.take(key.currency1, address(this), totalFee1);
        }

        // Accumulate fees
        ownerFees[key.currency0] += ownerFee0;
        ownerFees[key.currency1] += ownerFee1;
        poolRewardsBalance[poolId][key.currency0] += rewardFee0;
        poolRewardsBalance[poolId][key.currency1] += rewardFee1;

        _ensureCurrentEpoch(poolId);

        // Register participant (multiplier will be revealed at epoch distribution)
        _registerParticipant(poolId, participant, rewardFee0, rewardFee1, true);

        // Return positive delta since we're taking tokens from what the LP would receive
        return (IHooks.afterRemoveLiquidity.selector, toBalanceDelta(int128(totalFee0), int128(totalFee1)));
    }

    /// @notice Called after a swap - collects fees and registers swapper for lottery rewards
    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal override returns (bytes4, int128) {
        PoolId poolId = key.toId();

        // If pool not enabled, skip
        if (!poolConfigs[poolId].enabled) {
            return (IHooks.afterSwap.selector, 0);
        }

        // Fee is taken from the output token (what the swapper receives)
        // For zeroForOne=true: user pays token0, receives token1 (output is token1)
        // For zeroForOne=false: user pays token1, receives token0 (output is token0)
        bool specifiedTokenIs0 = (params.amountSpecified < 0 == params.zeroForOne);
        (Currency feeCurrency, int128 swapAmount) =
            specifiedTokenIs0 ? (key.currency1, delta.amount1()) : (key.currency0, delta.amount0());

        // In Uniswap V4 delta: positive = PoolManager owes recipient (user receives tokens)
        // We take fees from what user receives, so we need swapAmount > 0
        if (swapAmount <= 0) {
            return (IHooks.afterSwap.selector, 0);
        }

        uint128 outputAmount = uint128(uint256(int256(swapAmount)));
        uint128 totalFee = uint128((uint256(outputAmount) * TOTAL_FEE_BPS) / BPS_DENOMINATOR);
        uint128 rewardFee = uint128((uint256(outputAmount) * REWARDS_FEE_BPS) / BPS_DENOMINATOR);
        uint128 ownerFee = totalFee - rewardFee;

        // Take fee from the output that would go to the swapper
        if (totalFee > 0) {
            poolManager.take(feeCurrency, address(this), totalFee);
        }

        // Accumulate owner fees
        ownerFees[feeCurrency] += ownerFee;
        poolRewardsBalance[poolId][feeCurrency] += rewardFee;

        _ensureCurrentEpoch(poolId);

        // Split reward fee between swapper and LP pools (50/50)
        uint128 lpShare = uint128((uint256(rewardFee) * LP_SWAP_FEE_SHARE_BPS) / BPS_DENOMINATOR);
        uint128 swapperShare = rewardFee - lpShare;

        // Track LP swap rewards for this epoch
        uint64 currentEpochId = poolConfigs[poolId].currentEpochId;
        EpochLPSwapRewards storage lpRewards = epochLPSwapRewards[poolId][currentEpochId];
        if (specifiedTokenIs0) {
            lpRewards.lpSwapRewards1 += lpShare;
        } else {
            lpRewards.lpSwapRewards0 += lpShare;
        }
        // Snapshot total liquidity for fair distribution
        if (lpRewards.totalLiquidity == 0) {
            lpRewards.totalLiquidity = totalLPLiquidity[poolId];
        }

        emit SwapRewardsSplit(poolId, currentEpochId, lpShare, swapperShare);

        // Resolve actual participant (from hookData or tx.origin)
        address participant = _resolveParticipant(hookData);

        // Register swapper for their share (multiplier will be revealed at epoch distribution)
        uint128 contribution0 = specifiedTokenIs0 ? 0 : swapperShare;
        uint128 contribution1 = specifiedTokenIs0 ? swapperShare : 0;
        _registerParticipant(poolId, participant, contribution0, contribution1, false);

        // Return positive delta indicating we're taking from the output
        return (IHooks.afterSwap.selector, int128(totalFee));
    }

    // ============ External Functions ============

    /// @inheritdoc ILotteryRewardsHook
    function enablePool(PoolId poolId) external override onlyOwner {
        if (poolConfigs[poolId].enabled) revert PoolAlreadyEnabled();

        poolConfigs[poolId].enabled = true;
        _startNewEpoch(poolId);
    }

    /// @inheritdoc ILotteryRewardsHook
    function disablePool(PoolId poolId) external override onlyOwner {
        if (!poolConfigs[poolId].enabled) revert PoolNotEnabled();
        poolConfigs[poolId].enabled = false;
    }

    /// @inheritdoc ILotteryRewardsHook
    function depositRewards(PoolId poolId, uint128 amount0, uint128 amount1) external payable override nonReentrant {
        if (!poolConfigs[poolId].enabled) revert PoolNotEnabled();

        PoolKey memory key = poolKeys[poolId];

        // Handle deposits
        if (amount0 > 0) {
            if (key.currency0.isAddressZero()) {
                if (msg.value < amount0) revert InsufficientFunds();
            } else {
                IERC20(Currency.unwrap(key.currency0)).safeTransferFrom(msg.sender, address(this), amount0);
            }
            poolRewardsBalance[poolId][key.currency0] += amount0;
        }

        if (amount1 > 0) {
            if (key.currency1.isAddressZero()) {
                if (msg.value < amount1) revert InsufficientFunds();
            } else {
                IERC20(Currency.unwrap(key.currency1)).safeTransferFrom(msg.sender, address(this), amount1);
            }
            poolRewardsBalance[poolId][key.currency1] += amount1;
        }

        emit RewardsDeposited(poolId, msg.sender, amount0, amount1);
    }

    /// @inheritdoc ILotteryRewardsHook
    function distributeEpochRewards(PoolId poolId, uint64 epochId) external override nonReentrant {
        _distributeEpoch(poolId, epochId);
    }

    /// @notice Internal function to distribute epoch rewards
    /// @dev Multipliers are calculated here using deterministic randomness based on block hash
    function _distributeEpoch(PoolId poolId, uint64 epochId) internal {
        Epoch storage epoch = epochs[poolId][epochId];

        // Skip if already distributed or epoch hasn't ended
        if (epoch.distributed) return;
        if (block.timestamp < epoch.endTime) revert EpochNotEnded();

        // Record the end block for deterministic randomness (if not already set)
        if (epoch.endBlock == 0) {
            epoch.endBlock = block.number;
        }

        epoch.distributed = true;

        // If there are no participants, just mark as distributed
        address[] storage participants = epochParticipants[poolId][epochId];
        uint256 participantCount = participants.length;

        if (participantCount == 0) {
            emit EpochDistributed(poolId, epochId, 0, 0, 0);
            return;
        }

        // Calculate jackpot allocation (10% of rewards)
        uint128 jackpotAmount0 = uint128((uint256(epoch.totalRewards0) * JACKPOT_PERCENTAGE_BPS) / BPS_DENOMINATOR);
        uint128 jackpotAmount1 = uint128((uint256(epoch.totalRewards1) * JACKPOT_PERCENTAGE_BPS) / BPS_DENOMINATOR);

        // Add to jackpot pool
        jackpotInfo[poolId].jackpotRewards0 += jackpotAmount0;
        jackpotInfo[poolId].jackpotRewards1 += jackpotAmount1;

        // Remaining rewards for distribution (90%)
        uint128 totalRewards0 = epoch.totalRewards0 - jackpotAmount0;
        uint128 totalRewards1 = epoch.totalRewards1 - jackpotAmount1;

        // Check volume tier and apply bonus
        VolumeTier tier = _calculateVolumeTier(epochVolume[poolId][epochId]);
        uint16 volumeBonus = _getVolumeTierBonusInternal(tier);

        if (tier != VolumeTier.None) {
            emit VolumeMilestoneReached(poolId, epochId, tier, epochVolume[poolId][epochId]);
        }

        // Generate epoch seed for deterministic multiplier calculation
        // This uses the block hash from when distribution was first triggered
        // If endBlock is too old (>256 blocks), we use a recent block instead
        uint256 seedBlock;
        if (block.number > 256 && epoch.endBlock < block.number - 256) {
            // endBlock is too old, use a recent block
            seedBlock = block.number - 1;
        } else {
            seedBlock = epoch.endBlock;
        }
        bytes32 epochSeed = keccak256(abi.encodePacked(blockhash(seedBlock), PoolId.unwrap(poolId), epochId));

        // First pass: assign multipliers and calculate total weighted shares
        uint256 totalWeightedShares = 0;
        for (uint256 i = 0; i < participantCount; i++) {
            address participant = participants[i];
            RewardEntry storage entry = rewardEntries[poolId][epochId][participant];

            // Calculate deterministic multiplier for this participant
            uint8 maxMult = entry.isLP ? MAX_LP_MULTIPLIER : MAX_SWAP_MULTIPLIER;
            bytes32 participantSeed = keccak256(abi.encodePacked(epochSeed, participant, i));
            uint8 multiplier = uint8((uint256(participantSeed) % maxMult) + 1);
            entry.multiplier = multiplier;

            emit MultiplierRevealed(poolId, epochId, participant, multiplier);

            // Get NFT boost for this participant
            NFTBoostTier nftTier = _getParticipantNFTBoostInternal(participant);
            uint16 nftBoost = _getNFTBoostMultiplierInternal(nftTier);

            // Emit NFT boost event if applicable
            if (nftTier != NFTBoostTier.None) {
                emit NFTBoostApplied(poolId, epochId, participant, nftTier, nftBoost);
            }

            // Add to total weighted shares (with volume bonus and NFT boost applied)
            // Combined formula: base * multiplier * volumeBonus / BPS * nftBoost / BPS
            uint256 weightedAmount0 = (uint256(entry.amount0) * multiplier * volumeBonus * nftBoost)
                / (uint256(BPS_DENOMINATOR) * BPS_DENOMINATOR);
            uint256 weightedAmount1 = (uint256(entry.amount1) * multiplier * volumeBonus * nftBoost)
                / (uint256(BPS_DENOMINATOR) * BPS_DENOMINATOR);
            totalWeightedShares += weightedAmount0 + weightedAmount1;
        }

        if (totalWeightedShares == 0) {
            emit EpochDistributed(poolId, epochId, 0, 0, 0);
            return;
        }

        // Second pass: calculate final rewards based on weighted shares
        for (uint256 i = 0; i < participantCount; i++) {
            address participant = participants[i];
            RewardEntry storage entry = rewardEntries[poolId][epochId][participant];

            // Get NFT boost for this participant (same as first pass)
            NFTBoostTier nftTier = _getParticipantNFTBoostInternal(participant);
            uint16 nftBoost = _getNFTBoostMultiplierInternal(nftTier);

            // Calculate weighted share for this participant (with volume bonus and NFT boost)
            uint256 weightedShare0 = (uint256(entry.amount0) * entry.multiplier * volumeBonus * nftBoost)
                / (uint256(BPS_DENOMINATOR) * BPS_DENOMINATOR);
            uint256 weightedShare1 = (uint256(entry.amount1) * entry.multiplier * volumeBonus * nftBoost)
                / (uint256(BPS_DENOMINATOR) * BPS_DENOMINATOR);

            // Calculate final reward based on proportion of weighted shares
            // Reset amounts first, then calculate
            uint128 finalAmount0 = 0;
            uint128 finalAmount1 = 0;

            if (totalRewards0 > 0 && weightedShare0 > 0) {
                finalAmount0 = uint128((uint256(totalRewards0) * weightedShare0) / totalWeightedShares);
            }
            if (totalRewards1 > 0 && weightedShare1 > 0) {
                finalAmount1 = uint128((uint256(totalRewards1) * weightedShare1) / totalWeightedShares);
            }

            entry.amount0 = finalAmount0;
            entry.amount1 = finalAmount1;
        }

        // Third pass: distribute LP swap rewards proportionally to liquidity
        _distributeLPSwapRewards(poolId, epochId, epochSeed, volumeBonus);

        emit EpochDistributed(poolId, epochId, totalRewards0, totalRewards1, participantCount);
    }

    /// @inheritdoc ILotteryRewardsHook
    function claimRewards(PoolId poolId) external override nonReentrant returns (uint128 claimed0, uint128 claimed1) {
        uint64 lastClaimed = lastClaimedEpoch[poolId][msg.sender];
        uint64 currentEpochId = poolConfigs[poolId].currentEpochId;

        PoolKey memory key = poolKeys[poolId];

        // Iterate through all epochs since last claim (including current if distributed)
        for (uint64 epochId = lastClaimed + 1; epochId <= currentEpochId; epochId++) {
            Epoch storage epoch = epochs[poolId][epochId];

            // Auto-distribute if epoch ended but not yet distributed
            if (!epoch.distributed && block.timestamp >= epoch.endTime) {
                _distributeEpoch(poolId, epochId);
            }

            // Skip if still not distributed (e.g., current epoch hasn't ended)
            if (!epoch.distributed) continue;

            RewardEntry storage entry = rewardEntries[poolId][epochId][msg.sender];

            if (entry.amount0 > 0 || entry.amount1 > 0) {
                claimed0 += entry.amount0;
                claimed1 += entry.amount1;

                // Clear the entry to prevent double claiming
                entry.amount0 = 0;
                entry.amount1 = 0;
            }

            lastClaimedEpoch[poolId][msg.sender] = epochId;
        }

        if (claimed0 == 0 && claimed1 == 0) revert NoRewardsToClaim();

        // Transfer rewards to claimer
        if (claimed0 > 0) {
            _transferCurrency(key.currency0, msg.sender, claimed0);
            poolRewardsBalance[poolId][key.currency0] -= claimed0;
        }
        if (claimed1 > 0) {
            _transferCurrency(key.currency1, msg.sender, claimed1);
            poolRewardsBalance[poolId][key.currency1] -= claimed1;
        }

        emit RewardsClaimed(poolId, msg.sender, claimed0, claimed1);
    }

    /// @inheritdoc ILotteryRewardsHook
    function withdrawOwnerFees(Currency currency, address recipient) external override onlyOwner nonReentrant {
        uint256 amount = ownerFees[currency];
        if (amount == 0) revert NoRewardsToClaim();

        ownerFees[currency] = 0;
        _transferCurrency(currency, recipient, amount);

        emit OwnerFeesWithdrawn(currency, amount, recipient);
    }

    // ============ View Functions ============

    /// @inheritdoc ILotteryRewardsHook
    function getCurrentEpochId(PoolId poolId) external view override returns (uint64) {
        return poolConfigs[poolId].currentEpochId;
    }

    /// @inheritdoc ILotteryRewardsHook
    function getEpoch(PoolId poolId, uint64 epochId) external view override returns (Epoch memory) {
        return epochs[poolId][epochId];
    }

    /// @inheritdoc ILotteryRewardsHook
    function getRewardEntry(PoolId poolId, uint64 epochId, address participant)
        external
        view
        override
        returns (RewardEntry memory)
    {
        return rewardEntries[poolId][epochId][participant];
    }

    /// @inheritdoc ILotteryRewardsHook
    function getClaimableRewards(PoolId poolId, address participant)
        external
        view
        override
        returns (uint128 claimable0, uint128 claimable1)
    {
        uint64 lastClaimed = lastClaimedEpoch[poolId][participant];
        uint64 currentEpochId = poolConfigs[poolId].currentEpochId;

        // Check all epochs from lastClaimed+1 up to and including currentEpochId
        // (current epoch can be claimed if it's already been distributed)
        for (uint64 epochId = lastClaimed + 1; epochId <= currentEpochId; epochId++) {
            Epoch storage epoch = epochs[poolId][epochId];
            if (!epoch.distributed) continue;

            RewardEntry storage entry = rewardEntries[poolId][epochId][participant];
            claimable0 += entry.amount0;
            claimable1 += entry.amount1;
        }
    }

    /// @inheritdoc ILotteryRewardsHook
    function getOwnerFees(Currency currency) external view override returns (uint256) {
        return ownerFees[currency];
    }

    /// @inheritdoc ILotteryRewardsHook
    function isPoolEnabled(PoolId poolId) external view override returns (bool) {
        return poolConfigs[poolId].enabled;
    }

    /// @notice Gets the pool key for a pool ID
    /// @param poolId The pool ID
    /// @return The pool key
    function getPoolKey(PoolId poolId) external view returns (PoolKey memory) {
        return poolKeys[poolId];
    }

    // ============ Internal Functions ============

    /// @notice Ensures a current epoch exists, creating one if needed
    /// @dev Automatically distributes the previous epoch when starting a new one
    /// @param poolId The pool ID
    function _ensureCurrentEpoch(PoolId poolId) internal {
        uint64 currentEpochId = poolConfigs[poolId].currentEpochId;
        Epoch storage epoch = epochs[poolId][currentEpochId];

        // If current epoch has ended, auto-distribute it and start a new one
        if (block.timestamp >= epoch.endTime) {
            // Auto-distribute the ended epoch (if not already distributed)
            if (!epoch.distributed && currentEpochId > 0) {
                _distributeEpoch(poolId, currentEpochId);
            }
            _startNewEpoch(poolId);
        }
    }

    /// @notice Starts a new epoch for a pool
    /// @param poolId The pool ID
    function _startNewEpoch(PoolId poolId) internal {
        uint64 newEpochId = poolConfigs[poolId].currentEpochId + 1;
        poolConfigs[poolId].currentEpochId = newEpochId;

        // Initialize jackpot week start if this is the first epoch
        if (jackpotInfo[poolId].weekStartEpochId == 0) {
            jackpotInfo[poolId].weekStartEpochId = newEpochId;
        }

        epochs[poolId][newEpochId] = Epoch({
            startTime: uint64(block.timestamp),
            endTime: uint64(block.timestamp + EPOCH_DURATION),
            endBlock: 0, // Will be set when epoch ends
            totalRewards0: 0,
            totalRewards1: 0,
            totalUnweightedShares0: 0,
            totalUnweightedShares1: 0,
            distributed: false
        });

        emit EpochStarted(poolId, newEpochId, uint64(block.timestamp));
    }

    /// @notice Registers a participant for rewards in the current epoch
    /// @dev Multiplier is NOT assigned here - it will be revealed during epoch distribution
    /// @param poolId The pool ID
    /// @param participant The participant address
    /// @param amount0 The amount of currency0
    /// @param amount1 The amount of currency1
    /// @param isLP Whether this is from providing liquidity
    function _registerParticipant(PoolId poolId, address participant, uint128 amount0, uint128 amount1, bool isLP)
        internal
    {
        uint64 currentEpochId = poolConfigs[poolId].currentEpochId;
        Epoch storage epoch = epochs[poolId][currentEpochId];
        RewardEntry storage entry = rewardEntries[poolId][currentEpochId][participant];

        // Add to participant list if not already registered
        if (!isParticipantRegistered[poolId][currentEpochId][participant]) {
            epochParticipants[poolId][currentEpochId].push(participant);
            isParticipantRegistered[poolId][currentEpochId][participant] = true;
            entry.epochId = currentEpochId;
            entry.isLP = isLP;
            // multiplier remains 0 until epoch distribution (delayed reveal)
        }

        // Update epoch totals (unweighted - multipliers applied during distribution)
        epoch.totalRewards0 += amount0;
        epoch.totalRewards1 += amount1;
        epoch.totalUnweightedShares0 += amount0;
        epoch.totalUnweightedShares1 += amount1;

        // Update participant entry
        entry.amount0 += amount0;
        entry.amount1 += amount1;

        // Track volume for milestones (amount0 + amount1 as combined volume)
        uint256 contribution = uint256(amount0) + uint256(amount1);
        epochVolume[poolId][currentEpochId] += contribution;

        // Track weekly participation for jackpot eligibility
        uint64 weekNumber = _getWeekNumber(poolId, currentEpochId);
        weeklyParticipation[poolId][weekNumber][participant] += contribution;
        weeklyTotals[poolId][weekNumber].totalParticipation += contribution;

        // Add to weekly participant list if not already registered
        if (!isWeeklyParticipantRegistered[poolId][weekNumber][participant]) {
            weeklyParticipants[poolId][weekNumber].push(participant);
            isWeeklyParticipantRegistered[poolId][weekNumber][participant] = true;
            weeklyTotals[poolId][weekNumber].participantCount++;
        }

        emit ParticipantRegistered(poolId, participant, amount0, amount1, isLP);
    }

    /// @notice Gets the week number for an epoch
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @return weekNumber The week number (epochId / EPOCHS_PER_WEEK)
    function _getWeekNumber(PoolId poolId, uint64 epochId) internal view returns (uint64) {
        // Initialize week start epoch if not set
        JackpotInfo storage info = jackpotInfo[poolId];
        if (info.weekStartEpochId == 0) {
            return 1; // First week
        }
        return ((epochId - info.weekStartEpochId) / EPOCHS_PER_WEEK) + 1;
    }

    /// @notice Calculates the volume tier based on total epoch volume
    /// @param volume The total volume
    /// @return tier The volume tier
    function _calculateVolumeTier(uint256 volume) internal pure returns (VolumeTier) {
        if (volume >= VOLUME_TIER_GOLD) return VolumeTier.Gold;
        if (volume >= VOLUME_TIER_SILVER) return VolumeTier.Silver;
        if (volume >= VOLUME_TIER_BRONZE) return VolumeTier.Bronze;
        return VolumeTier.None;
    }

    /// @notice Gets the bonus multiplier for a volume tier (internal)
    /// @param tier The volume tier
    /// @return bonus The bonus multiplier in basis points
    function _getVolumeTierBonusInternal(VolumeTier tier) internal pure returns (uint16) {
        if (tier == VolumeTier.Gold) return VOLUME_BONUS_GOLD;
        if (tier == VolumeTier.Silver) return VOLUME_BONUS_SILVER;
        if (tier == VolumeTier.Bronze) return VOLUME_BONUS_BRONZE;
        return VOLUME_BONUS_NONE;
    }

    /// @notice Updates an LP's liquidity position tracking
    /// @param poolId The pool ID
    /// @param lp The LP address
    /// @param liquidityDelta The liquidity change amount
    /// @param isIncrease True if adding liquidity, false if removing
    function _updateLPPosition(PoolId poolId, address lp, uint128 liquidityDelta, bool isIncrease) internal {
        if (liquidityDelta == 0) return;

        // Add LP to list if new
        if (!isLPRegistered[poolId][lp]) {
            poolLPs[poolId].push(lp);
            isLPRegistered[poolId][lp] = true;
        }

        if (isIncrease) {
            lpLiquidity[poolId][lp] += liquidityDelta;
            totalLPLiquidity[poolId] += liquidityDelta;
        } else {
            // Ensure we don't underflow
            uint128 currentLiquidity = lpLiquidity[poolId][lp];
            uint128 reduction = liquidityDelta > currentLiquidity ? currentLiquidity : liquidityDelta;
            lpLiquidity[poolId][lp] -= reduction;
            totalLPLiquidity[poolId] -= reduction;
        }

        emit LPPositionUpdated(poolId, lp, lpLiquidity[poolId][lp], isIncrease);
    }

    /// @notice Distributes LP swap rewards proportionally to liquidity share
    /// @dev LPs earn from swaps based on their liquidity proportion, with lottery multiplier and bonuses
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @param epochSeed The random seed for multiplier calculation
    /// @param volumeBonus The volume tier bonus in basis points
    function _distributeLPSwapRewards(PoolId poolId, uint64 epochId, bytes32 epochSeed, uint16 volumeBonus) internal {
        EpochLPSwapRewards storage lpRewards = epochLPSwapRewards[poolId][epochId];

        // Skip if no LP swap rewards or no liquidity
        if ((lpRewards.lpSwapRewards0 == 0 && lpRewards.lpSwapRewards1 == 0) || lpRewards.totalLiquidity == 0) {
            return;
        }

        address[] storage lps = poolLPs[poolId];
        uint256 lpCount = lps.length;

        // Calculate total weighted LP shares for proportional distribution
        uint256 totalWeightedLPShares = 0;
        uint8[] memory lpMultipliers = new uint8[](lpCount);

        for (uint256 i = 0; i < lpCount; i++) {
            address lp = lps[i];
            uint128 liquidity = lpLiquidity[poolId][lp];
            if (liquidity == 0) continue;

            // Calculate LP multiplier (1-5) for lottery rewards
            bytes32 lpSeed = keccak256(abi.encodePacked(epochSeed, lp, "LP_SWAP", i));
            uint8 multiplier = uint8((uint256(lpSeed) % MAX_LP_MULTIPLIER) + 1);
            lpMultipliers[i] = multiplier;

            // Get NFT boost
            NFTBoostTier nftTier = _getParticipantNFTBoostInternal(lp);
            uint16 nftBoost = _getNFTBoostMultiplierInternal(nftTier);

            // Calculate weighted share: liquidity * multiplier * volumeBonus * nftBoost
            uint256 weightedShare = (uint256(liquidity) * multiplier * volumeBonus * nftBoost)
                / (uint256(BPS_DENOMINATOR) * BPS_DENOMINATOR);
            totalWeightedLPShares += weightedShare;
        }

        if (totalWeightedLPShares == 0) return;

        // Distribute rewards proportionally
        for (uint256 i = 0; i < lpCount; i++) {
            address lp = lps[i];
            uint128 liquidity = lpLiquidity[poolId][lp];
            if (liquidity == 0 || lpMultipliers[i] == 0) continue;

            // Get NFT boost
            NFTBoostTier nftTier = _getParticipantNFTBoostInternal(lp);
            uint16 nftBoost = _getNFTBoostMultiplierInternal(nftTier);

            // Calculate this LP's weighted share
            uint256 weightedShare = (uint256(liquidity) * lpMultipliers[i] * volumeBonus * nftBoost)
                / (uint256(BPS_DENOMINATOR) * BPS_DENOMINATOR);

            // Calculate rewards
            uint128 reward0 = uint128((uint256(lpRewards.lpSwapRewards0) * weightedShare) / totalWeightedLPShares);
            uint128 reward1 = uint128((uint256(lpRewards.lpSwapRewards1) * weightedShare) / totalWeightedLPShares);

            if (reward0 > 0 || reward1 > 0) {
                // Add to LP's reward entry (create if doesn't exist)
                RewardEntry storage entry = rewardEntries[poolId][epochId][lp];

                // Register LP if not already in epoch
                if (!isParticipantRegistered[poolId][epochId][lp]) {
                    epochParticipants[poolId][epochId].push(lp);
                    isParticipantRegistered[poolId][epochId][lp] = true;
                    entry.epochId = epochId;
                    entry.isLP = true;
                    entry.multiplier = lpMultipliers[i];
                }

                // Add LP swap rewards to their entry
                entry.amount0 += reward0;
                entry.amount1 += reward1;
            }
        }
    }

    // ============ Jackpot Functions ============

    /// @inheritdoc ILotteryRewardsHook
    function getJackpotInfo(PoolId poolId) external view override returns (JackpotInfo memory) {
        return jackpotInfo[poolId];
    }

    /// @inheritdoc ILotteryRewardsHook
    function getWeeklyParticipation(PoolId poolId, uint64 weekNumber, address participant)
        external
        view
        override
        returns (uint256)
    {
        return weeklyParticipation[poolId][weekNumber][participant];
    }

    /// @inheritdoc ILotteryRewardsHook
    function drawJackpot(PoolId poolId) external override nonReentrant {
        JackpotInfo storage info = jackpotInfo[poolId];
        uint64 currentEpochId = poolConfigs[poolId].currentEpochId;
        uint64 currentWeek = _getWeekNumber(poolId, currentEpochId);

        // Can only draw if we're in a new week and haven't drawn the previous week
        uint64 weekToDraw = currentWeek - 1;
        if (weekToDraw == 0 || weekToDraw <= info.lastDrawnWeek) {
            revert EpochNotEnded(); // Reusing error - week not ready
        }

        // Make sure the week has at least 7 epochs completed
        uint64 weekEndEpochId = info.weekStartEpochId + (weekToDraw * EPOCHS_PER_WEEK) - 1;
        if (currentEpochId <= weekEndEpochId) {
            revert EpochNotEnded();
        }

        // Get weekly participation data
        WeeklyParticipation storage weekData = weeklyTotals[poolId][weekToDraw];
        address[] storage participants = weeklyParticipants[poolId][weekToDraw];

        if (participants.length == 0 || weekData.totalParticipation == 0) {
            // No participants - carry over jackpot to next week
            info.lastDrawnWeek = weekToDraw;
            return;
        }

        // Get jackpot amounts
        uint128 jackpot0 = info.jackpotRewards0;
        uint128 jackpot1 = info.jackpotRewards1;

        // Generate random winner using block hash
        bytes32 winnerSeed =
            keccak256(abi.encodePacked(blockhash(block.number - 1), PoolId.unwrap(poolId), weekToDraw, block.timestamp));

        // Weighted random selection based on participation
        uint256 winningTicket = uint256(winnerSeed) % weekData.totalParticipation;
        uint256 cumulativeTickets = 0;
        address winner;

        for (uint256 i = 0; i < participants.length; i++) {
            address participant = participants[i];
            uint256 tickets = weeklyParticipation[poolId][weekToDraw][participant];
            cumulativeTickets += tickets;

            if (cumulativeTickets > winningTicket) {
                winner = participant;
                break;
            }
        }

        // Transfer jackpot to winner
        PoolKey memory key = poolKeys[poolId];
        if (jackpot0 > 0) {
            _transferCurrency(key.currency0, winner, jackpot0);
            poolRewardsBalance[poolId][key.currency0] -= jackpot0;
        }
        if (jackpot1 > 0) {
            _transferCurrency(key.currency1, winner, jackpot1);
            poolRewardsBalance[poolId][key.currency1] -= jackpot1;
        }

        // Reset jackpot and update state
        info.jackpotRewards0 = 0;
        info.jackpotRewards1 = 0;
        info.lastDrawnWeek = weekToDraw;

        emit JackpotWon(poolId, weekToDraw, winner, jackpot0, jackpot1);
    }

    // ============ Volume Milestone Functions ============

    /// @inheritdoc ILotteryRewardsHook
    function getVolumeTier(PoolId poolId, uint64 epochId) external view override returns (VolumeTier) {
        return _calculateVolumeTier(epochVolume[poolId][epochId]);
    }

    /// @inheritdoc ILotteryRewardsHook
    function getVolumeMilestones() external pure override returns (uint256 bronze, uint256 silver, uint256 gold) {
        return (VOLUME_TIER_BRONZE, VOLUME_TIER_SILVER, VOLUME_TIER_GOLD);
    }

    /// @inheritdoc ILotteryRewardsHook
    function getVolumeTierBonus(VolumeTier tier) external pure override returns (uint16) {
        return _getVolumeTierBonusInternal(tier);
    }

    /// @notice Transfers currency to a recipient
    /// @param currency The currency to transfer
    /// @param recipient The recipient address
    /// @param amount The amount to transfer
    function _transferCurrency(Currency currency, address recipient, uint256 amount) internal {
        if (currency.isAddressZero()) {
            // Native ETH transfer
            (bool success,) = recipient.call{value: amount}("");
            if (!success) revert TransferFailed();
        } else {
            // ERC20 transfer
            IERC20(Currency.unwrap(currency)).safeTransfer(recipient, amount);
        }
    }

    // ============ NFT Booster Functions ============

    /// @inheritdoc ILotteryRewardsHook
    function configureNFTBoost(address nftContract, NFTBoostTier tier, bool enabled) external override onlyOwner {
        NFTBoostConfig storage config = nftBoostConfigs[nftContract];

        // Add to list if new contract
        if (config.nftContract == address(0)) {
            nftBoostContracts.push(nftContract);
        }

        config.nftContract = nftContract;
        config.tier = tier;
        config.enabled = enabled;

        emit NFTBoostConfigured(nftContract, tier, enabled);
    }

    /// @inheritdoc ILotteryRewardsHook
    function getNFTBoostConfig(address nftContract) external view override returns (NFTBoostConfig memory) {
        return nftBoostConfigs[nftContract];
    }

    /// @inheritdoc ILotteryRewardsHook
    function getNFTBoostContracts() external view override returns (address[] memory) {
        return nftBoostContracts;
    }

    /// @inheritdoc ILotteryRewardsHook
    function getNFTBoostMultiplier(NFTBoostTier tier) external pure override returns (uint16) {
        return _getNFTBoostMultiplierInternal(tier);
    }

    /// @inheritdoc ILotteryRewardsHook
    function getParticipantNFTBoost(address participant) external view override returns (NFTBoostTier) {
        return _getParticipantNFTBoostInternal(participant);
    }

    /// @notice Internal function to get NFT boost multiplier
    /// @param tier The NFT boost tier
    /// @return The boost multiplier in basis points
    function _getNFTBoostMultiplierInternal(NFTBoostTier tier) internal pure returns (uint16) {
        if (tier == NFTBoostTier.Legendary) return NFT_BOOST_LEGENDARY;
        if (tier == NFTBoostTier.Epic) return NFT_BOOST_EPIC;
        if (tier == NFTBoostTier.Rare) return NFT_BOOST_RARE;
        if (tier == NFTBoostTier.Common) return NFT_BOOST_COMMON;
        return NFT_BOOST_NONE;
    }

    /// @notice Internal function to get participant's best NFT boost tier
    /// @param participant The participant address
    /// @return bestTier The highest boost tier the participant qualifies for
    function _getParticipantNFTBoostInternal(address participant) internal view returns (NFTBoostTier bestTier) {
        bestTier = NFTBoostTier.None;

        for (uint256 i = 0; i < nftBoostContracts.length; i++) {
            address nftContract = nftBoostContracts[i];
            NFTBoostConfig storage config = nftBoostConfigs[nftContract];

            if (!config.enabled) continue;

            // Check if participant holds at least one NFT from this contract
            try IERC721(nftContract).balanceOf(participant) returns (uint256 balance) {
                if (balance > 0 && uint8(config.tier) > uint8(bestTier)) {
                    bestTier = config.tier;
                }
            } catch {
                // If balanceOf fails, skip this contract
                continue;
            }
        }
    }

    // ============ LP Position View Functions ============

    /// @inheritdoc ILotteryRewardsHook
    function getLPLiquidity(PoolId poolId, address lp) external view override returns (uint128) {
        return lpLiquidity[poolId][lp];
    }

    /// @inheritdoc ILotteryRewardsHook
    function getTotalLPLiquidity(PoolId poolId) external view override returns (uint256) {
        return totalLPLiquidity[poolId];
    }

    /// @inheritdoc ILotteryRewardsHook
    function getEpochLPSwapRewards(PoolId poolId, uint64 epochId)
        external
        view
        override
        returns (uint128 lpSwapRewards0, uint128 lpSwapRewards1, uint256 totalLiquidity)
    {
        EpochLPSwapRewards storage rewards = epochLPSwapRewards[poolId][epochId];
        return (rewards.lpSwapRewards0, rewards.lpSwapRewards1, rewards.totalLiquidity);
    }

    /// @notice Gets all LPs for a pool
    /// @param poolId The pool ID
    /// @return lps Array of LP addresses
    function getPoolLPs(PoolId poolId) external view returns (address[] memory) {
        return poolLPs[poolId];
    }

    /// @notice Allows contract to receive ETH
    receive() external payable {}
}
