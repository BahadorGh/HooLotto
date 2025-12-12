// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @title ILotteryRewardsHook
/// @notice Interface for the LotteryRewardsHook contract that implements a lottery-based rewards system
/// @dev This hook collects fees from liquidity operations and swaps, then distributes them with multipliers
interface ILotteryRewardsHook {
    // ============ Structs ============

    /// @notice Information about a participant's pending rewards
    /// @param amount0 The amount of currency0 rewards pending
    /// @param amount1 The amount of currency1 rewards pending
    /// @param multiplier The lottery multiplier (assigned during distribution, 0 before)
    /// @param epochId The epoch when these rewards were registered
    /// @param isLP Whether this participant is a liquidity provider (affects max multiplier)
    struct RewardEntry {
        uint128 amount0;
        uint128 amount1;
        uint8 multiplier;
        uint64 epochId;
        bool isLP;
    }

    /// @notice Epoch information for reward distribution
    /// @param startTime When this epoch started
    /// @param endTime When this epoch ends (startTime + 24 hours)
    /// @param endBlock The block number when epoch distribution becomes eligible (for delayed multiplier reveal)
    /// @param totalRewards0 Total currency0 collected for distribution
    /// @param totalRewards1 Total currency1 collected for distribution
    /// @param totalUnweightedShares0 The sum of all participant shares for currency0 (before multiplier)
    /// @param totalUnweightedShares1 The sum of all participant shares for currency1 (before multiplier)
    /// @param distributed Whether rewards have been distributed for this epoch
    struct Epoch {
        uint64 startTime;
        uint64 endTime;
        uint256 endBlock;
        uint128 totalRewards0;
        uint128 totalRewards1;
        uint256 totalUnweightedShares0;
        uint256 totalUnweightedShares1;
        bool distributed;
    }

    /// @notice Pool-specific configuration and state
    /// @param enabled Whether the hook is active for this pool
    /// @param currentEpochId The current epoch ID for this pool
    struct PoolConfig {
        bool enabled;
        uint64 currentEpochId;
    }

    /// @notice Jackpot information for weekly drawings
    /// @param jackpotRewards0 Accumulated currency0 for jackpot
    /// @param jackpotRewards1 Accumulated currency1 for jackpot
    /// @param weekStartEpochId The first epoch of the current jackpot week
    /// @param lastDrawnWeek The last week number that was drawn
    struct JackpotInfo {
        uint128 jackpotRewards0;
        uint128 jackpotRewards1;
        uint64 weekStartEpochId;
        uint64 lastDrawnWeek;
    }

    /// @notice Weekly participation tracking for jackpot eligibility
    /// @param totalParticipation Total weighted participation this week
    /// @param participantCount Number of unique participants
    struct WeeklyParticipation {
        uint256 totalParticipation;
        uint256 participantCount;
    }

    /// @notice Volume milestone tiers
    enum VolumeTier {
        None, // < $100K: no bonus
        Bronze, // >= $100K: 1.2x bonus
        Silver, // >= $500K: 1.5x bonus
        Gold // >= $1M: 2x bonus

    }

    /// @notice NFT Booster tiers
    enum NFTBoostTier {
        None, // No NFT boost: 1x
        Common, // Common NFT: 1.1x boost
        Rare, // Rare NFT: 1.25x boost
        Epic, // Epic NFT: 1.5x boost
        Legendary // Legendary NFT: 2x boost

    }

    /// @notice NFT Boost contract configuration
    /// @param nftContract The address of the NFT contract
    /// @param tier The boost tier this NFT provides
    /// @param enabled Whether this NFT boost is active
    struct NFTBoostConfig {
        address nftContract;
        NFTBoostTier tier;
        bool enabled;
    }

    /// @notice LP position information for tracking liquidity shares
    /// @param liquidity The current liquidity amount
    /// @param tickLower The lower tick of the position
    /// @param tickUpper The upper tick of the position
    /// @param salt The position salt for identification
    /// @param lastUpdateEpoch The epoch when this position was last updated
    struct LPPosition {
        uint128 liquidity;
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt;
        uint64 lastUpdateEpoch;
    }

    /// @notice LP swap rewards allocation per epoch
    /// @param lpSwapRewards0 Total currency0 from swaps allocated to LPs
    /// @param lpSwapRewards1 Total currency1 from swaps allocated to LPs
    /// @param totalLiquidity Total active liquidity in the epoch for LP rewards
    struct EpochLPSwapRewards {
        uint128 lpSwapRewards0;
        uint128 lpSwapRewards1;
        uint256 totalLiquidity;
    }

    // ============ Events ============

    /// @notice Emitted when a new epoch starts
    /// @param poolId The pool ID
    /// @param epochId The new epoch ID
    /// @param startTime The epoch start timestamp
    event EpochStarted(PoolId indexed poolId, uint64 indexed epochId, uint64 startTime);

    /// @notice Emitted when rewards are distributed for an epoch
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @param totalRewards0 Total currency0 distributed
    /// @param totalRewards1 Total currency1 distributed
    /// @param participantCount Number of participants who received rewards
    event EpochDistributed(
        PoolId indexed poolId,
        uint64 indexed epochId,
        uint128 totalRewards0,
        uint128 totalRewards1,
        uint256 participantCount
    );

    /// @notice Emitted when a participant is registered for rewards
    /// @param poolId The pool ID
    /// @param participant The participant address
    /// @param amount0 The base amount of currency0
    /// @param amount1 The base amount of currency1
    /// @param isLiquidityProvider Whether this was from providing liquidity (vs swap)
    event ParticipantRegistered(
        PoolId indexed poolId, address indexed participant, uint128 amount0, uint128 amount1, bool isLiquidityProvider
    );

    /// @notice Emitted when a participant claims their rewards
    /// @param poolId The pool ID
    /// @param participant The participant address
    /// @param amount0 The amount of currency0 claimed
    /// @param amount1 The amount of currency1 claimed
    event RewardsClaimed(PoolId indexed poolId, address indexed participant, uint128 amount0, uint128 amount1);

    /// @notice Emitted when a participant's multiplier is revealed during distribution
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @param participant The participant address
    /// @param multiplier The revealed lottery multiplier
    event MultiplierRevealed(
        PoolId indexed poolId, uint64 indexed epochId, address indexed participant, uint8 multiplier
    );

    /// @notice Emitted when the weekly jackpot is won
    /// @param poolId The pool ID
    /// @param weekNumber The week number
    /// @param winner The jackpot winner
    /// @param amount0 The currency0 amount won
    /// @param amount1 The currency1 amount won
    event JackpotWon(
        PoolId indexed poolId, uint64 indexed weekNumber, address indexed winner, uint128 amount0, uint128 amount1
    );

    /// @notice Emitted when a volume milestone is reached
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @param tier The volume tier achieved
    /// @param totalVolume The total volume for the epoch
    event VolumeMilestoneReached(PoolId indexed poolId, uint64 indexed epochId, VolumeTier tier, uint256 totalVolume);

    /// @notice Emitted when an NFT boost contract is added or updated
    /// @param nftContract The NFT contract address
    /// @param tier The boost tier
    /// @param enabled Whether the boost is enabled
    event NFTBoostConfigured(address indexed nftContract, NFTBoostTier tier, bool enabled);

    /// @notice Emitted when a participant receives an NFT boost
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @param participant The participant address
    /// @param tier The boost tier applied
    /// @param boostBps The boost in basis points
    event NFTBoostApplied(
        PoolId indexed poolId, uint64 indexed epochId, address indexed participant, NFTBoostTier tier, uint16 boostBps
    );

    /// @notice Emitted when the hook owner withdraws their fees
    /// @param currency The currency withdrawn
    /// @param amount The amount withdrawn
    /// @param recipient The recipient address
    event OwnerFeesWithdrawn(Currency indexed currency, uint256 amount, address indexed recipient);

    /// @notice Emitted when rewards are deposited into the pool
    /// @param poolId The pool ID
    /// @param depositor The address that deposited rewards
    /// @param amount0 The amount of currency0 deposited
    /// @param amount1 The amount of currency1 deposited
    event RewardsDeposited(PoolId indexed poolId, address indexed depositor, uint128 amount0, uint128 amount1);

    /// @notice Emitted when LP swap rewards are allocated during a swap
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @param lpRewardAmount The amount allocated to LP pool
    /// @param swapperRewardAmount The amount allocated to swapper
    event SwapRewardsSplit(
        PoolId indexed poolId, uint64 indexed epochId, uint128 lpRewardAmount, uint128 swapperRewardAmount
    );

    /// @notice Emitted when an LP's position is updated
    /// @param poolId The pool ID
    /// @param lp The LP address
    /// @param liquidity The new liquidity amount
    /// @param isIncrease Whether liquidity was added (true) or removed (false)
    event LPPositionUpdated(PoolId indexed poolId, address indexed lp, uint128 liquidity, bool isIncrease);

    // ============ Errors ============

    /// @notice Thrown when trying to interact with a pool that isn't enabled
    error PoolNotEnabled();

    /// @notice Thrown when trying to enable an already enabled pool
    error PoolAlreadyEnabled();

    /// @notice Thrown when trying to distribute rewards before epoch ends
    error EpochNotEnded();

    /// @notice Thrown when trying to distribute already distributed epoch
    error EpochAlreadyDistributed();

    /// @notice Thrown when there are no rewards to claim
    error NoRewardsToClaim();

    /// @notice Thrown when the epoch has not been distributed yet
    error EpochNotDistributed();

    /// @notice Thrown when transfer fails
    error TransferFailed();

    /// @notice Thrown when insufficient funds are provided for deposit
    error InsufficientFunds();

    // ============ View Functions ============

    /// @notice Returns the fee charged for the rewards pool (1.8% = 180 basis points)
    /// @return The rewards fee in basis points
    function REWARDS_FEE_BPS() external pure returns (uint16);

    /// @notice Returns the fee charged for the hook owner (0.2% = 20 basis points)
    /// @return The owner fee in basis points
    function OWNER_FEE_BPS() external pure returns (uint16);

    /// @notice Returns the epoch duration (24 hours)
    /// @return The epoch duration in seconds
    function EPOCH_DURATION() external pure returns (uint64);

    /// @notice Returns the maximum multiplier for liquidity providers
    /// @return The max LP multiplier (5)
    function MAX_LP_MULTIPLIER() external pure returns (uint8);

    /// @notice Returns the maximum multiplier for swappers
    /// @return The max swapper multiplier (3)
    function MAX_SWAP_MULTIPLIER() external pure returns (uint8);

    /// @notice Gets the current epoch ID for a pool
    /// @param poolId The pool ID
    /// @return The current epoch ID
    function getCurrentEpochId(PoolId poolId) external view returns (uint64);

    /// @notice Gets epoch information for a pool
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @return epoch The epoch struct
    function getEpoch(PoolId poolId, uint64 epochId) external view returns (Epoch memory epoch);

    /// @notice Gets a participant's reward entry for a specific epoch
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @param participant The participant address
    /// @return entry The reward entry struct
    function getRewardEntry(PoolId poolId, uint64 epochId, address participant)
        external
        view
        returns (RewardEntry memory entry);

    /// @notice Gets the claimable rewards for a participant across all completed epochs
    /// @param poolId The pool ID
    /// @param participant The participant address
    /// @return claimable0 The claimable currency0 amount
    /// @return claimable1 The claimable currency1 amount
    function getClaimableRewards(PoolId poolId, address participant)
        external
        view
        returns (uint128 claimable0, uint128 claimable1);

    /// @notice Gets the accumulated owner fees for a currency
    /// @param currency The currency
    /// @return The accumulated owner fees
    function getOwnerFees(Currency currency) external view returns (uint256);

    /// @notice Checks if a pool is enabled for the lottery system
    /// @param poolId The pool ID
    /// @return Whether the pool is enabled
    function isPoolEnabled(PoolId poolId) external view returns (bool);

    // ============ External Functions ============

    /// @notice Enables the lottery rewards system for a pool
    /// @dev Can only be called by the hook owner
    /// @param poolId The pool ID to enable
    function enablePool(PoolId poolId) external;

    /// @notice Disables the lottery rewards system for a pool
    /// @dev Can only be called by the hook owner
    /// @param poolId The pool ID to disable
    function disablePool(PoolId poolId) external;

    /// @notice Distributes rewards for a completed epoch
    /// @dev Can be called by anyone once the epoch has ended
    /// @param poolId The pool ID
    /// @param epochId The epoch ID to distribute
    function distributeEpochRewards(PoolId poolId, uint64 epochId) external;

    /// @notice Claims all available rewards for the caller
    /// @param poolId The pool ID
    /// @return claimed0 The amount of currency0 claimed
    /// @return claimed1 The amount of currency1 claimed
    function claimRewards(PoolId poolId) external returns (uint128 claimed0, uint128 claimed1);

    /// @notice Withdraws accumulated owner fees
    /// @dev Can only be called by the hook owner
    /// @param currency The currency to withdraw
    /// @param recipient The recipient address
    function withdrawOwnerFees(Currency currency, address recipient) external;

    /// @notice Deposits rewards into the pool's reward balance
    /// @dev For native ETH deposits, send the amount as msg.value
    /// @param poolId The pool ID to deposit rewards for
    /// @param amount0 The amount of currency0 to deposit
    /// @param amount1 The amount of currency1 to deposit
    function depositRewards(PoolId poolId, uint128 amount0, uint128 amount1) external payable;

    // ============ Jackpot Functions ============

    /// @notice Gets the current jackpot information for a pool
    /// @param poolId The pool ID
    /// @return info The jackpot info struct
    function getJackpotInfo(PoolId poolId) external view returns (JackpotInfo memory info);

    /// @notice Gets a participant's weekly participation for jackpot eligibility
    /// @param poolId The pool ID
    /// @param weekNumber The week number
    /// @param participant The participant address
    /// @return participation The participant's total weighted participation
    function getWeeklyParticipation(PoolId poolId, uint64 weekNumber, address participant)
        external
        view
        returns (uint256 participation);

    /// @notice Draws the weekly jackpot winner
    /// @dev Can be called by anyone once a week has completed (7 epochs)
    /// @param poolId The pool ID
    function drawJackpot(PoolId poolId) external;

    // ============ Volume Milestone Functions ============

    /// @notice Gets the current volume tier for an epoch
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @return tier The volume tier achieved
    function getVolumeTier(PoolId poolId, uint64 epochId) external view returns (VolumeTier tier);

    /// @notice Gets the volume milestone thresholds
    /// @return bronze The Bronze tier threshold
    /// @return silver The Silver tier threshold
    /// @return gold The Gold tier threshold
    function getVolumeMilestones() external pure returns (uint256 bronze, uint256 silver, uint256 gold);

    /// @notice Gets the bonus multiplier for a volume tier (in basis points, 10000 = 1x)
    /// @param tier The volume tier
    /// @return bonus The bonus multiplier in basis points
    function getVolumeTierBonus(VolumeTier tier) external pure returns (uint16 bonus);

    // ============ NFT Booster Functions ============

    /// @notice Configures an NFT contract for boosting rewards
    /// @dev Can only be called by the hook owner
    /// @param nftContract The NFT contract address
    /// @param tier The boost tier this NFT provides
    /// @param enabled Whether to enable or disable this boost
    function configureNFTBoost(address nftContract, NFTBoostTier tier, bool enabled) external;

    /// @notice Gets the NFT boost configuration for a contract
    /// @param nftContract The NFT contract address
    /// @return config The NFT boost configuration
    function getNFTBoostConfig(address nftContract) external view returns (NFTBoostConfig memory config);

    /// @notice Gets all configured NFT boost contracts
    /// @return contracts Array of configured NFT contract addresses
    function getNFTBoostContracts() external view returns (address[] memory contracts);

    /// @notice Gets the boost multiplier for an NFT tier (in basis points, 10000 = 1x)
    /// @param tier The NFT boost tier
    /// @return boost The boost multiplier in basis points
    function getNFTBoostMultiplier(NFTBoostTier tier) external pure returns (uint16 boost);

    /// @notice Gets the best NFT boost tier for a participant
    /// @param participant The participant address
    /// @return tier The highest boost tier the participant qualifies for
    function getParticipantNFTBoost(address participant) external view returns (NFTBoostTier tier);

    // ============ LP Position Functions ============

    /// @notice Gets an LP's current liquidity position for a pool
    /// @param poolId The pool ID
    /// @param lp The LP address
    /// @return liquidity The LP's current liquidity amount
    function getLPLiquidity(PoolId poolId, address lp) external view returns (uint128 liquidity);

    /// @notice Gets the total active LP liquidity for a pool in the current epoch
    /// @param poolId The pool ID
    /// @return totalLiquidity The total liquidity from all LPs
    function getTotalLPLiquidity(PoolId poolId) external view returns (uint256 totalLiquidity);

    /// @notice Gets the LP swap rewards info for an epoch
    /// @param poolId The pool ID
    /// @param epochId The epoch ID
    /// @return lpSwapRewards0 Currency0 rewards from swaps for LPs
    /// @return lpSwapRewards1 Currency1 rewards from swaps for LPs
    /// @return totalLiquidity Total liquidity snapshot for the epoch
    function getEpochLPSwapRewards(PoolId poolId, uint64 epochId)
        external
        view
        returns (uint128 lpSwapRewards0, uint128 lpSwapRewards1, uint256 totalLiquidity);

    /// @notice Gets the swap fee split percentage for LPs (in basis points)
    /// @return The percentage of swap fees that go to LPs (5000 = 50%)
    function LP_SWAP_FEE_SHARE_BPS() external pure returns (uint16);
}
