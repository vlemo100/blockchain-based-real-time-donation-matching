;; Matching Pool Smart Contract
;; Smart contract for corporations to match donations proportionally

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-found (err u201))
(define-constant err-insufficient-funds (err u202))
(define-constant err-unauthorized (err u203))
(define-constant err-invalid-ratio (err u204))
(define-constant err-pool-inactive (err u205))
(define-constant err-invalid-amount (err u206))

;; Data variables
(define-data-var next-pool-id uint u1)
(define-data-var total-pools uint u0)
(define-data-var total-matched-amount uint u0)

;; Pool status constants
(define-constant pool-status-active u1)
(define-constant pool-status-paused u2)
(define-constant pool-status-depleted u3)
(define-constant pool-status-closed u4)

;; Matching pool data structure
(define-map matching-pools
  uint
  {
    pool-id: uint,
    sponsor: principal,
    pool-name: (string-ascii 100),
    total-funds: uint,
    available-funds: uint,
    matched-amount: uint,
    matching-ratio-numerator: uint,
    matching-ratio-denominator: uint,
    target-causes: (list 10 (string-ascii 100)),
    min-donation: uint,
    max-donation: uint,
    status: uint,
    created-at: uint,
    expires-at: (optional uint)
  }
)

;; Pool sponsor statistics
(define-map sponsor-stats
  principal
  {
    total-contributed: uint,
    total-matched: uint,
    pools-created: uint,
    active-pools: uint,
    last-activity: uint
  }
)

;; Matching history
(define-map matching-history
  uint
  {
    match-id: uint,
    pool-id: uint,
    donation-id: uint,
    original-amount: uint,
    matched-amount: uint,
    beneficiary: principal,
    cause: (string-ascii 100),
    timestamp: uint
  }
)

;; Pool-specific cause matching
(define-map pool-cause-stats
  { pool-id: uint, cause: (string-ascii 100) }
  {
    total-matched: uint,
    match-count: uint,
    last-match: uint
  }
)

;; Authorized pool managers
(define-map pool-managers
  { pool-id: uint, manager: principal }
  bool
)

;; Pool contribution limits
(define-map pool-limits
  uint
  {
    daily-limit: uint,
    daily-used: uint,
    last-reset: uint,
    lifetime-limit: uint,
    lifetime-used: uint
  }
)

;; Data variable for matching history ID
(define-data-var next-match-id uint u1)

;; Public functions

;; Create a new matching pool
(define-public (create-matching-pool
  (pool-name (string-ascii 100))
  (initial-funds uint)
  (matching-ratio-numerator uint)
  (matching-ratio-denominator uint)
  (target-causes (list 10 (string-ascii 100)))
  (min-donation uint)
  (max-donation uint)
  (expires-at (optional uint))
)
  (let
    (
      (pool-id (var-get next-pool-id))
      (sponsor tx-sender)
      (current-block stacks-block-height)
    )
    (begin
      ;; Validate inputs
      (asserts! (> initial-funds u0) err-invalid-amount)
      (asserts! (> matching-ratio-numerator u0) err-invalid-ratio)
      (asserts! (> matching-ratio-denominator u0) err-invalid-ratio)
      (asserts! (>= max-donation min-donation) err-invalid-amount)
      
      ;; Transfer initial funds to contract
      (try! (stx-transfer? initial-funds sponsor (as-contract tx-sender)))
      
      ;; Create pool entry
      (map-set matching-pools pool-id {
        pool-id: pool-id,
        sponsor: sponsor,
        pool-name: pool-name,
        total-funds: initial-funds,
        available-funds: initial-funds,
        matched-amount: u0,
        matching-ratio-numerator: matching-ratio-numerator,
        matching-ratio-denominator: matching-ratio-denominator,
        target-causes: target-causes,
        min-donation: min-donation,
        max-donation: max-donation,
        status: pool-status-active,
        created-at: current-block,
        expires-at: expires-at
      })
      
      ;; Update sponsor statistics
      (let
        (
          (current-stats (default-to 
            { total-contributed: u0, total-matched: u0, pools-created: u0, active-pools: u0, last-activity: u0 }
            (map-get? sponsor-stats sponsor)
          ))
        )
        (map-set sponsor-stats sponsor {
          total-contributed: (+ (get total-contributed current-stats) initial-funds),
          total-matched: (get total-matched current-stats),
          pools-created: (+ (get pools-created current-stats) u1),
          active-pools: (+ (get active-pools current-stats) u1),
          last-activity: current-block
        })
      )
      
      ;; Initialize pool limits
      (map-set pool-limits pool-id {
        daily-limit: max-donation,
        daily-used: u0,
        last-reset: current-block,
        lifetime-limit: initial-funds,
        lifetime-used: u0
      })
      
      ;; Update global counters
      (var-set next-pool-id (+ pool-id u1))
      (var-set total-pools (+ (var-get total-pools) u1))
      
      (ok pool-id)
    )
  )
)

;; Add funds to existing pool
(define-public (add-pool-funds (pool-id uint) (amount uint))
  (let
    (
      (pool-data (unwrap! (map-get? matching-pools pool-id) err-not-found))
    )
    (begin
      ;; Check authorization
      (asserts! (is-eq tx-sender (get sponsor pool-data)) err-unauthorized)
      (asserts! (> amount u0) err-invalid-amount)
      
      ;; Transfer funds to contract
      (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
      
      ;; Update pool data
      (map-set matching-pools pool-id
        (merge pool-data {
          total-funds: (+ (get total-funds pool-data) amount),
          available-funds: (+ (get available-funds pool-data) amount)
        })
      )
      
      ;; Update sponsor stats
      (match (map-get? sponsor-stats tx-sender)
        current-stats
          (map-set sponsor-stats tx-sender
            (merge current-stats {
              total-contributed: (+ (get total-contributed current-stats) amount),
              last-activity: stacks-block-height
            })
          )
        ;; This shouldn't happen as stats should exist from pool creation
        true
      )
      
      (ok true)
    )
  )
)

;; Process donation matching
(define-public (process-donation-matching
  (pool-id uint)
  (donation-id uint)
  (donation-amount uint)
  (beneficiary principal)
  (cause (string-ascii 100))
)
  (let
    (
      (pool-data (unwrap! (map-get? matching-pools pool-id) err-not-found))
      (matching-amount (calculate-matching-amount pool-id donation-amount))
      (match-id (var-get next-match-id))
      (current-block stacks-block-height)
    )
    (begin
      ;; Validate pool status and funds
      (asserts! (is-eq (get status pool-data) pool-status-active) err-pool-inactive)
      (asserts! (>= (get available-funds pool-data) matching-amount) err-insufficient-funds)
      (asserts! (>= donation-amount (get min-donation pool-data)) err-invalid-amount)
      (asserts! (<= donation-amount (get max-donation pool-data)) err-invalid-amount)
      
      ;; Check if cause is supported
      (asserts! (is-supported-cause pool-id cause) err-unauthorized)
      
      ;; Check pool expiry
      (match (get expires-at pool-data)
        expiry-block (asserts! (< current-block expiry-block) err-pool-inactive)
        true
      )
      
      ;; Update pool funds
      (map-set matching-pools pool-id
        (merge pool-data {
          available-funds: (- (get available-funds pool-data) matching-amount),
          matched-amount: (+ (get matched-amount pool-data) matching-amount)
        })
      )
      
      ;; Record matching history
      (map-set matching-history match-id {
        match-id: match-id,
        pool-id: pool-id,
        donation-id: donation-id,
        original-amount: donation-amount,
        matched-amount: matching-amount,
        beneficiary: beneficiary,
        cause: cause,
        timestamp: current-block
      })
      
      ;; Update cause-specific stats for this pool
      (let
        (
          (cause-key { pool-id: pool-id, cause: cause })
          (current-cause-stats (default-to 
            { total-matched: u0, match-count: u0, last-match: u0 }
            (map-get? pool-cause-stats cause-key)
          ))
        )
        (map-set pool-cause-stats cause-key {
          total-matched: (+ (get total-matched current-cause-stats) matching-amount),
          match-count: (+ (get match-count current-cause-stats) u1),
          last-match: current-block
        })
      )
      
      ;; Update sponsor stats
      (match (map-get? sponsor-stats (get sponsor pool-data))
        sponsor-data
          (map-set sponsor-stats (get sponsor pool-data)
            (merge sponsor-data {
              total-matched: (+ (get total-matched sponsor-data) matching-amount),
              last-activity: current-block
            })
          )
        true
      )
      
      ;; Update global matched amount
      (var-set total-matched-amount (+ (var-get total-matched-amount) matching-amount))
      (var-set next-match-id (+ match-id u1))
      
      (ok {
        match-id: match-id,
        matched-amount: matching-amount,
        remaining-funds: (- (get available-funds pool-data) matching-amount)
      })
    )
  )
)

;; Withdraw matched funds to beneficiary
(define-public (withdraw-matched-funds (match-id uint))
  (let
    (
      (match-data (unwrap! (map-get? matching-history match-id) err-not-found))
    )
    (begin
      ;; Only contract owner can execute withdrawals
      (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
      
      ;; Transfer matched amount to beneficiary
      (try! (as-contract (stx-transfer? 
        (get matched-amount match-data) 
        tx-sender 
        (get beneficiary match-data)
      )))
      
      (ok (get matched-amount match-data))
    )
  )
)

;; Update pool status
(define-public (update-pool-status (pool-id uint) (new-status uint))
  (let
    (
      (pool-data (unwrap! (map-get? matching-pools pool-id) err-not-found))
    )
    (begin
      ;; Check authorization
      (asserts! (or 
        (is-eq tx-sender (get sponsor pool-data))
        (is-eq tx-sender contract-owner)
      ) err-unauthorized)
      
      ;; Update pool status
      (map-set matching-pools pool-id
        (merge pool-data { status: new-status })
      )
      
      ;; Update sponsor active pools count if closing
      (if (is-eq new-status pool-status-closed)
        (match (map-get? sponsor-stats (get sponsor pool-data))
          sponsor-data
            (map-set sponsor-stats (get sponsor pool-data)
              (merge sponsor-data {
                active-pools: (if (> (get active-pools sponsor-data) u0)
                                (- (get active-pools sponsor-data) u1)
                                u0)
              })
            )
          true
        )
        true
      )
      
      (ok true)
    )
  )
)

;; Add pool manager
(define-public (add-pool-manager (pool-id uint) (manager principal))
  (let
    (
      (pool-data (unwrap! (map-get? matching-pools pool-id) err-not-found))
    )
    (begin
      ;; Only pool sponsor can add managers
      (asserts! (is-eq tx-sender (get sponsor pool-data)) err-unauthorized)
      
      (map-set pool-managers { pool-id: pool-id, manager: manager } true)
      
      (ok true)
    )
  )
)

;; Update matching ratio
(define-public (update-matching-ratio
  (pool-id uint)
  (new-numerator uint)
  (new-denominator uint)
)
  (let
    (
      (pool-data (unwrap! (map-get? matching-pools pool-id) err-not-found))
    )
    (begin
      ;; Check authorization
      (asserts! (is-eq tx-sender (get sponsor pool-data)) err-unauthorized)
      (asserts! (> new-numerator u0) err-invalid-ratio)
      (asserts! (> new-denominator u0) err-invalid-ratio)
      
      ;; Update matching ratio
      (map-set matching-pools pool-id
        (merge pool-data {
          matching-ratio-numerator: new-numerator,
          matching-ratio-denominator: new-denominator
        })
      )
      
      (ok true)
    )
  )
)

;; Read-only functions

;; Get pool details
(define-read-only (get-pool (pool-id uint))
  (map-get? matching-pools pool-id)
)

;; Get sponsor statistics
(define-read-only (get-sponsor-stats (sponsor principal))
  (map-get? sponsor-stats sponsor)
)

;; Get matching history entry
(define-read-only (get-matching-history (match-id uint))
  (map-get? matching-history match-id)
)

;; Get pool cause statistics
(define-read-only (get-pool-cause-stats (pool-id uint) (cause (string-ascii 100)))
  (map-get? pool-cause-stats { pool-id: pool-id, cause: cause })
)

;; Calculate matching amount for donation
(define-read-only (calculate-matching-amount (pool-id uint) (donation-amount uint))
  (match (map-get? matching-pools pool-id)
    pool-data
      (let
        (
          (numerator (get matching-ratio-numerator pool-data))
          (denominator (get matching-ratio-denominator pool-data))
          (calculated-match (/ (* donation-amount numerator) denominator))
          (available-funds (get available-funds pool-data))
        )
        (if (<= calculated-match available-funds)
          calculated-match
          available-funds
        )
      )
    u0
  )
)

;; Check if cause is supported by pool
(define-read-only (is-supported-cause (pool-id uint) (cause (string-ascii 100)))
  (match (map-get? matching-pools pool-id)
    pool-data
      (let
        (
          (target-causes (get target-causes pool-data))
        )
        (or 
          (is-eq (len target-causes) u0)  ;; Empty list means all causes supported
          (is-some (index-of target-causes cause))
        )
      )
    false
  )
)

;; Check if principal is pool manager
(define-read-only (is-pool-manager (pool-id uint) (manager principal))
  (default-to false (map-get? pool-managers { pool-id: pool-id, manager: manager }))
)

;; Get pool limits
(define-read-only (get-pool-limits (pool-id uint))
  (map-get? pool-limits pool-id)
)

;; Get total pools
(define-read-only (get-total-pools)
  (var-get total-pools)
)

;; Get total matched amount
(define-read-only (get-total-matched-amount)
  (var-get total-matched-amount)
)

;; Get next pool ID
(define-read-only (get-next-pool-id)
  (var-get next-pool-id)
)

;; Get next match ID
(define-read-only (get-next-match-id)
  (var-get next-match-id)
)

;; Check if pool exists
(define-read-only (pool-exists (pool-id uint))
  (is-some (map-get? matching-pools pool-id))
)

;; Get contract balance
(define-read-only (get-contract-balance)
  (stx-get-balance (as-contract tx-sender))
)

;; Get contract owner
(define-read-only (get-contract-owner)
  contract-owner
)

