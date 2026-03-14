;; title: CanvasJury
;; version: 1.0.0
;; summary: Peer-judged design competitions with tamper-proof scoring rounds
;; description:
;;   CanvasJury hosts transparent, on-chain design competitions.
;;   Creators configure timed submission and voting windows.
;;   Approved jury members score each entry (1-100) during the voting
;;   round; every score is immortalised in an append-only snapshot ledger.
;;   After the voting window closes, anyone may call finalize-competition
;;   to determine the highest-scoring entry. The winner then claims the
;;   accumulated prize pool minus a small platform fee.

;; ============================================================
;; Constants
;; ============================================================

;; Competition lifecycle states
(define-constant STATE-DRAFT     u0)
(define-constant STATE-ACTIVE    u1)
(define-constant STATE-VOTING    u2)
(define-constant STATE-FINALIZED u3)
(define-constant STATE-CANCELLED u4)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-COMPETITION-NOT-FOUND (err u101))
(define-constant ERR-INVALID-STATE         (err u102))
(define-constant ERR-ALREADY-SUBMITTED     (err u103))
(define-constant ERR-SUBMISSION-NOT-FOUND  (err u104))
(define-constant ERR-ALREADY-VOTED         (err u105))
(define-constant ERR-NOT-JURY-MEMBER       (err u106))
(define-constant ERR-INVALID-SCORE         (err u107))
(define-constant ERR-COMPETITION-FULL      (err u108))
(define-constant ERR-PRIZE-ALREADY-CLAIMED (err u109))
(define-constant ERR-NOT-WINNER            (err u110))
(define-constant ERR-INVALID-PARAMS        (err u112))
(define-constant ERR-ALREADY-JURY-MEMBER   (err u113))
(define-constant ERR-MAX-JURY-REACHED      (err u114))
(define-constant ERR-BLOCK-NOT-REACHED     (err u116))

;; Score bounds (inclusive, 1-100)
(define-constant MAX-SCORE u100)
(define-constant MIN-SCORE u1)

;; Competition limits
(define-constant MAX-JURY-MEMBERS  u20)
(define-constant MAX-SUBMISSIONS   u50)  ;; per competition (drives fold list length)
(define-constant MIN-ACTIVE-PERIOD u144) ;; ~1 day at 10-min Stacks blocks
(define-constant MIN-VOTING-PERIOD u144)

;; Platform fee: 2.5% of prize pool (250 basis points)
(define-constant CONTRACT-FEE-BPS u250)

;; ============================================================
;; Data Variables
;; ============================================================

(define-data-var competition-nonce uint u0)
(define-data-var submission-nonce   uint u0)
(define-data-var contract-owner     principal tx-sender)

;; ============================================================
;; Data Maps
;; ============================================================

;; Core competition record
(define-map competitions
  { competition-id: uint }
  {
    title:                   (string-ascii 100),
    description-hash:        (buff 32),   ;; SHA-256 of the competition brief / IPFS CID
    creator:                 principal,
    entry-fee:               uint,        ;; microSTX (0 = free entry)
    prize-pool:              uint,        ;; accumulated microSTX held by contract
    status:                  uint,
    submission-start-block:  uint,
    submission-end-block:    uint,
    voting-end-block:        uint,
    submission-count:        uint,
    jury-count:              uint,
    winner-submission-id:    uint,        ;; 0 until finalized
    prize-claimed:           bool,
    min-jury-votes-required: uint         ;; minimum votes for a submission to qualify
  }
)

;; Individual design submission
(define-map submissions
  { submission-id: uint }
  {
    competition-id:     uint,
    artist:             principal,
    entry-hash:         (buff 32),  ;; hash of the design artefact (IPFS CID, etc.)
    metadata-hash:      (buff 32),  ;; hash of title, description, tags, etc.
    total-score:        uint,
    vote-count:         uint,
    submitted-at-block: uint
  }
)

;; Ordered index: competition + position -> submission-id
(define-map competition-submission-index
  { competition-id: uint, index: uint }
  { submission-id: uint }
)

;; Enforce one submission per artist per competition
(define-map artist-competition-submission
  { competition-id: uint, artist: principal }
  { submission-id: uint }
)

;; Individual jury vote per submission
(define-map votes
  { submission-id: uint, juror: principal }
  {
    score:          uint,       ;; score in range 1-100
    feedback-hash:  (buff 32),  ;; hash of written critique stored off-chain
    voted-at-block: uint
  }
)

;; Jury membership registry per competition
(define-map jury-members
  { competition-id: uint, juror: principal }
  { is-active: bool, joined-at-block: uint }
)

;; Tamper-proof scoring ledger: one immutable snapshot appended per vote
(define-map score-snapshots
  { submission-id: uint, snapshot-index: uint }
  {
    score-after-vote: uint,
    vote-count-after: uint,
    block-height:     uint,
    juror:            principal
  }
)

(define-map submission-snapshot-count
  { submission-id: uint }
  { count: uint }
)

;; ============================================================
;; Private Helpers
;; ============================================================

(define-private (is-contract-owner)
  (is-eq tx-sender (var-get contract-owner))
)

(define-private (is-jury-member (competition-id uint) (caller principal))
  (match (map-get? jury-members { competition-id: competition-id, juror: caller })
    entry (get is-active entry)
    false
  )
)

;; Average score scaled x100 for fixed-point precision.
;; Example: total=255 votes=3 returns 8500, meaning 85.00 out of 100.
(define-private (calculate-average-score (total uint) (count uint))
  (if (is-eq count u0)
    u0
    (/ (* total u100) count)
  )
)

;; Append an immutable snapshot entry after every score cast.
(define-private (record-score-snapshot
    (submission-id uint)
    (new-total     uint)
    (new-count     uint)
    (juror         principal))
  (let (
    (idx (default-to u0
           (get count (map-get? submission-snapshot-count { submission-id: submission-id }))))
  )
    (map-set score-snapshots
      { submission-id: submission-id, snapshot-index: idx }
      {
        score-after-vote: new-total,
        vote-count-after: new-count,
        block-height:     stacks-block-height,
        juror:            juror
      }
    )
    (map-set submission-snapshot-count
      { submission-id: submission-id }
      { count: (+ idx u1) }
    )
  )
)

;; Fold step used by finalize-competition to find the highest-scoring submission.
;; Accumulator: { comp-id, min-votes, best-id, best-score }
(define-private (find-winner-fold
    (index uint)
    (acc   { comp-id: uint, min-votes: uint, best-id: uint, best-score: uint }))
  (match (map-get? competition-submission-index
           { competition-id: (get comp-id acc), index: index })
    entry
    (match (map-get? submissions { submission-id: (get submission-id entry) })
      sub
      (let (
        (avg (calculate-average-score (get total-score sub) (get vote-count sub)))
      )
        ;; Update best only if submission meets the minimum-vote threshold
        ;; and beats the current leader on average score.
        (if (and (>= (get vote-count sub) (get min-votes acc))
                 (>  avg                  (get best-score acc)))
          (merge acc { best-id: (get submission-id entry), best-score: avg })
          acc
        )
      )
      acc  ;; submission data missing, skip
    )
    acc    ;; no submission at this index, skip
  )
)

;; ============================================================
;; Public Functions
;; ============================================================

;; --- Competition management ---

;; Create a new competition (starts in DRAFT state).
;; Parameters:
;;   title                   - human-readable name (max 100 chars)
;;   description-hash        - SHA-256 of the full brief stored off-chain
;;   entry-fee               - microSTX per submission (0 = free)
;;   submission-start-block  - block height when submissions open
;;   submission-end-block    - block height when submissions close
;;   voting-end-block        - block height when voting closes
;;   min-jury-votes-required - minimum votes a submission must receive to qualify
(define-public (create-competition
    (title                   (string-ascii 100))
    (description-hash        (buff 32))
    (entry-fee               uint)
    (submission-start-block  uint)
    (submission-end-block    uint)
    (voting-end-block        uint)
    (min-jury-votes-required uint))
  (let ((comp-id (+ (var-get competition-nonce) u1)))
    (asserts! (> (len title) u0)                                     ERR-INVALID-PARAMS)
    (asserts! (> submission-start-block stacks-block-height)                ERR-INVALID-PARAMS)
    (asserts! (> submission-end-block   submission-start-block)      ERR-INVALID-PARAMS)
    (asserts! (> voting-end-block       submission-end-block)        ERR-INVALID-PARAMS)
    (asserts! (>= (- submission-end-block submission-start-block)
                  MIN-ACTIVE-PERIOD)                                 ERR-INVALID-PARAMS)
    (asserts! (>= (- voting-end-block   submission-end-block)
                  MIN-VOTING-PERIOD)                                 ERR-INVALID-PARAMS)
    (asserts! (> min-jury-votes-required u0)                         ERR-INVALID-PARAMS)
    (asserts! (<= min-jury-votes-required MAX-JURY-MEMBERS)          ERR-INVALID-PARAMS)

    (map-set competitions { competition-id: comp-id }
      {
        title:                   title,
        description-hash:        description-hash,
        creator:                 tx-sender,
        entry-fee:               entry-fee,
        prize-pool:              u0,
        status:                  STATE-DRAFT,
        submission-start-block:  submission-start-block,
        submission-end-block:    submission-end-block,
        voting-end-block:        voting-end-block,
        submission-count:        u0,
        jury-count:              u0,
        winner-submission-id:    u0,
        prize-claimed:           false,
        min-jury-votes-required: min-jury-votes-required
      }
    )
    (var-set competition-nonce comp-id)
    (ok comp-id)
  )
)

;; Seed additional STX into the prize pool (allowed in DRAFT or ACTIVE; anyone may contribute).
(define-public (seed-prize-pool (competition-id uint) (amount uint))
  (let (
    (comp (unwrap! (map-get? competitions { competition-id: competition-id })
                   ERR-COMPETITION-NOT-FOUND))
  )
    (asserts! (> amount u0) ERR-INVALID-PARAMS)
    (asserts! (or (is-eq (get status comp) STATE-DRAFT)
                  (is-eq (get status comp) STATE-ACTIVE)) ERR-INVALID-STATE)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (map-set competitions { competition-id: competition-id }
      (merge comp { prize-pool: (+ (get prize-pool comp) amount) })
    )
    (ok true)
  )
)

;; Activate a competition: DRAFT -> ACTIVE.
;; Requires at least one jury member to already be registered.
(define-public (activate-competition (competition-id uint))
  (let (
    (comp (unwrap! (map-get? competitions { competition-id: competition-id })
                   ERR-COMPETITION-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get creator comp))  ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status comp) STATE-DRAFT) ERR-INVALID-STATE)
    (asserts! (> (get jury-count comp) u0)          ERR-INVALID-PARAMS)

    (map-set competitions { competition-id: competition-id }
      (merge comp { status: STATE-ACTIVE })
    )
    (ok true)
  )
)

;; Cancel a competition before voting begins (creator only).
(define-public (cancel-competition (competition-id uint))
  (let (
    (comp (unwrap! (map-get? competitions { competition-id: competition-id })
                   ERR-COMPETITION-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get creator comp)) ERR-NOT-AUTHORIZED)
    (asserts! (or (is-eq (get status comp) STATE-DRAFT)
                  (is-eq (get status comp) STATE-ACTIVE)) ERR-INVALID-STATE)

    (map-set competitions { competition-id: competition-id }
      (merge comp { status: STATE-CANCELLED })
    )
    (ok true)
  )
)

;; --- Jury management ---

;; Add an approved jury member (creator only; allowed in DRAFT or ACTIVE).
(define-public (add-jury-member (competition-id uint) (juror principal))
  (let (
    (comp (unwrap! (map-get? competitions { competition-id: competition-id })
                   ERR-COMPETITION-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get creator comp)) ERR-NOT-AUTHORIZED)
    (asserts! (or (is-eq (get status comp) STATE-DRAFT)
                  (is-eq (get status comp) STATE-ACTIVE)) ERR-INVALID-STATE)
    (asserts! (< (get jury-count comp) MAX-JURY-MEMBERS)   ERR-MAX-JURY-REACHED)
    (asserts! (not (is-jury-member competition-id juror))  ERR-ALREADY-JURY-MEMBER)

    (map-set jury-members
      { competition-id: competition-id, juror: juror }
      { is-active: true, joined-at-block: stacks-block-height }
    )
    (map-set competitions { competition-id: competition-id }
      (merge comp { jury-count: (+ (get jury-count comp) u1) })
    )
    (ok true)
  )
)

;; Remove a jury member before the competition is finalized (creator only).
(define-public (remove-jury-member (competition-id uint) (juror principal))
  (let (
    (comp (unwrap! (map-get? competitions { competition-id: competition-id })
                   ERR-COMPETITION-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get creator comp))            ERR-NOT-AUTHORIZED)
    (asserts! (not (is-eq (get status comp) STATE-FINALIZED)) ERR-INVALID-STATE)
    (asserts! (not (is-eq (get status comp) STATE-CANCELLED)) ERR-INVALID-STATE)
    (asserts! (is-jury-member competition-id juror)           ERR-NOT-JURY-MEMBER)

    (map-set jury-members
      { competition-id: competition-id, juror: juror }
      { is-active: false, joined-at-block: stacks-block-height }
    )
    (map-set competitions { competition-id: competition-id }
      (merge comp { jury-count: (- (get jury-count comp) u1) })
    )
    (ok true)
  )
)

;; --- Submissions ---

;; Submit a design entry - one entry per artist per competition.
;; If entry-fee > 0 the required STX is transferred to the contract and
;; added to the prize pool automatically.
(define-public (submit-entry
    (competition-id uint)
    (entry-hash     (buff 32))
    (metadata-hash  (buff 32)))
  (let (
    (comp       (unwrap! (map-get? competitions { competition-id: competition-id })
                         ERR-COMPETITION-NOT-FOUND))
    (sub-id     (+ (var-get submission-nonce) u1))
    (sub-count  (get submission-count comp))
    (entry-fee  (get entry-fee comp))
  )
    (asserts! (is-eq (get status comp) STATE-ACTIVE)                              ERR-INVALID-STATE)
    (asserts! (>= stacks-block-height (get submission-start-block comp))                 ERR-BLOCK-NOT-REACHED)
    (asserts! (<  stacks-block-height (get submission-end-block comp))                   ERR-INVALID-STATE)
    (asserts! (< sub-count MAX-SUBMISSIONS)                                       ERR-COMPETITION-FULL)
    (asserts! (is-none (map-get? artist-competition-submission
                         { competition-id: competition-id, artist: tx-sender }))  ERR-ALREADY-SUBMITTED)

    ;; Collect entry fee when non-zero
    (if (> entry-fee u0)
      (try! (stx-transfer? entry-fee tx-sender (as-contract tx-sender)))
      true
    )

    ;; Store submission record
    (map-set submissions { submission-id: sub-id }
      {
        competition-id:     competition-id,
        artist:             tx-sender,
        entry-hash:         entry-hash,
        metadata-hash:      metadata-hash,
        total-score:        u0,
        vote-count:         u0,
        submitted-at-block: stacks-block-height
      }
    )

    ;; Index submission under competition for the winner-scan fold
    (map-set competition-submission-index
      { competition-id: competition-id, index: sub-count }
      { submission-id: sub-id }
    )

    ;; Enforce one-submission-per-artist constraint
    (map-set artist-competition-submission
      { competition-id: competition-id, artist: tx-sender }
      { submission-id: sub-id }
    )

    ;; Update competition: bump submission count, grow prize pool if fee was paid
    (map-set competitions { competition-id: competition-id }
      (merge comp {
        submission-count: (+ sub-count u1),
        prize-pool:       (if (> entry-fee u0)
                            (+ (get prize-pool comp) entry-fee)
                            (get prize-pool comp))
      })
    )

    (var-set submission-nonce sub-id)
    (ok sub-id)
  )
)

;; --- Voting round ---

;; Open the scoring round: ACTIVE -> VOTING.
;; Creator calls this after the submission window has closed.
(define-public (open-voting (competition-id uint))
  (let (
    (comp (unwrap! (map-get? competitions { competition-id: competition-id })
                   ERR-COMPETITION-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get creator comp))              ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status comp) STATE-ACTIVE)            ERR-INVALID-STATE)
    (asserts! (>= stacks-block-height (get submission-end-block comp)) ERR-BLOCK-NOT-REACHED)
    (asserts! (> (get submission-count comp) u0)                ERR-INVALID-PARAMS)

    (map-set competitions { competition-id: competition-id }
      (merge comp { status: STATE-VOTING })
    )
    (ok true)
  )
)

;; Score a submission during the voting round.
;; Each jury member may score any submission (except their own) exactly once.
;; Every vote appends a tamper-proof snapshot to the scoring ledger.
(define-public (score-submission
    (submission-id uint)
    (score         uint)
    (feedback-hash (buff 32)))
  (let (
    (sub            (unwrap! (map-get? submissions { submission-id: submission-id })
                             ERR-SUBMISSION-NOT-FOUND))
    (competition-id (get competition-id sub))
    (comp           (unwrap! (map-get? competitions { competition-id: competition-id })
                             ERR-COMPETITION-NOT-FOUND))
    (new-total      (+ (get total-score sub) score))
    (new-count      (+ (get vote-count  sub) u1))
  )
    (asserts! (is-eq (get status comp) STATE-VOTING)           ERR-INVALID-STATE)
    (asserts! (< stacks-block-height (get voting-end-block comp))     ERR-INVALID-STATE)
    (asserts! (is-jury-member competition-id tx-sender)        ERR-NOT-JURY-MEMBER)
    (asserts! (and (>= score MIN-SCORE) (<= score MAX-SCORE))  ERR-INVALID-SCORE)
    (asserts! (is-none (map-get? votes
                         { submission-id: submission-id, juror: tx-sender })) ERR-ALREADY-VOTED)
    ;; Jurors may not score their own entry
    (asserts! (not (is-eq tx-sender (get artist sub)))         ERR-NOT-AUTHORIZED)

    ;; Persist the vote
    (map-set votes
      { submission-id: submission-id, juror: tx-sender }
      { score: score, feedback-hash: feedback-hash, voted-at-block: stacks-block-height }
    )

    ;; Update running totals on the submission
    (map-set submissions { submission-id: submission-id }
      (merge sub { total-score: new-total, vote-count: new-count })
    )

    ;; Append tamper-proof snapshot (immutable audit trail)
    (record-score-snapshot submission-id new-total new-count tx-sender)

    (ok true)
  )
)

;; Finalize the competition after the voting window closes.
;; Permissionless: anyone may call once block-height >= voting-end-block.
;; Scans all submissions (up to MAX-SUBMISSIONS) via fold and elects the
;; entry with the highest average score that meets the minimum-vote threshold.
;; Returns the winning submission-id (0 if no qualifying entry was found).
(define-public (finalize-competition (competition-id uint))
  (let (
    (comp   (unwrap! (map-get? competitions { competition-id: competition-id })
                     ERR-COMPETITION-NOT-FOUND))
    (result (fold find-winner-fold
              (list u0  u1  u2  u3  u4  u5  u6  u7  u8  u9
                    u10 u11 u12 u13 u14 u15 u16 u17 u18 u19
                    u20 u21 u22 u23 u24 u25 u26 u27 u28 u29
                    u30 u31 u32 u33 u34 u35 u36 u37 u38 u39
                    u40 u41 u42 u43 u44 u45 u46 u47 u48 u49)
              {
                comp-id:    competition-id,
                min-votes:  (get min-jury-votes-required comp),
                best-id:    u0,
                best-score: u0
              }))
  )
    (asserts! (is-eq (get status comp) STATE-VOTING)        ERR-INVALID-STATE)
    (asserts! (>= stacks-block-height (get voting-end-block comp)) ERR-BLOCK-NOT-REACHED)

    (map-set competitions { competition-id: competition-id }
      (merge comp {
        status:               STATE-FINALIZED,
        winner-submission-id: (get best-id result)
      })
    )
    (ok (get best-id result))
  )
)

;; Winner claims the accumulated prize pool minus the 2.5% platform fee.
;; Must be called by the winning artist.
(define-public (claim-prize (competition-id uint))
  (let (
    (comp      (unwrap! (map-get? competitions { competition-id: competition-id })
                        ERR-COMPETITION-NOT-FOUND))
    (winner-id (get winner-submission-id comp))
  )
    (asserts! (is-eq (get status comp) STATE-FINALIZED) ERR-INVALID-STATE)
    (asserts! (not (get prize-claimed comp))            ERR-PRIZE-ALREADY-CLAIMED)
    (asserts! (> winner-id u0)                          ERR-NOT-WINNER)

    (let (
      (winning-sub (unwrap! (map-get? submissions { submission-id: winner-id })
                            ERR-SUBMISSION-NOT-FOUND))
    )
      (asserts! (is-eq tx-sender (get artist winning-sub)) ERR-NOT-WINNER)

      (let (
        (pool         (get prize-pool comp))
        (platform-fee (/ (* pool CONTRACT-FEE-BPS) u10000))
        (payout       (- pool platform-fee))
        (artist       (get artist winning-sub))
      )
        ;; Mark claimed before transfers (checks-effects-interactions pattern)
        (map-set competitions { competition-id: competition-id }
          (merge comp { prize-claimed: true })
        )

        ;; Transfer winner payout from contract to artist
        (if (> payout u0)
          (try! (as-contract (stx-transfer? payout tx-sender artist)))
          true
        )

        ;; Transfer platform fee from contract to contract owner
        (if (> platform-fee u0)
          (try! (as-contract (stx-transfer? platform-fee tx-sender (var-get contract-owner))))
          true
        )

        (ok payout)
      )
    )
  )
)

;; Transfer contract ownership (contract owner only).
(define-public (transfer-ownership (new-owner principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set contract-owner new-owner)
    (ok true)
  )
)

;; ============================================================
;; Read-Only Functions
;; ============================================================

;; Full competition record (none if not found)
(define-read-only (get-competition (competition-id uint))
  (map-get? competitions { competition-id: competition-id })
)

;; Full submission record (none if not found)
(define-read-only (get-submission (submission-id uint))
  (map-get? submissions { submission-id: submission-id })
)

;; Vote cast by a specific juror on a specific submission
(define-read-only (get-vote (submission-id uint) (juror principal))
  (map-get? votes { submission-id: submission-id, juror: juror })
)

;; Jury membership status for a given competition and address
(define-read-only (get-jury-member-status (competition-id uint) (juror principal))
  (map-get? jury-members { competition-id: competition-id, juror: juror })
)

;; Submission-id that an artist entered for a given competition
(define-read-only (get-artist-submission (competition-id uint) (artist principal))
  (map-get? artist-competition-submission { competition-id: competition-id, artist: artist })
)

;; A specific tamper-proof scoring snapshot
(define-read-only (get-score-snapshot (submission-id uint) (snapshot-index uint))
  (map-get? score-snapshots { submission-id: submission-id, snapshot-index: snapshot-index })
)

;; Total number of snapshots recorded for a submission (equals total votes received)
(define-read-only (get-submission-snapshot-count (submission-id uint))
  (default-to u0 (get count (map-get? submission-snapshot-count { submission-id: submission-id })))
)

;; Submission-id stored at a given competition index (for enumeration)
(define-read-only (get-competition-submission-at-index (competition-id uint) (index uint))
  (map-get? competition-submission-index { competition-id: competition-id, index: index })
)

;; Average score for a submission scaled x100.
;; Example: 8750 means an average score of 87.50 out of 100.
(define-read-only (get-submission-average-score (submission-id uint))
  (match (map-get? submissions { submission-id: submission-id })
    sub (calculate-average-score (get total-score sub) (get vote-count sub))
    u0
  )
)

;; Current contract owner
(define-read-only (get-contract-owner)
  (var-get contract-owner)
)

;; Total number of competitions ever created
(define-read-only (get-competition-count)
  (var-get competition-nonce)
)

;; Total number of submissions ever made across all competitions
(define-read-only (get-submission-count-total)
  (var-get submission-nonce)
)
