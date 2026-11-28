// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title MilestoneEscrow
/// @notice Escrow for freelance jobs paid in one ERC-20 token (for example USDC).
///         The client funds every milestone up front. Each milestone is then either released to the
///         freelancer, refunded to the client, or split by an arbiter if the job is disputed.
contract MilestoneEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum JobStatus {
        None,
        Active,
        Disputed,
        Closed
    }

    enum MilestoneStatus {
        Pending,
        Released, // paid to the freelancer
        Refunded, // returned to the client
        Resolved // split by the arbiter
    }

    struct Milestone {
        uint128 amount;
        MilestoneStatus status;
    }

    struct Job {
        address client;
        address freelancer;
        address arbiter;
        uint64 deadline; // after this the client can reclaim pending milestones, unless disputed
        JobStatus status;
        uint256 pending; // sum of Pending milestone amounts
    }

    uint256 public constant MAX_MILESTONES = 20;
    uint256 public constant BPS = 10_000;

    IERC20 public immutable token;
    uint256 public jobCount;
    /// @notice Sum of `pending` across all jobs; always equals the token balance held for jobs.
    uint256 public totalEscrowed;

    mapping(uint256 jobId => Job) internal _jobs;
    mapping(uint256 jobId => Milestone[]) internal _milestones;

    event JobCreated(
        uint256 indexed jobId,
        address indexed client,
        address indexed freelancer,
        address arbiter,
        uint64 deadline,
        uint256 total
    );
    event MilestoneReleased(uint256 indexed jobId, uint256 indexed index, uint256 amount);
    event MilestoneRefunded(uint256 indexed jobId, uint256 indexed index, uint256 amount);
    event Reclaimed(uint256 indexed jobId, uint256 amount);
    event DisputeOpened(uint256 indexed jobId, address indexed by);
    event DisputeResolved(uint256 indexed jobId, uint256 toFreelancer, uint256 toClient);
    event JobClosed(uint256 indexed jobId);

    error ZeroAddress();
    error InvalidParties();
    error InvalidMilestones();
    error ZeroAmount();
    error InvalidDeadline();
    error Unauthorized();
    error WrongStatus();
    error MilestoneNotPending();
    error DeadlineNotReached();
    error InvalidShare();

    constructor(IERC20 token_) {
        if (address(token_) == address(0)) revert ZeroAddress();
        token = token_;
    }

    // ------------------------------------------------------------------ client

    /// @notice Creates a job and pulls the sum of all milestones from the caller (the client).
    function createJob(address freelancer, address arbiter, uint64 deadline, uint128[] calldata amounts)
        external
        nonReentrant
        returns (uint256 jobId)
    {
        if (freelancer == address(0) || arbiter == address(0)) revert ZeroAddress();
        if (freelancer == msg.sender || arbiter == msg.sender || arbiter == freelancer) revert InvalidParties();
        if (amounts.length == 0 || amounts.length > MAX_MILESTONES) revert InvalidMilestones();
        if (deadline <= block.timestamp) revert InvalidDeadline();

        jobId = ++jobCount;
        uint256 total;
        Milestone[] storage ms = _milestones[jobId];
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] == 0) revert ZeroAmount();
            ms.push(Milestone({amount: amounts[i], status: MilestoneStatus.Pending}));
            total += amounts[i];
        }

        _jobs[jobId] = Job({
            client: msg.sender,
            freelancer: freelancer,
            arbiter: arbiter,
            deadline: deadline,
            status: JobStatus.Active,
            pending: total
        });
        totalEscrowed += total;
        token.safeTransferFrom(msg.sender, address(this), total);

        emit JobCreated(jobId, msg.sender, freelancer, arbiter, deadline, total);
    }

    /// @notice Client approves a milestone and pays it to the freelancer.
    function release(uint256 jobId, uint256 index) external nonReentrant {
        Job storage job = _jobs[jobId];
        if (msg.sender != job.client) revert Unauthorized();
        if (job.status != JobStatus.Active) revert WrongStatus();

        uint256 amount = _settle(jobId, index, MilestoneStatus.Released);
        token.safeTransfer(job.freelancer, amount);
        emit MilestoneReleased(jobId, index, amount);
    }

    /// @notice After the deadline, the client takes back every milestone still pending.
    ///         Not possible while a dispute is open, so a freelancer who delivered can always dispute first.
    function reclaim(uint256 jobId) external nonReentrant {
        Job storage job = _jobs[jobId];
        if (msg.sender != job.client) revert Unauthorized();
        if (job.status != JobStatus.Active) revert WrongStatus();
        if (block.timestamp <= job.deadline) revert DeadlineNotReached();

        uint256 amount = _settleAllPending(jobId, MilestoneStatus.Refunded);
        token.safeTransfer(job.client, amount);
        emit Reclaimed(jobId, amount);
    }

    // ------------------------------------------------------------------ freelancer

    /// @notice Freelancer gives a milestone back to the client (for example, work that won't be done).
    function refund(uint256 jobId, uint256 index) external nonReentrant {
        Job storage job = _jobs[jobId];
        if (msg.sender != job.freelancer) revert Unauthorized();
        if (job.status != JobStatus.Active) revert WrongStatus();

        uint256 amount = _settle(jobId, index, MilestoneStatus.Refunded);
        token.safeTransfer(job.client, amount);
        emit MilestoneRefunded(jobId, index, amount);
    }

    // ------------------------------------------------------------------ disputes

    /// @notice Either party freezes the job and hands the pending milestones to the arbiter.
    function openDispute(uint256 jobId) external {
        Job storage job = _jobs[jobId];
        if (msg.sender != job.client && msg.sender != job.freelancer) revert Unauthorized();
        if (job.status != JobStatus.Active) revert WrongStatus();

        job.status = JobStatus.Disputed;
        emit DisputeOpened(jobId, msg.sender);
    }

    /// @notice Arbiter splits everything still pending: `freelancerBps` / 10,000 to the freelancer, the rest to the client.
    function resolveDispute(uint256 jobId, uint256 freelancerBps) external nonReentrant {
        Job storage job = _jobs[jobId];
        if (msg.sender != job.arbiter) revert Unauthorized();
        if (job.status != JobStatus.Disputed) revert WrongStatus();
        if (freelancerBps > BPS) revert InvalidShare();

        uint256 amount = _settleAllPending(jobId, MilestoneStatus.Resolved);
        uint256 toFreelancer = amount * freelancerBps / BPS;
        uint256 toClient = amount - toFreelancer; // rounding goes to the client; nothing is left behind

        if (toFreelancer > 0) token.safeTransfer(job.freelancer, toFreelancer);
        if (toClient > 0) token.safeTransfer(job.client, toClient);
        emit DisputeResolved(jobId, toFreelancer, toClient);
    }

    // ------------------------------------------------------------------ views

    function getJob(uint256 jobId) external view returns (Job memory) {
        return _jobs[jobId];
    }

    function getMilestone(uint256 jobId, uint256 index) external view returns (Milestone memory) {
        return _milestones[jobId][index];
    }

    function milestoneCount(uint256 jobId) external view returns (uint256) {
        return _milestones[jobId].length;
    }

    // ------------------------------------------------------------------ internal

    /// Marks one pending milestone as settled and returns its amount. Closes the job when nothing is left.
    function _settle(uint256 jobId, uint256 index, MilestoneStatus to) private returns (uint256 amount) {
        Milestone[] storage ms = _milestones[jobId];
        if (index >= ms.length || ms[index].status != MilestoneStatus.Pending) revert MilestoneNotPending();

        ms[index].status = to;
        amount = ms[index].amount;
        _reducePending(jobId, amount);
    }

    /// Marks every pending milestone as settled, returns their total and closes the job.
    function _settleAllPending(uint256 jobId, MilestoneStatus to) private returns (uint256 amount) {
        Milestone[] storage ms = _milestones[jobId];
        for (uint256 i; i < ms.length; ++i) {
            if (ms[i].status == MilestoneStatus.Pending) {
                ms[i].status = to;
                amount += ms[i].amount;
            }
        }
        _reducePending(jobId, amount);
    }

    function _reducePending(uint256 jobId, uint256 amount) private {
        Job storage job = _jobs[jobId];
        job.pending -= amount;
        totalEscrowed -= amount;
        if (job.pending == 0) {
            job.status = JobStatus.Closed;
            emit JobClosed(jobId);
        }
    }
}
