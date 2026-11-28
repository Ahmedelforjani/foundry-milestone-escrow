# foundry-milestone-escrow

A milestone escrow for freelance work paid in a stablecoin such as USDC, and the test suite I would ship with it. It's a working example of how I test Solidity code with Foundry: unit tests, fuzz tests and handler-based invariant tests, with 100% coverage.

## How it works

[`MilestoneEscrow`](src/MilestoneEscrow.sol) holds the money for each job between three parties: a client, a freelancer and an arbiter.

1. **The client creates a job.** It names the freelancer, an arbiter, a deadline and up to 20 milestone amounts. The full total is paid into escrow at once, so the freelancer can see the money is there before starting.
2. **For each milestone, one of three things happens:**
   - **Release:** the client approves it and the freelancer is paid.
   - **Refund:** the freelancer gives it back to the client, for example for work that won't be done.
   - **Reclaim:** after the deadline, the client takes back everything still pending.
3. **Either party can open a dispute.** This freezes the job: no releases, refunds or reclaims. A freelancer who delivered can always dispute before the client reclaims.
4. **The arbiter rules on the dispute.** The ruling splits everything still pending at any ratio, in basis points. Milestones already released or refunded are never touched.
5. **The job closes** once nothing is left pending.

Built on OpenZeppelin 5.1 (`SafeERC20`, `ReentrancyGuard`) and Solidity 0.8.24. Tests use a 6-decimal USDC-style token.

## Run it

```bash
git clone --recursive https://github.com/ahmedelforjani/foundry-milestone-escrow
cd foundry-milestone-escrow
forge test
forge coverage --no-match-coverage 'test|script'
```

## What the tests check

**Unit tests** ([test/MilestoneEscrow.t.sol](test/MilestoneEscrow.t.sol)) cover:
- every flow: create, release, refund, reclaim, dispute, and rulings at 0%, 70% and 100%
- every custom error and every role check
- edge cases, such as reclaiming exactly at the deadline, disputing after the deadline to block a reclaim, and rulings that leave already-released milestones alone

**Fuzz tests** (1,000 runs each) check properties that must hold for any input:
- any list of up to 20 milestone amounts is paid in and tracked exactly
- after any set of releases followed by a ruling at any ratio, every cent ends up with the client or the freelancer, the escrow is empty and the job is closed
- after any mix of releases and refunds, a reclaim past the deadline empties the job

**Invariant tests** ([test/invariant](test/invariant/EscrowInvariants.t.sol)) use a handler that makes random sequences of calls across many jobs: create, release, refund, reclaim, dispute, ruling and time jumps. Each invariant runs 256 times with 64 calls per run. After every call they check:

| Invariant | Meaning |
|---|---|
| Token balance equals `totalEscrowed` | The contract holds exactly the money still in escrow, no more and no less |
| Funded = paid to freelancers + returned to clients + still escrowed | No money is created, lost or stuck |
| Each job's `pending` equals the sum of its pending milestones; closed jobs hold 0; per-job totals add up to `totalEscrowed` | The bookkeeping matches the milestones at every level |

To check that the invariants actually catch bugs, I broke the contract on purpose:
- I changed the dispute split so both sides round down. The conservation invariants failed on a **single wei** left stuck in the contract.
- I made "settle all pending" forget to mark milestones as settled. The bookkeeping invariant failed.

## Coverage

```
| File                    | % Lines         | % Statements      | % Branches      | % Funcs         |
| src/MilestoneEscrow.sol | 100.00% (84/84) | 100.00% (115/115) | 100.00% (23/23) | 100.00% (13/13) |
```

## Design notes

- **Jobs are funded in full when created.** Every payout comes out of money that is already in the contract.
- **The client can't take money back on its own** before the deadline. Only the freelancer can refund early. After the deadline, the client can reclaim unless a dispute is open.
- **Rounding in rulings goes to the client.** The freelancer's share rounds down and the client gets exactly the rest, so no dust is ever left behind.
- **The three roles must be three different addresses.** A client can't make itself the arbiter.
- **Payments are pushed, not pulled.** If a token blocks transfers to an address (USDC can blacklist addresses), that payout reverts. A production version could let recipients withdraw instead.
- **Tokens are assumed to be standard.** Tokens that take a fee on transfer, or that rebase their balances, aren't supported.

This is example code to show testing practice. It has not been audited.

## License

MIT
