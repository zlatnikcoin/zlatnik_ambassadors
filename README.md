# AmbassadorRewards

Smart contract for the **Zlatnik (ZLT)** ambassador program. Moderators register ambassadors, verify completed tasks, and award ZLT tokens from a funded reward pool.

## Overview

**License:** MIT  
**Solidity:** `0.8.31`  
**Inherits:** `AccessControl`, `ReentrancyGuard`, `Pausable`

**Constructor parameters:**

| Parameter | Description |
|-----------|-------------|
| `_zltToken` | Address of the ZLT ERC-20 token |
| `_initialAdmin` | Address receiving all roles at deployment. Must be a multisig (e.g. Gnosis Safe 2-of-3) on Mainnet |

---

## Access Control Roles

| Role | Constant | Permissions |
|------|----------|-------------|
| `DEFAULT_ADMIN_ROLE` | `0x00` | Grant and revoke all roles |
| `OWNER_ROLE` | `keccak256("OWNER_ROLE")` | `withdrawEmergencyFunds` |
| `ADMIN_ROLE` | `keccak256("ADMIN_ROLE")` | Parameter setters, pool management, task type management |
| `MODERATOR_ROLE` | `keccak256("MODERATOR_ROLE")` | Register/manage ambassadors, verify tasks, update follower counts |
| `PAUSER_ROLE` | `keccak256("PAUSER_ROLE")` | `pause`, `unpause` |

> `MODERATOR_ROLE` is not granted in the constructor — assign it per-moderator via `grantRole` after deployment.

---

## Ambassador Level System

Levels advance automatically when both the task-count and follower-count thresholds are met. Level-down is not possible.

| Level | Index | Multiplier | Task Threshold | Follower Threshold | Monthly Reward |
|-------|-------|-----------|---------------|-------------------|----------------|
| SEEKER | 0 | ×1.0 (10 000 bps) | — | — | 50 ZLT |
| TRIBUNE | 1 | ×1.5 (15 000 bps) | 5 tasks | — | 100 ZLT |
| REPRESENTATIVE | 2 | ×2.0 (20 000 bps) | 20 tasks | — | 200 ZLT |
| KEEPER | 3 | ×3.0 (30 000 bps) | 50 tasks | 1 000 followers | 500 ZLT |
| LEGEND | 4 | ×5.0 (50 000 bps) | 100 tasks | 10 000 followers | 1 000 ZLT |

**Reward formula:**

$$\text{reward} = \frac{\text{baseReward} \times \text{levelMultiplierBps}[\text{level}]}{10000}$$

---

## Task Types

Four base types are pre-registered at deployment. Custom types can be added with `addTaskType`.

| ID | Constant | Default Base Reward |
|----|----------|-------------------|
| 0 | `TASK_POST` | 100 ZLT |
| 1 | `TASK_STREAM` | 200 ZLT |
| 2 | `TASK_OFFLINE` | 500 ZLT |
| 3 | `TASK_EDUCATION` | 150 ZLT |

Custom types use sequential IDs starting from `4`. Disabled types cannot be re-enabled — add a new ID instead.

---

## Parameter Bounds

| Constant | Value | Description |
|----------|-------|-------------|
| `MAX_BASE_REWARD` | 10 000 ZLT | Maximum base reward per task type |
| `MAX_MULTIPLIER_BPS` | 100 000 (×10.0) | Maximum level multiplier |
| `MAX_MONTHLY_REWARD` | 5 000 ZLT | Maximum monthly retention reward per level |

---

## Functions

### User Functions

| Function | Description |
|----------|-------------|
| `claimRewards()` | Transfers all pending rewards to the caller |
| `claimMonthlyReward()` | Credits the monthly retention reward; 30-day cooldown between claims |
| `submitTaskProof(taskId, taskType, proofUri)` | Submits off-chain proof for a task (URL or IPFS CID); stored in events only |
| `getAmbassadorInfo(user)` | Returns the full state record for an ambassador |
| `getTaskCounts(user, taskTypeIds[])` | Returns per-type task completion counts for an ambassador |
| `getPoolStatus()` | Returns `pool`, `outstanding`, `available`, and `isSolvent` |

### Moderator Functions (`MODERATOR_ROLE`)

| Function | Description |
|----------|-------------|
| `registerAmbassador(user)` | Registers a new ambassador at SEEKER level |
| `deactivateAmbassador(user)` | Deactivates an ambassador; pending rewards are preserved |
| `reactivateAmbassador(user)` | Re-activates a previously deactivated ambassador |
| `verifyTask(ambassador, taskId, taskType)` | Verifies a single task and credits the reward |
| `verifyTaskBatch(ambassadors[], taskIds[], taskTypes[])` | Verifies multiple tasks atomically; reverts entirely on any failure |
| `setFollowerCount(user, count)` | Updates an ambassador's follower count and triggers a level-up check |
| `rejectProof(ambassador, taskId)` | Rejects a submitted proof, allowing the ambassador to resubmit |

### Admin Functions (`ADMIN_ROLE`)

| Function | Description |
|----------|-------------|
| `addTaskType(typeId, reward, name)` | Registers a new task type |
| `disableTaskType(typeId)` | Disables a task type; historical data is preserved |
| `setBaseReward(taskType, amount)` | Updates the base reward for a task type |
| `setLevelMultiplier(level, bps)` | Updates the reward multiplier for a level |
| `setLevelThreshold(level, threshold)` | Updates the task-count threshold for a level |
| `setFollowerThreshold(level, minFollowers)` | Updates the follower-count threshold for a level |
| `setMonthlyReward(level, amount)` | Updates the monthly retention reward for a level |
| `fundRewardPool(amount)` | Deposits ZLT into the reward pool |
| `withdrawExcessFunds(to, amount)` | Withdraws uncommitted funds (pool minus pending rewards) |
| `setMaxDailyVerifications(limit)` | Sets the max tasks a moderator can verify per UTC day (0 = unlimited) |
| `setRequireProof(require_)` | Toggles mandatory proof submission before task verification |

### Pauser Functions (`PAUSER_ROLE`)

| Function | Description |
|----------|-------------|
| `pause()` | Pauses all user-facing state-changing functions |
| `unpause()` | Resumes normal operation |

### Owner Functions (`OWNER_ROLE`)

| Function | Description |
|----------|-------------|
| `withdrawEmergencyFunds(to, amount)` | Withdraws ZLT from the pool in an emergency; only callable when paused |

---

## Events

| Event | Emitted When |
|-------|-------------|
| `AmbassadorRegistered(user, timestamp)` | A new ambassador is registered |
| `AmbassadorDeactivated(user, timestamp)` | An ambassador is deactivated |
| `AmbassadorReactivated(user, timestamp)` | An ambassador is reactivated |
| `LevelUpgraded(user, oldLevel, newLevel, timestamp)` | An ambassador advances to the next level |
| `TaskVerified(ambassador, taskId, taskType, reward, verifiedBy, timestamp)` | A task is verified and reward credited |
| `RewardsClaimed(user, amount, timestamp)` | Pending rewards are claimed |
| `MonthlyRewardClaimed(user, level, amount, timestamp)` | Monthly retention reward is claimed |
| `RewardPoolFunded(funder, amount, newTotal, timestamp)` | ZLT is deposited into the reward pool |
| `ExcessFundsWithdrawn(caller, to, amount, timestamp)` | Uncommitted funds are withdrawn |
| `EmergencyWithdraw(caller, to, amount, timestamp)` | Emergency pool withdrawal occurs |
| `TaskTypeAdded(taskTypeId, baseReward, name, timestamp)` | A new task type is registered |
| `TaskTypeDisabled(taskTypeId, timestamp)` | A task type is disabled |
| `TaskProofSubmitted(ambassador, taskId, taskType, contentHash, proofUri, timestamp)` | Proof is submitted for a task |
| `TaskProofRejected(ambassador, taskId, rejectedBy, timestamp)` | Submitted proof is rejected |
| `PendingRewardsCapped(shortfall, newCap, timestamp)` | Emergency withdrawal reduces pool below total pending rewards |
| `BaseRewardUpdated / LevelMultiplierUpdated / LevelThresholdUpdated / ...` | Configuration parameter changed |

---

## Security Notes

- **`DEFAULT_ADMIN_ROLE` is its own admin** — the account holding it can grant/revoke any role, including itself. Use a multisig on Mainnet.
- **Emergency withdrawal** reduces the pool and may leave individual `pendingRewards` values temporarily uncoverable. The `PendingRewardsCapped` event signals off-chain indexers when this occurs; refund the pool to restore full claimability.
- **Proof verification** can be enforced globally via `setRequireProof(true)` — moderators cannot verify tasks until ambassadors submit proof first.
- **Moderator daily cap** (`maxDailyVerificationsPerModerator`, default 50) limits the blast radius of a compromised moderator key.
- **Disabled task types** cannot be re-enabled. Add a new type ID to avoid reinstating stale types.
- Once a follower threshold is set to a non-zero value, it cannot be returned to zero. Deploy a new contract or coordinate a governance upgrade if removal is required.

---

## License

MIT
