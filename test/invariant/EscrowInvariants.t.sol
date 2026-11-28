// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {MilestoneEscrow} from "../../src/MilestoneEscrow.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// Drives MilestoneEscrow with random jobs, releases, refunds, reclaims, disputes, rulings and time jumps.
contract EscrowHandler is Test {
    MilestoneEscrow internal escrow;
    MockERC20 internal usd;

    address[] internal clients;
    address[] internal freelancers;
    address internal arbiter;

    uint256 public ghostFunded; // pulled in by createJob
    uint256 public ghostToFreelancers; // paid out by release and dispute rulings
    uint256 public ghostToClients; // paid back by refund, reclaim and dispute rulings

    constructor(MilestoneEscrow escrow_, MockERC20 usd_) {
        escrow = escrow_;
        usd = usd_;
        arbiter = makeAddr("arbiter");
        for (uint256 i; i < 3; ++i) {
            address c = makeAddr(string.concat("client", vm.toString(i)));
            clients.push(c);
            freelancers.push(makeAddr(string.concat("freelancer", vm.toString(i))));
            vm.prank(c);
            usd.approve(address(escrow), type(uint256).max);
        }
    }

    /// Picks an existing job, or 0 when none exist yet.
    function _job(uint256 seed) internal view returns (uint256) {
        uint256 n = escrow.jobCount();
        return n == 0 ? 0 : seed % n + 1;
    }

    function createJob(uint256 seed, uint8 count, uint128 amountSeed, uint32 duration) external {
        address c = clients[seed % clients.length];
        address f = freelancers[(seed / 7) % freelancers.length];
        uint256 n = bound(count, 1, 5);
        uint128[] memory amounts = new uint128[](n);
        uint256 total;
        for (uint256 i; i < n; ++i) {
            amounts[i] = uint128(bound(uint256(keccak256(abi.encode(amountSeed, i))), 1, 100_000e6));
            total += amounts[i];
        }
        usd.mint(c, total);
        vm.prank(c);
        escrow.createJob(f, arbiter, uint64(block.timestamp + bound(duration, 1, 60 days)), amounts);
        ghostFunded += total;
    }

    function release(uint256 seed, uint256 index) external {
        uint256 id = _job(seed);
        if (id == 0) return;
        MilestoneEscrow.Job memory job = escrow.getJob(id);
        if (job.status != MilestoneEscrow.JobStatus.Active) return;
        index = index % escrow.milestoneCount(id);
        MilestoneEscrow.Milestone memory m = escrow.getMilestone(id, index);
        if (m.status != MilestoneEscrow.MilestoneStatus.Pending) return;

        vm.prank(job.client);
        escrow.release(id, index);
        ghostToFreelancers += m.amount;
    }

    function refund(uint256 seed, uint256 index) external {
        uint256 id = _job(seed);
        if (id == 0) return;
        MilestoneEscrow.Job memory job = escrow.getJob(id);
        if (job.status != MilestoneEscrow.JobStatus.Active) return;
        index = index % escrow.milestoneCount(id);
        MilestoneEscrow.Milestone memory m = escrow.getMilestone(id, index);
        if (m.status != MilestoneEscrow.MilestoneStatus.Pending) return;

        vm.prank(job.freelancer);
        escrow.refund(id, index);
        ghostToClients += m.amount;
    }

    function reclaim(uint256 seed) external {
        uint256 id = _job(seed);
        if (id == 0) return;
        MilestoneEscrow.Job memory job = escrow.getJob(id);
        if (job.status != MilestoneEscrow.JobStatus.Active || block.timestamp <= job.deadline) return;

        vm.prank(job.client);
        escrow.reclaim(id);
        ghostToClients += job.pending;
    }

    function openDispute(uint256 seed, bool byClient) external {
        uint256 id = _job(seed);
        if (id == 0) return;
        MilestoneEscrow.Job memory job = escrow.getJob(id);
        if (job.status != MilestoneEscrow.JobStatus.Active) return;

        vm.prank(byClient ? job.client : job.freelancer);
        escrow.openDispute(id);
    }

    function resolveDispute(uint256 seed, uint256 bps) external {
        uint256 id = _job(seed);
        if (id == 0) return;
        MilestoneEscrow.Job memory job = escrow.getJob(id);
        if (job.status != MilestoneEscrow.JobStatus.Disputed) return;
        bps = bound(bps, 0, 10_000);

        uint256 fBefore = usd.balanceOf(job.freelancer);
        uint256 cBefore = usd.balanceOf(job.client);
        vm.prank(arbiter);
        escrow.resolveDispute(id, bps);
        ghostToFreelancers += usd.balanceOf(job.freelancer) - fBefore;
        ghostToClients += usd.balanceOf(job.client) - cBefore;
    }

    function warp(uint256 secs) external {
        skip(bound(secs, 1, 20 days));
    }
}

contract EscrowInvariants is Test {
    MilestoneEscrow internal escrow;
    MockERC20 internal usd;
    EscrowHandler internal handler;

    function setUp() public {
        usd = new MockERC20();
        escrow = new MilestoneEscrow(usd);
        handler = new EscrowHandler(escrow, usd);
        targetContract(address(handler));
    }

    /// The contract holds exactly the funds still in escrow.
    function invariant_BalanceEqualsEscrowed() public view {
        assertEq(usd.balanceOf(address(escrow)), escrow.totalEscrowed());
    }

    /// Every dollar funded went to a freelancer, back to a client, or is still escrowed.
    function invariant_FundsAreConserved() public view {
        assertEq(
            handler.ghostFunded(), handler.ghostToFreelancers() + handler.ghostToClients() + escrow.totalEscrowed()
        );
    }

    /// Each job's pending total matches its pending milestones, closed jobs hold nothing,
    /// and the per-job totals add up to the global total.
    function invariant_JobAccountingIsConsistent() public view {
        uint256 sumPending;
        for (uint256 id = 1; id <= escrow.jobCount(); ++id) {
            MilestoneEscrow.Job memory job = escrow.getJob(id);
            uint256 fromMilestones;
            for (uint256 i; i < escrow.milestoneCount(id); ++i) {
                MilestoneEscrow.Milestone memory m = escrow.getMilestone(id, i);
                if (m.status == MilestoneEscrow.MilestoneStatus.Pending) fromMilestones += m.amount;
            }
            assertEq(job.pending, fromMilestones);
            if (job.status == MilestoneEscrow.JobStatus.Closed) assertEq(job.pending, 0);
            else assertGt(job.pending, 0);
            sumPending += job.pending;
        }
        assertEq(sumPending, escrow.totalEscrowed());
    }
}
