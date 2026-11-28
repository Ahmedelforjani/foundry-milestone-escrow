// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {MilestoneEscrow} from "../src/MilestoneEscrow.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

contract MilestoneEscrowTest is Test {
    MockERC20 internal usd;
    MilestoneEscrow internal escrow;

    address internal client = makeAddr("client");
    address internal freelancer = makeAddr("freelancer");
    address internal arbiter = makeAddr("arbiter");
    address internal stranger = makeAddr("stranger");

    uint64 internal deadline;

    function setUp() public {
        usd = new MockERC20();
        escrow = new MilestoneEscrow(usd);
        usd.mint(client, 1_000_000e6);
        vm.prank(client);
        usd.approve(address(escrow), type(uint256).max);
        deadline = uint64(block.timestamp + 30 days);
    }

    /// Three milestones: 100, 200 and 300 USD.
    function _amounts() internal pure returns (uint128[] memory a) {
        a = new uint128[](3);
        a[0] = 100e6;
        a[1] = 200e6;
        a[2] = 300e6;
    }

    function _createJob() internal returns (uint256 id) {
        vm.prank(client);
        id = escrow.createJob(freelancer, arbiter, deadline, _amounts());
    }

    function _status(uint256 id) internal view returns (MilestoneEscrow.JobStatus) {
        return escrow.getJob(id).status;
    }

    function _msStatus(uint256 id, uint256 i) internal view returns (MilestoneEscrow.MilestoneStatus) {
        return escrow.getMilestone(id, i).status;
    }

    // ---------------------------------------------------------------- createJob

    function test_CreateJob_PullsFundsAndStoresJob() public {
        uint256 id = _createJob();

        assertEq(id, 1);
        assertEq(usd.balanceOf(address(escrow)), 600e6);
        assertEq(escrow.totalEscrowed(), 600e6);

        MilestoneEscrow.Job memory job = escrow.getJob(id);
        assertEq(job.client, client);
        assertEq(job.freelancer, freelancer);
        assertEq(job.arbiter, arbiter);
        assertEq(job.deadline, deadline);
        assertEq(job.pending, 600e6);
        assertEq(uint8(job.status), uint8(MilestoneEscrow.JobStatus.Active));
        assertEq(escrow.milestoneCount(id), 3);
        assertEq(escrow.getMilestone(id, 2).amount, 300e6);
    }

    function test_RevertWhen_TokenIsZeroAddress() public {
        vm.expectRevert(MilestoneEscrow.ZeroAddress.selector);
        new MilestoneEscrow(MockERC20(address(0)));
    }

    function test_RevertWhen_PartyIsZeroAddress() public {
        vm.startPrank(client);
        vm.expectRevert(MilestoneEscrow.ZeroAddress.selector);
        escrow.createJob(address(0), arbiter, deadline, _amounts());
        vm.expectRevert(MilestoneEscrow.ZeroAddress.selector);
        escrow.createJob(freelancer, address(0), deadline, _amounts());
        vm.stopPrank();
    }

    function test_RevertWhen_PartiesOverlap() public {
        vm.startPrank(client);
        vm.expectRevert(MilestoneEscrow.InvalidParties.selector);
        escrow.createJob(client, arbiter, deadline, _amounts());
        vm.expectRevert(MilestoneEscrow.InvalidParties.selector);
        escrow.createJob(freelancer, client, deadline, _amounts());
        vm.expectRevert(MilestoneEscrow.InvalidParties.selector);
        escrow.createJob(freelancer, freelancer, deadline, _amounts());
        vm.stopPrank();
    }

    function test_RevertWhen_MilestoneListIsEmptyOrTooLong() public {
        vm.startPrank(client);
        vm.expectRevert(MilestoneEscrow.InvalidMilestones.selector);
        escrow.createJob(freelancer, arbiter, deadline, new uint128[](0));

        uint128[] memory tooMany = new uint128[](escrow.MAX_MILESTONES() + 1);
        vm.expectRevert(MilestoneEscrow.InvalidMilestones.selector);
        escrow.createJob(freelancer, arbiter, deadline, tooMany);
        vm.stopPrank();
    }

    function test_RevertWhen_AMilestoneIsZero() public {
        uint128[] memory a = _amounts();
        a[1] = 0;
        vm.expectRevert(MilestoneEscrow.ZeroAmount.selector);
        vm.prank(client);
        escrow.createJob(freelancer, arbiter, deadline, a);
    }

    function test_RevertWhen_DeadlineIsNotInTheFuture() public {
        vm.expectRevert(MilestoneEscrow.InvalidDeadline.selector);
        vm.prank(client);
        escrow.createJob(freelancer, arbiter, uint64(block.timestamp), _amounts());
    }

    // ---------------------------------------------------------------- release

    function test_Release_PaysFreelancer() public {
        uint256 id = _createJob();
        vm.prank(client);
        escrow.release(id, 1);

        assertEq(usd.balanceOf(freelancer), 200e6);
        assertEq(escrow.getJob(id).pending, 400e6);
        assertEq(escrow.totalEscrowed(), 400e6);
        assertEq(uint8(_msStatus(id, 1)), uint8(MilestoneEscrow.MilestoneStatus.Released));
    }

    function test_Release_ClosesJobAfterLastMilestone() public {
        uint256 id = _createJob();
        vm.startPrank(client);
        escrow.release(id, 0);
        escrow.release(id, 1);
        escrow.release(id, 2);
        vm.stopPrank();

        assertEq(usd.balanceOf(freelancer), 600e6);
        assertEq(uint8(_status(id)), uint8(MilestoneEscrow.JobStatus.Closed));
        assertEq(usd.balanceOf(address(escrow)), 0);
    }

    function test_RevertWhen_NonClientReleases() public {
        uint256 id = _createJob();
        vm.expectRevert(MilestoneEscrow.Unauthorized.selector);
        vm.prank(freelancer);
        escrow.release(id, 0);
    }

    function test_RevertWhen_ReleasingTwiceOrOutOfRange() public {
        uint256 id = _createJob();
        vm.startPrank(client);
        escrow.release(id, 0);
        vm.expectRevert(MilestoneEscrow.MilestoneNotPending.selector);
        escrow.release(id, 0);
        vm.expectRevert(MilestoneEscrow.MilestoneNotPending.selector);
        escrow.release(id, 3);
        vm.stopPrank();
    }

    function test_RevertWhen_ReleasingDuringDispute() public {
        uint256 id = _createJob();
        vm.startPrank(client);
        escrow.openDispute(id);
        vm.expectRevert(MilestoneEscrow.WrongStatus.selector);
        escrow.release(id, 0);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- refund

    function test_Refund_ReturnsMilestoneToClient() public {
        uint256 id = _createJob();
        uint256 before = usd.balanceOf(client);
        vm.prank(freelancer);
        escrow.refund(id, 2);

        assertEq(usd.balanceOf(client) - before, 300e6);
        assertEq(uint8(_msStatus(id, 2)), uint8(MilestoneEscrow.MilestoneStatus.Refunded));
    }

    function test_RevertWhen_NonFreelancerRefunds() public {
        uint256 id = _createJob();
        vm.expectRevert(MilestoneEscrow.Unauthorized.selector);
        vm.prank(client);
        escrow.refund(id, 0);
    }

    function test_RevertWhen_RefundingDuringDispute() public {
        uint256 id = _createJob();
        vm.prank(client);
        escrow.openDispute(id);
        vm.expectRevert(MilestoneEscrow.WrongStatus.selector);
        vm.prank(freelancer);
        escrow.refund(id, 0);
    }

    // ---------------------------------------------------------------- reclaim

    function test_Reclaim_AfterDeadlineReturnsOnlyPending() public {
        uint256 id = _createJob();
        vm.prank(client);
        escrow.release(id, 0); // 100 already paid
        uint256 before = usd.balanceOf(client);

        vm.warp(uint256(deadline) + 1);
        vm.prank(client);
        escrow.reclaim(id);

        assertEq(usd.balanceOf(client) - before, 500e6);
        assertEq(usd.balanceOf(freelancer), 100e6);
        assertEq(uint8(_status(id)), uint8(MilestoneEscrow.JobStatus.Closed));
        assertEq(uint8(_msStatus(id, 0)), uint8(MilestoneEscrow.MilestoneStatus.Released));
        assertEq(uint8(_msStatus(id, 1)), uint8(MilestoneEscrow.MilestoneStatus.Refunded));
    }

    function test_RevertWhen_ReclaimingBeforeDeadline() public {
        uint256 id = _createJob();
        vm.warp(deadline);
        vm.expectRevert(MilestoneEscrow.DeadlineNotReached.selector);
        vm.prank(client);
        escrow.reclaim(id);
    }

    function test_RevertWhen_NonClientReclaims() public {
        uint256 id = _createJob();
        vm.warp(uint256(deadline) + 1);
        vm.expectRevert(MilestoneEscrow.Unauthorized.selector);
        vm.prank(freelancer);
        escrow.reclaim(id);
    }

    /// A freelancer who delivered can block a late reclaim by disputing.
    function test_RevertWhen_ReclaimingDisputedJob() public {
        uint256 id = _createJob();
        vm.warp(uint256(deadline) + 1);
        vm.prank(freelancer);
        escrow.openDispute(id);

        vm.expectRevert(MilestoneEscrow.WrongStatus.selector);
        vm.prank(client);
        escrow.reclaim(id);
    }

    // ---------------------------------------------------------------- disputes

    function test_OpenDispute_ByEitherParty() public {
        uint256 a = _createJob();
        uint256 b = _createJob();
        vm.prank(client);
        escrow.openDispute(a);
        vm.prank(freelancer);
        escrow.openDispute(b);
        assertEq(uint8(_status(a)), uint8(MilestoneEscrow.JobStatus.Disputed));
        assertEq(uint8(_status(b)), uint8(MilestoneEscrow.JobStatus.Disputed));
    }

    function test_RevertWhen_OutsiderOpensDispute() public {
        uint256 id = _createJob();
        vm.expectRevert(MilestoneEscrow.Unauthorized.selector);
        vm.prank(arbiter);
        escrow.openDispute(id);
    }

    function test_RevertWhen_DisputingTwiceOrClosedJob() public {
        uint256 id = _createJob();
        vm.startPrank(client);
        escrow.openDispute(id);
        vm.expectRevert(MilestoneEscrow.WrongStatus.selector);
        escrow.openDispute(id);
        vm.stopPrank();

        uint256 closed = _createJob();
        vm.warp(uint256(deadline) + 1);
        vm.startPrank(client);
        escrow.reclaim(closed);
        vm.expectRevert(MilestoneEscrow.WrongStatus.selector);
        escrow.openDispute(closed);
        vm.stopPrank();
    }

    function test_ResolveDispute_SplitsPendingOnly() public {
        uint256 id = _createJob();
        vm.startPrank(client);
        escrow.release(id, 0); // 100 paid before the dispute
        escrow.openDispute(id);
        vm.stopPrank();
        uint256 clientBefore = usd.balanceOf(client);

        vm.prank(arbiter);
        escrow.resolveDispute(id, 7_000); // 70% of the remaining 500 to the freelancer

        assertEq(usd.balanceOf(freelancer), 100e6 + 350e6);
        assertEq(usd.balanceOf(client) - clientBefore, 150e6);
        assertEq(uint8(_status(id)), uint8(MilestoneEscrow.JobStatus.Closed));
        assertEq(uint8(_msStatus(id, 0)), uint8(MilestoneEscrow.MilestoneStatus.Released));
        assertEq(uint8(_msStatus(id, 2)), uint8(MilestoneEscrow.MilestoneStatus.Resolved));
        assertEq(escrow.totalEscrowed(), 0);
    }

    function test_ResolveDispute_AllToOneSide() public {
        uint256 a = _createJob();
        uint256 b = _createJob();
        vm.startPrank(client);
        escrow.openDispute(a);
        escrow.openDispute(b);
        vm.stopPrank();
        uint256 clientBefore = usd.balanceOf(client);

        vm.startPrank(arbiter);
        escrow.resolveDispute(a, 0); // all back to the client
        escrow.resolveDispute(b, 10_000); // all to the freelancer
        vm.stopPrank();

        assertEq(usd.balanceOf(client) - clientBefore, 600e6);
        assertEq(usd.balanceOf(freelancer), 600e6);
    }

    function test_RevertWhen_NonArbiterResolves() public {
        uint256 id = _createJob();
        vm.prank(client);
        escrow.openDispute(id);
        vm.expectRevert(MilestoneEscrow.Unauthorized.selector);
        vm.prank(client);
        escrow.resolveDispute(id, 5_000);
    }

    function test_RevertWhen_ResolvingWithoutDisputeOrBadShare() public {
        uint256 id = _createJob();
        vm.startPrank(arbiter);
        vm.expectRevert(MilestoneEscrow.WrongStatus.selector);
        escrow.resolveDispute(id, 5_000);
        vm.stopPrank();

        vm.prank(client);
        escrow.openDispute(id);
        vm.expectRevert(MilestoneEscrow.InvalidShare.selector);
        vm.prank(arbiter);
        escrow.resolveDispute(id, 10_001);
    }

    // ---------------------------------------------------------------- fuzz

    /// Any milestone amounts are pulled in full and tracked exactly.
    function testFuzz_CreateJobTracksTotal(uint128[] memory amounts) public {
        vm.assume(amounts.length > 0 && amounts.length <= 20);
        uint256 total;
        for (uint256 i; i < amounts.length; ++i) {
            amounts[i] = uint128(bound(amounts[i], 1, 1e15)); // up to 1 billion USD each
            total += amounts[i];
        }
        usd.mint(client, total);

        vm.prank(client);
        uint256 id = escrow.createJob(freelancer, arbiter, deadline, amounts);

        assertEq(escrow.getJob(id).pending, total);
        assertEq(escrow.totalEscrowed(), total);
        assertEq(usd.balanceOf(address(escrow)), total);
    }

    /// Release any subset, then the arbiter splits the rest at any ratio: every cent lands with the client or freelancer.
    function testFuzz_ReleaseThenResolveConservesFunds(uint8 releaseMask, uint256 bps) public {
        bps = bound(bps, 0, 10_000);
        uint256 id = _createJob();
        uint256 clientBefore = usd.balanceOf(client);
        uint256 released;

        vm.startPrank(client);
        for (uint256 i; i < 3; ++i) {
            if ((releaseMask >> i) & 1 == 1) {
                escrow.release(id, i);
                released += escrow.getMilestone(id, i).amount;
            }
        }
        if (released < 600e6) {
            escrow.openDispute(id);
            vm.stopPrank();
            vm.prank(arbiter);
            escrow.resolveDispute(id, bps);
        } else {
            vm.stopPrank();
        }

        uint256 toFreelancer = usd.balanceOf(freelancer);
        uint256 toClient = usd.balanceOf(client) - clientBefore;
        assertEq(toFreelancer + toClient, 600e6);
        assertEq(toFreelancer, released + (600e6 - released) * bps / 10_000);
        assertEq(usd.balanceOf(address(escrow)), 0);
        assertEq(uint8(_status(id)), uint8(MilestoneEscrow.JobStatus.Closed));
    }

    /// Whatever mix of releases and refunds happens first, a reclaim after the deadline empties the job.
    function testFuzz_ReclaimEmptiesJob(uint8 releaseMask, uint8 refundMask) public {
        uint256 id = _createJob();
        for (uint256 i; i < 3; ++i) {
            if ((releaseMask >> i) & 1 == 1) {
                vm.prank(client);
                escrow.release(id, i);
            } else if ((refundMask >> i) & 1 == 1) {
                vm.prank(freelancer);
                escrow.refund(id, i);
            }
        }

        vm.warp(uint256(deadline) + 1);
        if (_status(id) == MilestoneEscrow.JobStatus.Active) {
            vm.prank(client);
            escrow.reclaim(id);
        }

        assertEq(usd.balanceOf(address(escrow)), 0);
        assertEq(escrow.totalEscrowed(), 0);
        assertEq(uint8(_status(id)), uint8(MilestoneEscrow.JobStatus.Closed));
    }
}
