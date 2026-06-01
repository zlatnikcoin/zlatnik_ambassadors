// SPDX-License-Identifier: MIT
// contracts/contracts_src/AmbassadorRewards.sol
pragma solidity 0.8.31;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title AmbassadorRewards
 * @notice Manages the ZlatnikCoin ambassador program.
 *         Moderators register ambassadors, verify completed tasks, and
 *         award ZLT tokens from a funded reward pool.
 *
 * @dev Levels (0–4): SEEKER → TRIBUNE → REPRESENTATIVE → KEEPER → LEGEND
 *      Level-up is automatic after every verifyTask / setFollowerCount call
 *      whenever both the task-count and follower-count thresholds are met.
 *      Level-down is impossible.
 *
 *      Task types are registered dynamically via addTaskType().
 *      Four base types are pre-registered in the constructor:
 *        0 = POST, 1 = STREAM, 2 = OFFLINE, 3 = EDUCATION
 *
 *      Reward formula: taskTypes[taskType].baseReward * levelMultiplierBps[level] / 10000
 *
 *      Access control roles:
 *        DEFAULT_ADMIN_ROLE – grantRole / revokeRole (must be a multisig on Mainnet)
 *        OWNER_ROLE         – withdrawEmergencyFunds
 *        ADMIN_ROLE         – parameter setters, fundRewardPool, addTaskType, disableTaskType,
 *                             withdrawExcessFunds, setMaxDailyVerifications, setRequireProof
 *        MODERATOR_ROLE     – verifyTask, verifyTaskBatch, registerAmbassador,
 *                             setFollowerCount, deactivateAmbassador, reactivateAmbassador
 *        PAUSER_ROLE        – pause, unpause
 */
contract AmbassadorRewards is AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    // ─────────────────────────────────────────────────────────────
    // Roles
    // ─────────────────────────────────────────────────────────────

    bytes32 public constant OWNER_ROLE     = keccak256("OWNER_ROLE");
    bytes32 public constant ADMIN_ROLE     = keccak256("ADMIN_ROLE");
    bytes32 public constant MODERATOR_ROLE = keccak256("MODERATOR_ROLE");
    bytes32 public constant PAUSER_ROLE    = keccak256("PAUSER_ROLE");

    // ─────────────────────────────────────────────────────────────
    // Custom errors
    // ─────────────────────────────────────────────────────────────

    error AR__AlreadyRegistered(address user);
    error AR__NotRegistered(address user);
    error AR__AlreadyActive(address user);
    error AR__AlreadyInactive(address user);
    error AR__NotActive(address user);
    error AR__InvalidTaskType(uint8 taskType);
    error AR__TaskTypeAlreadyExists(uint8 taskType);
    error AR__TaskAlreadyVerified(address ambassador, bytes32 taskId);
    error AR__NoPendingRewards();
    error AR__InsufficientPool(uint256 required, uint256 available);
    error AR__CooldownNotElapsed(uint256 nextClaimAt, uint256 currentTime);
    error AR__ZeroAddress();
    error AR__ZeroAmount();
    error AR__ArrayLengthMismatch();
    error AR__InvalidLevel(uint8 level);
    error AR__NotPaused();
    error AR__BalanceTooLow(uint256 required, uint256 actual);
    error AR__InvalidParameter();
    error AR__InvalidTaskId();
    error AR__ProofAlreadySubmitted(address ambassador, bytes32 taskId);
    error AR__ProofRequired(address ambassador, bytes32 taskId);
    error AR__ProofNotFound(address ambassador, bytes32 taskId);
    error AR__EmptyProofUri();
    error AR__DailyLimitExceeded(address moderator, uint256 limit);

    // ─────────────────────────────────────────────────────────────
    // Types
    // ─────────────────────────────────────────────────────────────

    /// @notice Five-tier ambassador level system.
    /// @dev Enum indices: 0=SEEKER, 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND.
    ///      All parameter mappings (levelMultiplierBps, levelThreshold, etc.) use these 0-based indices.
    enum Level { SEEKER, TRIBUNE, REPRESENTATIVE, KEEPER, LEGEND }

    /// @notice Base task type IDs registered in the constructor.
    uint8 public constant TASK_POST      = 0;
    uint8 public constant TASK_STREAM    = 1;
    uint8 public constant TASK_OFFLINE   = 2;
    uint8 public constant TASK_EDUCATION = 3;

    /// @notice Per-ambassador state.
    /// @dev tasksCompletedByType lives in a separate top-level mapping (see below)
    ///      to allow extensible task type IDs without fixed-size array limitations.
    struct Ambassador {
        Level   level;
        bool    isActive;
        uint256 tasksCompleted;
        uint256 followerCount;
        uint256 lastMonthlyClaim;
        uint256 pendingRewards;
        uint256 totalEarned;
        uint256 registeredAt;
    }

    /// @notice Task type definition.
    struct TaskType {
        bool    enabled;
        uint256 baseReward; // ZLT (18 decimals)
        string  name;       // human-readable label, e.g. "POST"
    }

    // ─────────────────────────────────────────────────────────────
    // Parameter bounds — hard safety limits enforced in all setters
    // ─────────────────────────────────────────────────────────────

    uint256 public constant MAX_BASE_REWARD    = 10_000 * 1e18; // 10,000 ZLT per task
    uint256 public constant MAX_MULTIPLIER_BPS =        100_000; // ×10.0 maximum
    uint256 public constant MAX_MONTHLY_REWARD =  5_000 * 1e18; // 5,000 ZLT per month

    // ─────────────────────────────────────────────────────────────
    // State
    // ─────────────────────────────────────────────────────────────

    /// @notice ZLT token used for all reward payments.
    IERC20 public immutable zltToken;

    /// @notice Ambassador records, keyed by wallet address.
    mapping(address => Ambassador) public ambassadors;

    /// @notice Prevents duplicate task submissions per ambassador.
    mapping(address => mapping(bytes32 => bool)) public taskVerified;

    /// @notice Per-ambassador, per-task-type completed task counter.
    mapping(address => mapping(uint8 => uint256)) public tasksCompletedByType;

    /// @notice Records whether an ambassador has submitted proof for a given taskId.
    mapping(address => mapping(bytes32 => bool)) public proofSubmitted;

    /// @notice Task type registry. Keyed by task type ID.
    mapping(uint8 => TaskType) public taskTypes;

    /// @notice Total number of task types ever registered (informational; never decremented).
    uint256 public taskTypeCount;

    // Level configuration
    /// @notice Level index → reward multiplier in basis points (10000 = ×1.0).
    /// @dev 0=SEEKER, 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND
    mapping(uint8 => uint256) public levelMultiplierBps;

    /// @notice Level index → minimum cumulative tasks required to reach that level.
    /// @dev Populated for levels 1–4. Level 0 (SEEKER) has no threshold.
    mapping(uint8 => uint256) public levelThreshold;

    /// @notice Level index → minimum follower count required to reach that level.
    mapping(uint8 => uint256) public followerThreshold;

    /// @notice Level index → monthly retention reward in ZLT (18 decimals).
    /// @dev 0=SEEKER, 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND
    mapping(uint8 => uint256) public monthlyReward;

    /// @notice Total ZLT in the reward pool.
    uint256 public rewardPool;

    /// @notice Sum of all outstanding pendingRewards across all ambassadors.
    /// @dev Invariant (under normal operation): rewardPool >= totalPendingRewards.
    ///      Emergency withdrawal may temporarily violate this; claimRewards() has a
    ///      defensive pool-balance check for that case.
    uint256 public totalPendingRewards;

    /// @notice Per-moderator per-day task verification count. Day = block.timestamp / 1 days.
    mapping(address => mapping(uint256 => uint256)) public moderatorDailyVerifications;

    /// @notice Maximum tasks a single moderator may verify in one UTC day. 0 = unlimited.
    uint256 public maxDailyVerificationsPerModerator;

    /// @notice When true, verifyTask requires the ambassador to have submitted proof first.
    bool public requireProofForVerification;

    // ─────────────────────────────────────────────────────────────
    // Events
    // ─────────────────────────────────────────────────────────────

    event AmbassadorRegistered(address indexed user, uint256 timestamp);
    event AmbassadorDeactivated(address indexed user, uint256 timestamp);
    event AmbassadorReactivated(address indexed user, uint256 timestamp);
    event LevelUpgraded(address indexed user, uint8 oldLevel, uint8 newLevel, uint256 timestamp);
    /// @dev verifiedBy records which moderator submitted the verification — critical for audit trails.
    event TaskVerified(address indexed ambassador, bytes32 indexed taskId, uint8 taskType, uint256 reward, address indexed verifiedBy, uint256 timestamp);
    event RewardsClaimed(address indexed user, uint256 amount, uint256 timestamp);
    event MonthlyRewardClaimed(address indexed user, uint8 level, uint256 amount, uint256 timestamp);
    /// @dev funder and newTotal included for full pool accounting.
    event RewardPoolFunded(address indexed funder, uint256 amount, uint256 newTotal, uint256 timestamp);
    event ExcessFundsWithdrawn(address indexed caller, address indexed to, uint256 amount, uint256 timestamp);
    /// @dev caller included to distinguish which key initiated the emergency withdrawal.
    event EmergencyWithdraw(address indexed caller, address indexed to, uint256 amount, uint256 timestamp);
    event TaskTypeAdded(uint8 indexed taskTypeId, uint256 baseReward, string name, uint256 timestamp);
    event TaskTypeDisabled(uint8 indexed taskTypeId, uint256 timestamp);
    event BaseRewardUpdated(uint8 indexed taskType, uint256 oldAmount, uint256 newAmount);
    event LevelMultiplierUpdated(uint8 indexed level, uint256 oldBps, uint256 newBps);
    event LevelThresholdUpdated(uint8 indexed level, uint256 oldThreshold, uint256 newThreshold);
    event FollowerThresholdUpdated(uint8 indexed level, uint256 oldMin, uint256 newMin);
    event FollowerCountUpdated(address indexed user, uint256 oldCount, uint256 newCount);
    event MonthlyRewardUpdated(uint8 indexed level, uint256 oldAmount, uint256 newAmount);
    event MaxDailyVerificationsUpdated(uint256 oldLimit, uint256 newLimit);
    event RequireProofUpdated(bool requireProof);
    /// @dev proofUri is stored in the event log only — never in contract storage.
    event TaskProofSubmitted(address indexed ambassador, bytes32 indexed taskId, uint8 taskType, bytes32 contentHash, string proofUri, uint256 timestamp);
    /// @dev Emitted by moderator when proof is rejected, clearing the flag for resubmission.
    event TaskProofRejected(address indexed ambassador, bytes32 indexed taskId, address indexed rejectedBy, uint256 timestamp);
    /// @dev Signals that emergency withdrawal reduced totalPendingRewards below the sum of
    ///      individual pendingRewards — some claimRewards() calls will fail until pool is refunded.
    event PendingRewardsCapped(uint256 shortfall, uint256 newCap, uint256 timestamp);

    // ─────────────────────────────────────────────────────────────
    // Constructor
    // ─────────────────────────────────────────────────────────────

    /**
     * @param _zltToken     Address of the ZLT ERC-20 token.
     * @param _initialAdmin Address that receives all roles initially.
     *                      MUST be a multisig (e.g. Gnosis Safe 2-of-3) on Mainnet.
     */
    constructor(address _zltToken, address _initialAdmin) {
        if (_zltToken    == address(0)) revert AR__ZeroAddress();
        if (_initialAdmin == address(0)) revert AR__ZeroAddress();

        zltToken = IERC20(_zltToken);

        // ── Access control setup ────────────────────────────────────
        _grantRole(DEFAULT_ADMIN_ROLE, _initialAdmin);
        _grantRole(OWNER_ROLE,          _initialAdmin);
        _grantRole(ADMIN_ROLE,          _initialAdmin);
        _grantRole(PAUSER_ROLE,         _initialAdmin);
        // MODERATOR_ROLE is granted per-moderator via grantRole after deployment.

        _setRoleAdmin(OWNER_ROLE,     DEFAULT_ADMIN_ROLE);
        _setRoleAdmin(ADMIN_ROLE,     DEFAULT_ADMIN_ROLE);
        _setRoleAdmin(MODERATOR_ROLE, DEFAULT_ADMIN_ROLE);
        _setRoleAdmin(PAUSER_ROLE,    DEFAULT_ADMIN_ROLE);

        // ── Task type registry — 4 base types ──────────────────────
        // Direct assignment bypasses addTaskType() to avoid events in constructor.
        taskTypes[TASK_POST]      = TaskType({ enabled: true, baseReward: 100 * 1e18, name: "POST"      });
        taskTypes[TASK_STREAM]    = TaskType({ enabled: true, baseReward: 200 * 1e18, name: "STREAM"    });
        taskTypes[TASK_OFFLINE]   = TaskType({ enabled: true, baseReward: 500 * 1e18, name: "OFFLINE"   });
        taskTypes[TASK_EDUCATION] = TaskType({ enabled: true, baseReward: 150 * 1e18, name: "EDUCATION" });
        taskTypeCount = 4;

        // ── Level multipliers (BPS) ─────────────────────────────────
        // Index: 0=SEEKER, 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND
        levelMultiplierBps[0] = 10_000; // SEEKER         ×1.0
        levelMultiplierBps[1] = 15_000; // TRIBUNE        ×1.5
        levelMultiplierBps[2] = 20_000; // REPRESENTATIVE ×2.0
        levelMultiplierBps[3] = 30_000; // KEEPER         ×3.0
        levelMultiplierBps[4] = 50_000; // LEGEND         ×5.0

        // ── Task-count thresholds ───────────────────────────────────
        // Level 0 (SEEKER) is the entry level — no threshold needed.
        levelThreshold[1] =   5; // → TRIBUNE
        levelThreshold[2] =  20; // → REPRESENTATIVE
        levelThreshold[3] =  50; // → KEEPER
        levelThreshold[4] = 100; // → LEGEND

        // ── Follower thresholds ─────────────────────────────────────
        followerThreshold[3] =  1_000; // KEEPER minimum
        followerThreshold[4] = 10_000; // LEGEND minimum

        // ── Monthly retention rewards ───────────────────────────────
        monthlyReward[0] =    50 * 1e18; // SEEKER
        monthlyReward[1] =   100 * 1e18; // TRIBUNE
        monthlyReward[2] =   200 * 1e18; // REPRESENTATIVE
        monthlyReward[3] =   500 * 1e18; // KEEPER
        monthlyReward[4] = 1_000 * 1e18; // LEGEND

        // ── Moderator daily verification cap ───────────────────────
        maxDailyVerificationsPerModerator = 50;
    }

    // ─────────────────────────────────────────────────────────────
    // User functions
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Transfers all pending rewards to the caller.
     * @dev    Follows Checks-Effects-Interactions. nonReentrant + whenNotPaused.
     *         Deactivated ambassadors retain access to already-earned pending rewards.
     *         Defensive rewardPool check guards against post-emergency-withdrawal edge cases.
     */
    function claimRewards() external nonReentrant whenNotPaused {
        Ambassador storage amb = ambassadors[msg.sender];
        uint256 pending = amb.pendingRewards;

        if (pending == 0)         revert AR__NoPendingRewards();
        if (rewardPool < pending) revert AR__InsufficientPool(pending, rewardPool);

        // Effects
        amb.pendingRewards = 0;
        // Safe subtraction: under normal operation totalPendingRewards >= pending (invariant).
        // After emergency withdrawal totalPendingRewards may be capped below the sum of all
        // individual pendingRewards, so we guard against underflow here.
        totalPendingRewards = totalPendingRewards >= pending ? totalPendingRewards - pending : 0;
        rewardPool         -= pending;

        // Interaction
        zltToken.safeTransfer(msg.sender, pending);

        emit RewardsClaimed(msg.sender, pending, block.timestamp);
    }

    /**
     * @notice Credits the caller's monthly retention reward to pendingRewards.
     * @dev    Cooldown: 30 days since last claim. First-ever claim skips the cooldown
     *         (lastMonthlyClaim == 0). Pool sufficiency is checked at accrual time.
     *         The task that promotes an ambassador to a new level is rewarded at the
     *         pre-promotion multiplier; subsequent tasks use the new level multiplier.
     *         This matches spec §8 step order: reward → count → level-check.
     */
    function claimMonthlyReward() external nonReentrant whenNotPaused {
        Ambassador storage amb = ambassadors[msg.sender];

        if (amb.registeredAt == 0) revert AR__NotRegistered(msg.sender);
        if (!amb.isActive)         revert AR__NotActive(msg.sender);

        uint256 lastClaim = amb.lastMonthlyClaim;
        if (lastClaim != 0 && block.timestamp < lastClaim + 30 days) {
            revert AR__CooldownNotElapsed(lastClaim + 30 days, block.timestamp);
        }

        uint8   level  = uint8(amb.level);
        uint256 amount = monthlyReward[level];
        if (amount == 0) revert AR__ZeroAmount();

        if (rewardPool < totalPendingRewards + amount)
            revert AR__InsufficientPool(totalPendingRewards + amount, rewardPool);

        // Effects
        totalPendingRewards  += amount;
        amb.pendingRewards   += amount;
        amb.totalEarned      += amount;
        amb.lastMonthlyClaim  = block.timestamp;

        emit MonthlyRewardClaimed(msg.sender, level, amount, block.timestamp);
    }

    /**
     * @notice Submits off-chain proof (URL or IPFS CID) for a pending task.
     * @dev    Proof is recorded as an event only — no on-chain string storage.
     *         The keccak256 content hash is emitted for integrity verification.
     *         If requireProofForVerification is true, this must be called before a
     *         moderator can call verifyTask for the same taskId.
     *         Re-submission of proof for the same taskId is blocked.
     * @param  taskId    Unique task identifier (must be non-zero; same ID passed to verifyTask).
     * @param  taskType  Task category (must be an enabled task type ID).
     * @param  proofUri  URL or IPFS CID pointing to the proof content.
     */
    function submitTaskProof(
        bytes32         taskId,
        uint8           taskType,
        string calldata proofUri
    ) external whenNotPaused {
        if (taskId == bytes32(0))             revert AR__InvalidTaskId();
        if (bytes(proofUri).length == 0)      revert AR__EmptyProofUri();
        if (!taskTypes[taskType].enabled)     revert AR__InvalidTaskType(taskType);

        Ambassador storage amb = ambassadors[msg.sender];
        if (amb.registeredAt == 0)            revert AR__NotRegistered(msg.sender);
        if (!amb.isActive)                    revert AR__NotActive(msg.sender);
        if (taskVerified[msg.sender][taskId]) revert AR__TaskAlreadyVerified(msg.sender, taskId);
        if (proofSubmitted[msg.sender][taskId])
            revert AR__ProofAlreadySubmitted(msg.sender, taskId);

        proofSubmitted[msg.sender][taskId] = true;

        emit TaskProofSubmitted(
            msg.sender,
            taskId,
            taskType,
            keccak256(bytes(proofUri)),
            proofUri,
            block.timestamp
        );
    }

    /**
     * @notice Returns the full state record for an ambassador.
     * @dev    Per-type task counts are available via the public mapping
     *         `tasksCompletedByType(user, taskType)` or `getTaskCounts()`.
     * @param  user Wallet address to query.
     */
    function getAmbassadorInfo(address user)
        external
        view
        returns (
            Level   level,
            bool    isActive,
            uint256 tasksCompleted,
            uint256 followerCount,
            uint256 lastMonthlyClaim,
            uint256 pendingRewards,
            uint256 totalEarned,
            uint256 registeredAt
        )
    {
        Ambassador storage amb = ambassadors[user];
        return (
            amb.level,
            amb.isActive,
            amb.tasksCompleted,
            amb.followerCount,
            amb.lastMonthlyClaim,
            amb.pendingRewards,
            amb.totalEarned,
            amb.registeredAt
        );
    }

    /**
     * @notice Returns task counts for an ambassador across a set of task type IDs.
     * @param  user        Wallet address to query.
     * @param  taskTypeIds Array of task type IDs to include.
     * @return counts      Counts aligned with taskTypeIds.
     */
    function getTaskCounts(address user, uint8[] calldata taskTypeIds)
        external
        view
        returns (uint256[] memory counts)
    {
        counts = new uint256[](taskTypeIds.length);
        for (uint256 i = 0; i < taskTypeIds.length; ) {
            counts[i] = tasksCompletedByType[user][taskTypeIds[i]];
            unchecked { ++i; }
        }
    }

    /**
     * @notice Returns reward pool solvency status.
     * @return pool        Total ZLT in the reward pool.
     * @return outstanding Sum of all ambassadors' pending rewards (totalPendingRewards).
     * @return available   Pool funds not yet committed to any ambassador.
     * @return isSolvent   True when pool >= outstanding.
     */
    function getPoolStatus()
        external
        view
        returns (
            uint256 pool,
            uint256 outstanding,
            uint256 available,
            bool    isSolvent
        )
    {
        pool        = rewardPool;
        outstanding = totalPendingRewards;
        available   = rewardPool >= totalPendingRewards ? rewardPool - totalPendingRewards : 0;
        isSolvent   = rewardPool >= totalPendingRewards;
    }

    // ─────────────────────────────────────────────────────────────
    // Moderator functions — MODERATOR_ROLE
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Registers a new ambassador at SEEKER level (isActive = true).
     * @param  user Wallet address of the ambassador.
     */
    function registerAmbassador(address user) external onlyRole(MODERATOR_ROLE) whenNotPaused {
        if (user == address(0))               revert AR__ZeroAddress();
        if (ambassadors[user].registeredAt != 0) revert AR__AlreadyRegistered(user);

        ambassadors[user].level        = Level.SEEKER;
        ambassadors[user].isActive     = true;
        ambassadors[user].registeredAt = block.timestamp;

        emit AmbassadorRegistered(user, block.timestamp);
    }

    /**
     * @notice Deactivates an ambassador. Pending rewards are preserved and remain claimable.
     * @param  user Wallet address to deactivate.
     */
    function deactivateAmbassador(address user) external onlyRole(MODERATOR_ROLE) {
        Ambassador storage amb = ambassadors[user];
        if (amb.registeredAt == 0) revert AR__NotRegistered(user);
        if (!amb.isActive)         revert AR__AlreadyInactive(user);

        amb.isActive = false;
        emit AmbassadorDeactivated(user, block.timestamp);
    }

    /**
     * @notice Re-activates a previously deactivated ambassador.
     * @param  user Wallet address to reactivate.
     */
    function reactivateAmbassador(address user) external onlyRole(MODERATOR_ROLE) {
        Ambassador storage amb = ambassadors[user];
        if (amb.registeredAt == 0) revert AR__NotRegistered(user);
        if (amb.isActive)          revert AR__AlreadyActive(user);

        amb.isActive = true;
        emit AmbassadorReactivated(user, block.timestamp);
    }

    /**
     * @notice Records a verified task and credits the calculated reward to the ambassador.
     * @dev    Reward = taskTypes[taskType].baseReward * levelMultiplierBps[level] / 10000.
     *         Reward is calculated at the ambassador's current (pre-promotion) level;
     *         _tryLevelUp runs after the reward is credited.
     *         Subject to per-moderator daily verification cap.
     *         If requireProofForVerification is true, the ambassador must have called
     *         submitTaskProof for this taskId before this call.
     *         NOTE: a single call to this function may emit multiple LevelUpgraded events
     *         if the ambassador skips levels (e.g. SEEKER → LEGEND in one task). Indexers
     *         and frontends must handle multiple LevelUpgraded events per transaction per user.
     * @param  ambassador_ Wallet address of the ambassador.
     * @param  taskId      Unique task identifier (non-zero; must not already be verified).
     * @param  taskType    Task category ID (must be an enabled task type).
     */
    function verifyTask(
        address ambassador_,
        bytes32 taskId,
        uint8   taskType
    ) external onlyRole(MODERATOR_ROLE) whenNotPaused {
        if (taskId == bytes32(0))         revert AR__InvalidTaskId();
        if (!taskTypes[taskType].enabled) revert AR__InvalidTaskType(taskType);

        _checkAndIncrementDailyLimit(msg.sender);

        Ambassador storage amb = ambassadors[ambassador_];
        if (amb.registeredAt == 0)             revert AR__NotRegistered(ambassador_);
        if (!amb.isActive)                     revert AR__NotActive(ambassador_);
        if (taskVerified[ambassador_][taskId]) revert AR__TaskAlreadyVerified(ambassador_, taskId);
        if (requireProofForVerification && !proofSubmitted[ambassador_][taskId])
            revert AR__ProofRequired(ambassador_, taskId);

        uint256 reward = taskTypes[taskType].baseReward
            * levelMultiplierBps[uint8(amb.level)] / 10_000;

        if (rewardPool < totalPendingRewards + reward)
            revert AR__InsufficientPool(totalPendingRewards + reward, rewardPool);

        // Effects
        taskVerified[ambassador_][taskId]           = true;
        totalPendingRewards                        += reward;
        amb.pendingRewards                         += reward;
        amb.totalEarned                            += reward;
        amb.tasksCompleted                         += 1;
        tasksCompletedByType[ambassador_][taskType] += 1;

        emit TaskVerified(ambassador_, taskId, taskType, reward, msg.sender, block.timestamp);

        _tryLevelUp(ambassador_);
    }

    /**
     * @notice Batch version of `verifyTask`. All three arrays must have equal length.
     * @dev    The moderator's daily capacity for the full batch is reserved atomically
     *         before any per-task processing begins. Per-task checks (taskId, taskType,
     *         ambassador state, pool solvency) are validated within the loop alongside
     *         state mutations. The full transaction reverts atomically on any per-task
     *         failure — no partial batch state can persist.
     * @param  ambassadors_ Array of ambassador wallet addresses.
     * @param  taskIds      Array of task identifiers (all non-zero).
     * @param  taskTypes_   Array of task category IDs (all must be enabled).
     */
    function verifyTaskBatch(
        address[] calldata ambassadors_,
        bytes32[] calldata taskIds,
        uint8[]   calldata taskTypes_
    ) external onlyRole(MODERATOR_ROLE) whenNotPaused {
        uint256 len = ambassadors_.length;
        if (len == 0) revert AR__InvalidParameter();
        if (len != taskIds.length || len != taskTypes_.length) revert AR__ArrayLengthMismatch();

        _checkAndIncrementDailyLimitBatch(msg.sender, len);

        for (uint256 i = 0; i < len; ) {
            bytes32 taskId   = taskIds[i];
            uint8   taskType = taskTypes_[i];

            if (taskId == bytes32(0))         revert AR__InvalidTaskId();
            if (!taskTypes[taskType].enabled) revert AR__InvalidTaskType(taskType);

            address            amb_  = ambassadors_[i];
            Ambassador storage amb   = ambassadors[amb_];

            if (amb.registeredAt == 0)       revert AR__NotRegistered(amb_);
            if (!amb.isActive)               revert AR__NotActive(amb_);
            if (taskVerified[amb_][taskId])  revert AR__TaskAlreadyVerified(amb_, taskId);
            if (requireProofForVerification && !proofSubmitted[amb_][taskId])
                revert AR__ProofRequired(amb_, taskId);

            uint256 reward = taskTypes[taskType].baseReward
                * levelMultiplierBps[uint8(amb.level)] / 10_000;

            if (rewardPool < totalPendingRewards + reward)
                revert AR__InsufficientPool(totalPendingRewards + reward, rewardPool);

            // Effects
            taskVerified[amb_][taskId]          = true;
            totalPendingRewards                += reward;
            amb.pendingRewards                 += reward;
            amb.totalEarned                    += reward;
            amb.tasksCompleted                 += 1;
            tasksCompletedByType[amb_][taskType] += 1;

            emit TaskVerified(amb_, taskId, taskType, reward, msg.sender, block.timestamp);

            _tryLevelUp(amb_);

            unchecked { ++i; }
        }
    }

    /**
     * @notice Updates an ambassador's recorded social-media follower count and triggers
     *         an automatic level-up check.
     * @dev    Ambassador must be active. Level-up is not performed for inactive ambassadors
     *         to prevent silent promotion while participation is suspended.
     * @param  user  Wallet address of the ambassador.
     * @param  count New follower count (off-chain verified by the moderator).
     */
    function setFollowerCount(address user, uint256 count) external onlyRole(MODERATOR_ROLE) {
        Ambassador storage amb = ambassadors[user];
        if (amb.registeredAt == 0) revert AR__NotRegistered(user);
        if (!amb.isActive)         revert AR__NotActive(user);

        uint256 old = amb.followerCount;
        amb.followerCount = count;

        emit FollowerCountUpdated(user, old, count);

        _tryLevelUp(user);
    }

    /**
     * @notice Rejects a previously submitted proof, clearing the flag so the ambassador
     *         can resubmit corrected evidence for the same taskId.
     * @dev    Only valid before the task is verified. Once taskVerified[amb][taskId] is true
     *         there is no need to reject — the task is already done.
     * @param  ambassador_ Wallet address of the ambassador whose proof is rejected.
     * @param  taskId      Task identifier whose proof should be cleared.
     */
    function rejectProof(address ambassador_, bytes32 taskId)
        external
        onlyRole(MODERATOR_ROLE)
    {
        if (taskId == bytes32(0))                   revert AR__InvalidTaskId();
        if (!proofSubmitted[ambassador_][taskId])
            revert AR__ProofNotFound(ambassador_, taskId);
        if (taskVerified[ambassador_][taskId])      revert AR__TaskAlreadyVerified(ambassador_, taskId);

        proofSubmitted[ambassador_][taskId] = false;
        emit TaskProofRejected(ambassador_, taskId, msg.sender, block.timestamp);
    }

    // ─────────────────────────────────────────────────────────────
    // Admin functions — ADMIN_ROLE
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Registers a new task type in the registry.
     * @dev    Use sequential IDs starting from 4 for custom types (0–3 are reserved).
     *         Disabled types cannot be re-enabled; add a new ID instead.
     * @param  typeId  Unique task type ID. Must not already be enabled.
     * @param  reward  Base reward in ZLT (18 decimals). Must be > 0 and ≤ MAX_BASE_REWARD.
     * @param  name    Human-readable label (e.g. "PODCAST"). Must be non-empty.
     */
    function addTaskType(uint8 typeId, uint256 reward, string calldata name)
        external
        onlyRole(ADMIN_ROLE)
    {
        if (taskTypes[typeId].enabled || bytes(taskTypes[typeId].name).length != 0)
            revert AR__TaskTypeAlreadyExists(typeId);
        if (reward == 0 || reward > MAX_BASE_REWARD) revert AR__InvalidParameter();
        if (bytes(name).length == 0)                 revert AR__InvalidParameter();

        taskTypes[typeId] = TaskType({ enabled: true, baseReward: reward, name: name });
        unchecked { taskTypeCount++; }

        emit TaskTypeAdded(typeId, reward, name, block.timestamp);
    }

    /**
     * @notice Disables a task type so it no longer accepts new verifications.
     * @dev    Historical task counts and credited rewards are fully preserved.
     *         Disabled types cannot be re-enabled; add a new type ID instead.
     * @param  typeId Task type ID to disable (must currently be enabled).
     */
    function disableTaskType(uint8 typeId) external onlyRole(ADMIN_ROLE) {
        if (!taskTypes[typeId].enabled) revert AR__InvalidTaskType(typeId);

        taskTypes[typeId].enabled = false;
        emit TaskTypeDisabled(typeId, block.timestamp);
    }

    /**
     * @notice Updates the base reward for an existing task type.
     * @dev    Already-credited rewards are not retroactively adjusted.
     * @param  taskType Task type ID (must be enabled).
     * @param  amount   New base reward in ZLT (18 decimals). Must be > 0 and ≤ MAX_BASE_REWARD.
     */
    function setBaseReward(uint8 taskType, uint256 amount) external onlyRole(ADMIN_ROLE) {
        if (!taskTypes[taskType].enabled)             revert AR__InvalidTaskType(taskType);
        if (amount == 0 || amount > MAX_BASE_REWARD)  revert AR__InvalidParameter();

        uint256 old = taskTypes[taskType].baseReward;
        taskTypes[taskType].baseReward = amount;
        emit BaseRewardUpdated(taskType, old, amount);
    }

    /**
     * @notice Updates the reward multiplier for a level.
     * @param  level Level index: 0=SEEKER, 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND
     * @param  bps   Multiplier in basis points. 10000 = ×1.0. Must be > 0 and ≤ MAX_MULTIPLIER_BPS.
     */
    function setLevelMultiplier(uint8 level, uint256 bps) external onlyRole(ADMIN_ROLE) {
        if (level > 4)                              revert AR__InvalidLevel(level);
        if (bps == 0 || bps > MAX_MULTIPLIER_BPS)  revert AR__InvalidParameter();

        uint256 old = levelMultiplierBps[level];
        levelMultiplierBps[level] = bps;
        emit LevelMultiplierUpdated(level, old, bps);
    }

    /**
     * @notice Updates the task-count threshold required to reach a given level.
     * @dev    Enforces non-zero and strict monotonic ordering: threshold[n] > threshold[n-1]
     *         and threshold[n] < threshold[n+1] (when the adjacent thresholds are set).
     *         Prevents instant mass-promotion via a zero threshold.
     * @param  level     Target level index: 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND
     * @param  threshold Minimum cumulative tasks to reach this level. Must be > 0.
     */
    function setLevelThreshold(uint8 level, uint256 threshold) external onlyRole(ADMIN_ROLE) {
        if (level < 1 || level > 4) revert AR__InvalidLevel(level);
        if (threshold == 0)          revert AR__InvalidParameter();

        // Enforce strictly increasing thresholds across adjacent levels.
        if (level > 1 && threshold <= levelThreshold[level - 1])
            revert AR__InvalidParameter();
        if (level < 4 && levelThreshold[level + 1] != 0 && threshold >= levelThreshold[level + 1])
            revert AR__InvalidParameter();

        uint256 old = levelThreshold[level];
        levelThreshold[level] = threshold;
        emit LevelThresholdUpdated(level, old, threshold);
    }

    /**
     * @notice Updates the minimum follower count required to reach a given level.
     * @param  level        Level index: 0=SEEKER, 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND
     * @param  minFollowers Minimum social-media follower count for promotion.
     */
    function setFollowerThreshold(uint8 level, uint256 minFollowers)
        external
        onlyRole(ADMIN_ROLE)
    {
        if (level > 4) revert AR__InvalidLevel(level);
        // Prevents zeroing a live follower threshold to block accidental mass-promotions.
        // NOTE: Once a threshold is set to a non-zero value it cannot be returned to zero.
        // If removal is required, deploy a new contract or coordinate a governance upgrade.
        if (followerThreshold[level] != 0 && minFollowers == 0) revert AR__InvalidParameter();

        uint256 old = followerThreshold[level];
        followerThreshold[level] = minFollowers;
        emit FollowerThresholdUpdated(level, old, minFollowers);
    }

    /**
     * @notice Updates the monthly retention reward for a level.
     * @dev    Setting amount to 0 effectively disables monthly rewards for that level;
     *         claimMonthlyReward() will revert with AR__ZeroAmount when invoked.
     * @param  level  Level index: 0=SEEKER, 1=TRIBUNE, 2=REPRESENTATIVE, 3=KEEPER, 4=LEGEND
     * @param  amount New monthly reward in ZLT (18 decimals). Must be ≤ MAX_MONTHLY_REWARD.
     */
    function setMonthlyReward(uint8 level, uint256 amount) external onlyRole(ADMIN_ROLE) {
        if (level > 4)                   revert AR__InvalidLevel(level);
        if (amount > MAX_MONTHLY_REWARD)  revert AR__InvalidParameter();

        uint256 old = monthlyReward[level];
        monthlyReward[level] = amount;
        emit MonthlyRewardUpdated(level, old, amount);
    }

    /**
     * @notice Deposits ZLT into the reward pool.
     * @dev    Restricted to ADMIN_ROLE to prevent accidental funding by arbitrary addresses.
     *         Uses balance-diff accounting for fee-on-transfer token safety.
     * @param  amount Nominal ZLT amount to deposit.
     */
    function fundRewardPool(uint256 amount) external onlyRole(ADMIN_ROLE) nonReentrant {
        if (amount == 0) revert AR__ZeroAmount();

        uint256 before = zltToken.balanceOf(address(this));
        zltToken.safeTransferFrom(msg.sender, address(this), amount);
        uint256 actual = zltToken.balanceOf(address(this)) - before;

        rewardPool += actual;
        emit RewardPoolFunded(msg.sender, actual, rewardPool, block.timestamp);
    }

    /**
     * @notice Withdraws the uncommitted portion of the reward pool (pool - totalPendingRewards).
     * @dev    Does NOT require the contract to be paused. Only excess funds (not promised to
     *         any ambassador) can be withdrawn here. For emergency full withdrawal, use
     *         withdrawEmergencyFunds() after pausing.
     * @param  to     Recipient address (non-zero).
     * @param  amount ZLT amount to withdraw. Must not exceed available (uncommitted) funds.
     */
    function withdrawExcessFunds(address to, uint256 amount)
        external
        onlyRole(ADMIN_ROLE)
        nonReentrant
    {
        if (to == address(0)) revert AR__ZeroAddress();
        if (amount == 0)      revert AR__ZeroAmount();

        uint256 available = rewardPool >= totalPendingRewards
            ? rewardPool - totalPendingRewards
            : 0;
        if (amount > available) revert AR__InsufficientPool(amount, available);

        // Effects
        rewardPool -= amount;

        // Interaction
        zltToken.safeTransfer(to, amount);
        emit ExcessFundsWithdrawn(msg.sender, to, amount, block.timestamp);
    }

    /**
     * @notice Updates the maximum number of tasks a single moderator can verify per UTC day.
     * @param  limit New daily cap. Set to 0 for unlimited (use with caution on Mainnet).
     */
    function setMaxDailyVerifications(uint256 limit) external onlyRole(ADMIN_ROLE) {
        uint256 old = maxDailyVerificationsPerModerator;
        maxDailyVerificationsPerModerator = limit;
        emit MaxDailyVerificationsUpdated(old, limit);
    }

    /**
     * @notice Toggles whether ambassadors must submit proof before moderators can verify.
     * @param  require_ True = proof required; false = verification without prior proof allowed.
     */
    function setRequireProof(bool require_) external onlyRole(ADMIN_ROLE) {
        requireProofForVerification = require_;
        emit RequireProofUpdated(require_);
    }

    // ─────────────────────────────────────────────────────────────
    // Pauser functions — PAUSER_ROLE
    // ─────────────────────────────────────────────────────────────

    /// @notice Pauses all user-facing state-changing functions.
    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /// @notice Unpauses the contract.
    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    // ─────────────────────────────────────────────────────────────
    // Owner functions — OWNER_ROLE
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Emergency withdrawal of ZLT from the reward pool.
     * @dev    Only callable when the contract is paused — guards against accidental draining.
     *         Prefer withdrawExcessFunds() for routine pool management.
     *         If the withdrawn amount reaches into committed funds (totalPendingRewards),
     *         totalPendingRewards is capped at the new rewardPool value. Ambassadors whose
     *         pendingRewards exceed the remaining pool will see AR__InsufficientPool on claim
     *         until the pool is refunded. This is an expected consequence of emergency usage.
     * @param  to     Recipient address (non-zero).
     * @param  amount ZLT amount to withdraw (must not exceed rewardPool).
     */
    function withdrawEmergencyFunds(address to, uint256 amount)
        external
        onlyRole(OWNER_ROLE)
        nonReentrant
    {
        if (!paused())            revert AR__NotPaused();
        if (to == address(0))    revert AR__ZeroAddress();
        if (amount == 0)          revert AR__ZeroAmount();
        if (amount > rewardPool)  revert AR__InsufficientPool(amount, rewardPool);

        uint256 contractBalance = zltToken.balanceOf(address(this));
        if (contractBalance < amount) revert AR__BalanceTooLow(amount, contractBalance);

        // Effects
        rewardPool -= amount;
        // Cap totalPendingRewards at the new pool size to maintain accounting consistency.
        // IMPORTANT: individual amb.pendingRewards values are NOT adjusted — first-come-first-
        // served on claimRewards() until the pool is refunded. The PendingRewardsCapped event
        // signals off-chain indexers that some ambassador claims may temporarily fail.
        if (totalPendingRewards > rewardPool) {
            uint256 shortfall = totalPendingRewards - rewardPool;
            totalPendingRewards = rewardPool;
            emit PendingRewardsCapped(shortfall, rewardPool, block.timestamp);
        }

        // Interaction
        zltToken.safeTransfer(to, amount);
        emit EmergencyWithdraw(msg.sender, to, amount, block.timestamp);
    }

    // ─────────────────────────────────────────────────────────────
    // Internal helpers
    // ─────────────────────────────────────────────────────────────

    /**
     * @dev Verifies the moderator's remaining daily capacity and increments the counter.
     *      limit == 0 means unlimited.
     */
    function _checkAndIncrementDailyLimit(address moderator) internal {
        uint256 limit = maxDailyVerificationsPerModerator;
        if (limit == 0) return;

        uint256 today = block.timestamp / 1 days;
        uint256 used  = moderatorDailyVerifications[moderator][today];
        if (used >= limit) revert AR__DailyLimitExceeded(moderator, limit);

        unchecked { moderatorDailyVerifications[moderator][today] = used + 1; }
    }

    /**
     * @dev Batch version: atomically validates and reserves capacity for `count` tasks.
     *      Reverts if the full batch cannot fit within the remaining daily capacity.
     */
    function _checkAndIncrementDailyLimitBatch(address moderator, uint256 count) internal {
        uint256 limit = maxDailyVerificationsPerModerator;
        if (limit == 0) return;

        uint256 today = block.timestamp / 1 days;
        uint256 used  = moderatorDailyVerifications[moderator][today];
        if (used + count > limit) revert AR__DailyLimitExceeded(moderator, limit);

        unchecked { moderatorDailyVerifications[moderator][today] = used + count; }
    }

    /**
     * @dev Repeatedly attempts to promote `user` to the next level while both
     *      the task-count threshold and follower-count threshold for that next
     *      level are satisfied. Level-down is never performed. Bounded loop: max 4 iterations.
     */
    function _tryLevelUp(address user) internal {
        Ambassador storage amb = ambassadors[user];

        while (uint8(amb.level) < 4) {
            uint8 nextLevel = uint8(amb.level) + 1;

            if (
                amb.tasksCompleted >= levelThreshold[nextLevel] &&
                amb.followerCount  >= followerThreshold[nextLevel]
            ) {
                uint8 oldLevel = uint8(amb.level);
                amb.level = Level(nextLevel);
                emit LevelUpgraded(user, oldLevel, nextLevel, block.timestamp);
            } else {
                break;
            }
        }
    }
}
