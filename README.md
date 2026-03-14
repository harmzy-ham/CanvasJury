# CanvasJury

Peer-judged design competitions with tamper-proof scoring rounds on the Stacks blockchain.

CanvasJury hosts transparent, on-chain design competitions. Creators configure timed submission and voting windows. Approved jury members score each entry (1–100) during the voting round; every score is immortalised in an append-only snapshot ledger. After the voting window closes, anyone may call `finalize-competition` to determine the highest-scoring entry. The winner then claims the accumulated prize pool minus a small platform fee.

---

## Table of Contents

- [Features](#features)
- [Contract Architecture](#contract-architecture)
- [Competition Lifecycle](#competition-lifecycle)
- [Contract Functions](#contract-functions)
  - [Public Functions](#public-functions)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Constants and Limits](#constants-and-limits)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Features

- **On-chain competition management** — competitions are created, activated, and finalized entirely on-chain with no trusted intermediary.
- **Timed submission and voting windows** — submission and voting periods are enforced by Stacks block heights, making them objectively verifiable.
- **Approved jury system** — only addresses explicitly approved by the competition creator may cast scores. Up to 20 jury members per competition.
- **Tamper-proof scoring ledger** — every individual vote appends an immutable snapshot record containing the cumulative score, vote count, block height, and juror address, creating a full audit trail.
- **One submission per artist** — the contract enforces a single entry per principal per competition.
- **Automatic prize pool accumulation** — entry fees paid by artists are transferred directly to the contract and added to the prize pool. Additional STX may be seeded by anyone at any time before voting begins.
- **Permissionless finalization** — once the voting window has closed, any address may call `finalize-competition`; there is no privileged finalizer.
- **Minimum vote threshold** — a submission must receive at least `min-jury-votes-required` scores to qualify for the prize, preventing wins based on a single vote.
- **Platform fee** — 2.5% (250 basis points) of the prize pool is directed to the contract owner on prize claim; the remainder goes to the winning artist.
- **Ownership transfer** — the contract owner address is changeable via `transfer-ownership`.

---

## Contract Architecture

### Data Maps

| Map | Key | Purpose |
|---|---|---|
| `competitions` | `competition-id` | Core competition record including status, block windows, jury count, and prize pool |
| `submissions` | `submission-id` | Individual design entry with running score totals |
| `competition-submission-index` | `competition-id`, `index` | Ordered index mapping used by the winner-scan fold |
| `artist-competition-submission` | `competition-id`, `artist` | Enforces one-submission-per-artist constraint |
| `votes` | `submission-id`, `juror` | Individual jury scores and feedback hashes |
| `jury-members` | `competition-id`, `juror` | Jury membership registry with active status |
| `score-snapshots` | `submission-id`, `snapshot-index` | Immutable per-vote scoring audit trail |
| `submission-snapshot-count` | `submission-id` | Running count of snapshots per submission |

### Data Variables

| Variable | Type | Purpose |
|---|---|---|
| `competition-nonce` | `uint` | Auto-incrementing competition ID counter |
| `submission-nonce` | `uint` | Auto-incrementing submission ID counter |
| `contract-owner` | `principal` | Address that receives the platform fee |

---

## Competition Lifecycle

```
DRAFT (0)
  |
  |-- add-jury-member (one or more times)
  |-- seed-prize-pool (optional)
  |
  v
ACTIVE (1)
  |
  |-- submit-entry (artists submit during submission window)
  |-- seed-prize-pool (optional)
  |
  |-- open-voting (creator calls after submission-end-block)
  v
VOTING (2)
  |
  |-- score-submission (jury members score entries)
  |
  |-- finalize-competition (anyone calls after voting-end-block)
  v
FINALIZED (3)
  |
  |-- claim-prize (winning artist claims payout)

DRAFT or ACTIVE --> CANCELLED (4)  via cancel-competition (creator only)
```

---

## Contract Functions

### Public Functions

#### create-competition

```clarity
(create-competition
  (title                   (string-ascii 100))
  (description-hash        (buff 32))
  (entry-fee               uint)
  (submission-start-block  uint)
  (submission-end-block    uint)
  (voting-end-block        uint)
  (min-jury-votes-required uint))
```

Creates a new competition in `DRAFT` state. Returns the new `competition-id` as `(ok uint)`.

| Parameter | Description |
|---|---|
| `title` | Human-readable competition name, maximum 100 ASCII characters |
| `description-hash` | SHA-256 hash of the full competition brief stored off-chain (e.g., IPFS CID) |
| `entry-fee` | Entry fee in microSTX per submission; pass `u0` for a free competition |
| `submission-start-block` | Stacks block height at which submissions open; must be in the future |
| `submission-end-block` | Block height at which submissions close; minimum `MIN-ACTIVE-PERIOD` (144 blocks, ~1 day) after start |
| `voting-end-block` | Block height at which voting closes; minimum `MIN-VOTING-PERIOD` (144 blocks) after submission end |
| `min-jury-votes-required` | Minimum number of jury votes a submission must receive to qualify for the prize; must be between 1 and `MAX-JURY-MEMBERS` |

---

#### seed-prize-pool

```clarity
(seed-prize-pool (competition-id uint) (amount uint))
```

Transfers `amount` microSTX from the caller into the contract and adds it to the competition prize pool. Callable by anyone while the competition is in `DRAFT` or `ACTIVE` state.

---

#### activate-competition

```clarity
(activate-competition (competition-id uint))
```

Transitions a competition from `DRAFT` to `ACTIVE`. Only callable by the competition creator. Requires at least one jury member to be registered before activation.

---

#### cancel-competition

```clarity
(cancel-competition (competition-id uint))
```

Cancels a competition while it is in `DRAFT` or `ACTIVE` state. Only callable by the competition creator. A cancelled competition cannot be reactivated.

---

#### add-jury-member

```clarity
(add-jury-member (competition-id uint) (juror principal))
```

Registers a jury member for the competition. Only callable by the competition creator while the competition is in `DRAFT` or `ACTIVE` state. A maximum of `MAX-JURY-MEMBERS` (20) jurors may be added per competition.

---

#### remove-jury-member

```clarity
(remove-jury-member (competition-id uint) (juror principal))
```

Deactivates a jury member before the competition is finalized or cancelled. Only callable by the competition creator.

---

#### submit-entry

```clarity
(submit-entry
  (competition-id uint)
  (entry-hash     (buff 32))
  (metadata-hash  (buff 32)))
```

Submits a design entry to an active competition. Returns the new `submission-id` as `(ok uint)`. Each principal may submit only one entry per competition. If an entry fee is configured, the required STX is transferred from the caller to the contract and automatically added to the prize pool.

| Parameter | Description |
|---|---|
| `competition-id` | ID of the target competition |
| `entry-hash` | SHA-256 hash of the design artefact stored off-chain (e.g., IPFS CID) |
| `metadata-hash` | SHA-256 hash of the submission metadata (title, description, tags) stored off-chain |

---

#### open-voting

```clarity
(open-voting (competition-id uint))
```

Transitions a competition from `ACTIVE` to `VOTING`. Only callable by the competition creator after `submission-end-block` has been reached and at least one submission exists.

---

#### score-submission

```clarity
(score-submission
  (submission-id uint)
  (score         uint)
  (feedback-hash (buff 32)))
```

Casts a score for a submission during the voting round. Only approved jury members may score, and each juror may score any given submission exactly once. Jurors may not score their own submission. Valid scores are integers from 1 to 100 inclusive. Every successful vote appends an immutable snapshot to the scoring ledger.

| Parameter | Description |
|---|---|
| `submission-id` | ID of the submission to score |
| `score` | Integer score in the range 1–100 inclusive |
| `feedback-hash` | SHA-256 hash of written critique stored off-chain |

---

#### finalize-competition

```clarity
(finalize-competition (competition-id uint))
```

Finalizes the competition after the voting window has closed. Permissionless — any address may call this function once `voting-end-block` has been reached. Scans all submissions via a fold over indices 0–49 and elects the submission with the highest average score that also meets the `min-jury-votes-required` threshold. Returns `(ok winner-submission-id)`. Returns `(ok u0)` if no submission qualifies.

---

#### claim-prize

```clarity
(claim-prize (competition-id uint))
```

Allows the winning artist to withdraw the prize pool from the contract. Must be called by the principal who made the winning submission. Deducts the platform fee (2.5%) before transfer. Returns `(ok payout-amount)` where `payout-amount` is the amount in microSTX transferred to the winner.

The platform fee is calculated as:

```
platform-fee = (prize-pool * 250) / 10000
payout       = prize-pool - platform-fee
```

---

#### transfer-ownership

```clarity
(transfer-ownership (new-owner principal))
```

Transfers the contract owner role to a new principal. Only callable by the current contract owner. The contract owner receives the platform fee on all prize claims.

---

### Read-Only Functions

| Function | Parameters | Returns | Description |
|---|---|---|---|
| `get-competition` | `competition-id uint` | `(optional competition-tuple)` | Full competition record |
| `get-submission` | `submission-id uint` | `(optional submission-tuple)` | Full submission record |
| `get-vote` | `submission-id uint`, `juror principal` | `(optional vote-tuple)` | Vote cast by a juror on a submission |
| `get-jury-member-status` | `competition-id uint`, `juror principal` | `(optional jury-tuple)` | Jury membership status for an address |
| `get-artist-submission` | `competition-id uint`, `artist principal` | `(optional submission-id-tuple)` | Submission ID an artist entered for a competition |
| `get-score-snapshot` | `submission-id uint`, `snapshot-index uint` | `(optional snapshot-tuple)` | A specific tamper-proof scoring snapshot |
| `get-submission-snapshot-count` | `submission-id uint` | `uint` | Total snapshots recorded for a submission (equals total votes received) |
| `get-competition-submission-at-index` | `competition-id uint`, `index uint` | `(optional index-tuple)` | Submission ID at a given competition index |
| `get-submission-average-score` | `submission-id uint` | `uint` | Average score scaled by 100 (e.g., `8750` means 87.50 out of 100) |
| `get-contract-owner` | none | `principal` | Current contract owner address |
| `get-competition-count` | none | `uint` | Total number of competitions ever created |
| `get-submission-count-total` | none | `uint` | Total number of submissions across all competitions |

---

## Error Codes

| Constant | Code | Meaning |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | `u100` | Caller does not have permission for this action |
| `ERR-COMPETITION-NOT-FOUND` | `u101` | No competition exists with the given ID |
| `ERR-INVALID-STATE` | `u102` | Competition is not in the required lifecycle state |
| `ERR-ALREADY-SUBMITTED` | `u103` | Caller has already submitted an entry to this competition |
| `ERR-SUBMISSION-NOT-FOUND` | `u104` | No submission exists with the given ID |
| `ERR-ALREADY-VOTED` | `u105` | Juror has already scored this submission |
| `ERR-NOT-JURY-MEMBER` | `u106` | Caller is not an approved jury member for this competition |
| `ERR-INVALID-SCORE` | `u107` | Score is outside the valid range of 1–100 |
| `ERR-COMPETITION-FULL` | `u108` | Competition has reached the maximum of 50 submissions |
| `ERR-PRIZE-ALREADY-CLAIMED` | `u109` | The prize for this competition has already been claimed |
| `ERR-NOT-WINNER` | `u110` | Caller is not the winner of this competition |
| `ERR-INVALID-PARAMS` | `u112` | One or more parameters failed validation |
| `ERR-ALREADY-JURY-MEMBER` | `u113` | Address is already a registered jury member |
| `ERR-MAX-JURY-REACHED` | `u114` | Competition has reached the maximum of 20 jury members |
| `ERR-BLOCK-NOT-REACHED` | `u116` | Required block height has not yet been reached |

---

## Constants and Limits

| Constant | Value | Description |
|---|---|---|
| `MAX-JURY-MEMBERS` | `20` | Maximum jury members per competition |
| `MAX-SUBMISSIONS` | `50` | Maximum submissions per competition |
| `MIN-ACTIVE-PERIOD` | `144` | Minimum submission window length in blocks (~1 day) |
| `MIN-VOTING-PERIOD` | `144` | Minimum voting window length in blocks (~1 day) |
| `MIN-SCORE` | `1` | Minimum valid score |
| `MAX-SCORE` | `100` | Maximum valid score |
| `CONTRACT-FEE-BPS` | `250` | Platform fee in basis points (2.5%) |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for test tooling)
- [Git](https://git-scm.com/)

### Install Clarinet

On macOS using Homebrew:

```bash
brew install clarinet
```

Using the install script (Linux and macOS):

```bash
curl -L https://install.deno.land | sh
deno install --allow-read --allow-write --allow-env --allow-net --allow-run \
  https://deno.land/x/clarinet/cli.ts -n clarinet
```

Or download the latest binary directly from the [Clarinet releases page](https://github.com/hirosystems/clarinet/releases).

### Clone the Repository

```bash
git clone https://github.com/your-org/canvas-jury.git
cd canvas-jury
```

### Initialize the Clarinet Project

If starting from scratch in an existing directory:

```bash
clarinet new canvas-jury
cd canvas-jury
```

Place `canvas-jury.clar` in the `contracts/` directory and register it in `Clarinet.toml`:

```toml
[contracts.canvas-jury]
path = "contracts/canvas-jury.clar"
clarity_version = 3
epoch = "3.1"
```

### Check the Contract

```bash
clarinet check
```

A successful check will report no errors or warnings. Resolve any issues before proceeding.

---

## Running Tests

Clarinet supports both the built-in REPL and Deno-based test suites.

### Interactive REPL

```bash
clarinet console
```

Inside the REPL you can call any public or read-only function directly:

```clarity
(contract-call? .canvas-jury create-competition
  "My First Competition"
  0x0000000000000000000000000000000000000000000000000000000000000001
  u1000000
  u100
  u300
  u500
  u2)
```

### Automated Test Suite

Place test files in the `tests/` directory following the Clarinet Deno testing conventions:

```bash
clarinet test
```

To run a specific test file:

```bash
clarinet test tests/canvas-jury_test.ts
```

---

## Deployment

### Testnet Deployment

1. Configure your testnet account in `settings/Testnet.toml`:

```toml
[network]
name = "testnet"

[accounts.deployer]
mnemonic = "your twenty four word seed phrase goes here"
```

2. Fund the deployer address with testnet STX from the [Stacks Testnet Faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

3. Deploy the contract:

```bash
clarinet deployments apply --testnet
```

Clarinet will broadcast the contract deployment transaction and return the transaction ID. Monitor the status on the [Stacks Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet Deployment

1. Configure your mainnet account in `settings/Mainnet.toml`:

```toml
[network]
name = "mainnet"

[accounts.deployer]
mnemonic = "your twenty four word seed phrase goes here"
```

2. Ensure the deployer address holds sufficient STX to cover transaction fees.

3. Deploy the contract:

```bash
clarinet deployments apply --mainnet
```

The deployer address becomes the initial `contract-owner` and will receive the 2.5% platform fee from all future prize claims. To transfer ownership after deployment, call `transfer-ownership` from the deployer address.

### Verifying Deployment

After deployment, confirm the contract is live by querying the read-only interface on the Stacks Explorer or via the Stacks API:

```bash
curl "https://api.mainnet.hiro.so/v2/contracts/call-read/<deployer-address>/canvas-jury/get-competition-count" \
  -X POST \
  -H "Content-Type: application/json" \
  -d '{"sender": "<deployer-address>", "arguments": []}'
```

---

## Security Considerations

- **Checks-Effects-Interactions** — `claim-prize` marks the prize as claimed in contract state before executing STX transfers, preventing re-entrancy.
- **One-vote enforcement** — the `votes` map is checked before recording any score; duplicate votes are rejected with `ERR-ALREADY-VOTED`.
- **Self-scoring prevention** — jury members are blocked from scoring their own submissions by an explicit principal equality check.
- **Block-height enforcement** — all time-sensitive transitions (submissions, voting, finalization) are gated on `stacks-block-height` rather than off-chain timestamps.
- **Immutable snapshot ledger** — the `score-snapshots` map uses an ever-increasing index and is never deleted, providing a permanent, auditable record of every vote cast.
- **Maximum submission cap** — `MAX-SUBMISSIONS` is set to 50 to match the fixed-length fold list used in `finalize-competition`; submissions beyond this limit are rejected. Deployers requiring larger competitions must adjust both the constant and the fold list together.
- **Off-chain content hashing** — design artefacts and metadata are stored off-chain; only their SHA-256 hashes are committed on-chain. Creators and artists are responsible for content availability (e.g., IPFS pinning).

---

## License

This project is released under the MIT License.