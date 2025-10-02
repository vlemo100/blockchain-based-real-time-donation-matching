;; Donation Registry Smart Contract
;; Smart contract to log donations in real time

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-invalid-amount (err u102))
(define-constant err-unauthorized (err u103))
(define-constant err-donation-processed (err u104))
(define-constant err-insufficient-funds (err u105))

;; Data variables
(define-data-var next-donation-id uint u1)
(define-data-var total-donations uint u0)
(define-data-var total-donation-amount uint u0)

;; Donation status constants
(define-constant donation-status-pending u1)
(define-constant donation-status-matched u2)
(define-constant donation-status-distributed u3)
(define-constant donation-status-cancelled u4)

;; Donation data structure
(define-map donations
  uint
  {
    donation-id: uint,
    donor: principal,
    beneficiary: principal,
    amount: uint,
    cause: (string-ascii 100),
    message: (string-ascii 500),
    timestamp: uint,
    status: uint,
    matched-amount: uint,
    matching-pool-id: (optional uint),
    anonymous: bool
  }
)

;; Donor statistics
(define-map donor-stats
  principal
  {
    total-donated: uint,
    donation-count: uint,
    last-donation: uint,
    preferred-causes: (list 10 (string-ascii 100))
  }
)

;; Beneficiary statistics  
(define-map beneficiary-stats
  principal
  {
    total-received: uint,
    donation-count: uint,
    last-received: uint,
    verified: bool,
    cause-category: (string-ascii 100)
  }
)

;; Cause tracking
(define-map cause-totals
  (string-ascii 100)
  {
    total-amount: uint,
    donation-count: uint,
    active-campaigns: uint
  }
)

;; Donation lists by donor
(define-map donor-donations
  principal
  (list 100 uint)
)

;; Donation lists by beneficiary
(define-map beneficiary-donations
  principal
  (list 100 uint)
)

;; Verified beneficiaries
(define-map verified-beneficiaries
  principal
  {
    verified: bool,
    verification-date: uint,
    verifier: principal,
    description: (string-ascii 500)
  }
)

;; Anonymous donation mapping
(define-map anonymous-donations
  uint
  bool
)

;; Public functions

;; Make a donation
(define-public (make-donation
  (beneficiary principal)
  (amount uint)
  (cause (string-ascii 100))
  (message (string-ascii 500))
  (anonymous bool)
)
  (let
    (
      (donation-id (var-get next-donation-id))
      (current-block stacks-block-height)
      (donor tx-sender)
    )
    (begin
      ;; Validate inputs
      (asserts! (> amount u0) err-invalid-amount)
      (asserts! (not (is-eq donor beneficiary)) err-unauthorized)
      
      ;; Transfer funds to contract
      (try! (stx-transfer? amount donor (as-contract tx-sender)))
      
      ;; Create donation entry
      (map-set donations donation-id {
        donation-id: donation-id,
        donor: donor,
        beneficiary: beneficiary,
        amount: amount,
        cause: cause,
        message: message,
        timestamp: current-block,
        status: donation-status-pending,
        matched-amount: u0,
        matching-pool-id: none,
        anonymous: anonymous
      })
      
      ;; Update donor statistics
      (let
        (
          (current-stats (default-to 
            { total-donated: u0, donation-count: u0, last-donation: u0, preferred-causes: (list) }
            (map-get? donor-stats donor)
          ))
        )
        (map-set donor-stats donor {
          total-donated: (+ (get total-donated current-stats) amount),
          donation-count: (+ (get donation-count current-stats) u1),
          last-donation: current-block,
          preferred-causes: (get preferred-causes current-stats)
        })
      )
      
      ;; Update beneficiary statistics
      (let
        (
          (current-stats (default-to 
            { total-received: u0, donation-count: u0, last-received: u0, verified: false, cause-category: cause }
            (map-get? beneficiary-stats beneficiary)
          ))
        )
        (map-set beneficiary-stats beneficiary {
          total-received: (+ (get total-received current-stats) amount),
          donation-count: (+ (get donation-count current-stats) u1),
          last-received: current-block,
          verified: (get verified current-stats),
          cause-category: (get cause-category current-stats)
        })
      )
      
      ;; Update cause totals
      (let
        (
          (current-totals (default-to 
            { total-amount: u0, donation-count: u0, active-campaigns: u0 }
            (map-get? cause-totals cause)
          ))
        )
        (map-set cause-totals cause {
          total-amount: (+ (get total-amount current-totals) amount),
          donation-count: (+ (get donation-count current-totals) u1),
          active-campaigns: (get active-campaigns current-totals)
        })
      )
      
      ;; Update donor donation list
      (map-set donor-donations donor
        (unwrap! (as-max-len?
          (append (default-to (list) (map-get? donor-donations donor)) donation-id)
          u100
        ) err-invalid-amount)
      )
      
      ;; Update beneficiary donation list
      (map-set beneficiary-donations beneficiary
        (unwrap! (as-max-len?
          (append (default-to (list) (map-get? beneficiary-donations beneficiary)) donation-id)
          u100
        ) err-invalid-amount)
      )
      
      ;; Handle anonymous donations
      (if anonymous
        (map-set anonymous-donations donation-id true)
        true
      )
      
      ;; Update global counters
      (var-set next-donation-id (+ donation-id u1))
      (var-set total-donations (+ (var-get total-donations) u1))
      (var-set total-donation-amount (+ (var-get total-donation-amount) amount))
      
      (ok donation-id)
    )
  )
)

;; Update donation status (for matching and distribution)
(define-public (update-donation-status
  (donation-id uint)
  (new-status uint)
  (matched-amount uint)
  (matching-pool-id (optional uint))
)
  (let
    (
      (donation-data (unwrap! (map-get? donations donation-id) err-not-found))
    )
    (begin
      ;; Only contract owner or matching pool can update status
      (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
      
      ;; Update donation entry
      (map-set donations donation-id
        (merge donation-data {
          status: new-status,
          matched-amount: matched-amount,
          matching-pool-id: matching-pool-id
        })
      )
      
      (ok true)
    )
  )
)

;; Distribute donation to beneficiary
(define-public (distribute-donation (donation-id uint))
  (let
    (
      (donation-data (unwrap! (map-get? donations donation-id) err-not-found))
      (total-amount (+ (get amount donation-data) (get matched-amount donation-data)))
    )
    (begin
      ;; Check authorization and status
      (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
      (asserts! (is-eq (get status donation-data) donation-status-matched) err-unauthorized)
      
      ;; Transfer total amount to beneficiary
      (try! (as-contract (stx-transfer? total-amount tx-sender (get beneficiary donation-data))))
      
      ;; Update status to distributed
      (map-set donations donation-id
        (merge donation-data { status: donation-status-distributed })
      )
      
      (ok total-amount)
    )
  )
)

;; Cancel donation (only if not yet matched)
(define-public (cancel-donation (donation-id uint))
  (let
    (
      (donation-data (unwrap! (map-get? donations donation-id) err-not-found))
    )
    (begin
      ;; Only donor can cancel their own donation
      (asserts! (is-eq tx-sender (get donor donation-data)) err-unauthorized)
      (asserts! (is-eq (get status donation-data) donation-status-pending) err-donation-processed)
      
      ;; Refund donation amount to donor
      (try! (as-contract (stx-transfer? (get amount donation-data) tx-sender (get donor donation-data))))
      
      ;; Update status to cancelled
      (map-set donations donation-id
        (merge donation-data { status: donation-status-cancelled })
      )
      
      (ok true)
    )
  )
)

;; Verify beneficiary
(define-public (verify-beneficiary
  (beneficiary principal)
  (description (string-ascii 500))
)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    
    (map-set verified-beneficiaries beneficiary {
      verified: true,
      verification-date: stacks-block-height,
      verifier: tx-sender,
      description: description
    })
    
    ;; Update beneficiary stats
    (match (map-get? beneficiary-stats beneficiary)
      current-stats
        (map-set beneficiary-stats beneficiary
          (merge current-stats { verified: true })
        )
      ;; If no stats exist, create basic entry
      (map-set beneficiary-stats beneficiary {
        total-received: u0,
        donation-count: u0,
        last-received: u0,
        verified: true,
        cause-category: "general"
      })
    )
    
    (ok true)
  )
)

;; Add preferred cause for donor
(define-public (add-preferred-cause (cause (string-ascii 100)))
  (let
    (
      (current-stats (default-to 
        { total-donated: u0, donation-count: u0, last-donation: u0, preferred-causes: (list) }
        (map-get? donor-stats tx-sender)
      ))
      (current-causes (get preferred-causes current-stats))
    )
    (begin
      (map-set donor-stats tx-sender
        (merge current-stats {
          preferred-causes: (unwrap! (as-max-len?
            (append current-causes cause)
            u10
          ) err-invalid-amount)
        })
      )
      
      (ok true)
    )
  )
)

;; Read-only functions

;; Get donation details
(define-read-only (get-donation (donation-id uint))
  (map-get? donations donation-id)
)

;; Get donation details (anonymous-safe)
(define-read-only (get-donation-public (donation-id uint))
  (match (map-get? donations donation-id)
    donation-data
      (if (get anonymous donation-data)
        (some (merge donation-data { 
          donor: 'SP000000000000000000002Q6VF78,
          message: "Anonymous donation"
        }))
        (some donation-data)
      )
    none
  )
)

;; Get donor statistics
(define-read-only (get-donor-stats (donor principal))
  (map-get? donor-stats donor)
)

;; Get beneficiary statistics
(define-read-only (get-beneficiary-stats (beneficiary principal))
  (map-get? beneficiary-stats beneficiary)
)

;; Get cause totals
(define-read-only (get-cause-totals (cause (string-ascii 100)))
  (map-get? cause-totals cause)
)

;; Get donations by donor
(define-read-only (get-donor-donations (donor principal))
  (default-to (list) (map-get? donor-donations donor))
)

;; Get donations by beneficiary
(define-read-only (get-beneficiary-donations (beneficiary principal))
  (default-to (list) (map-get? beneficiary-donations beneficiary))
)

;; Check if beneficiary is verified
(define-read-only (is-beneficiary-verified (beneficiary principal))
  (match (map-get? verified-beneficiaries beneficiary)
    verification-data (get verified verification-data)
    false
  )
)

;; Get beneficiary verification details
(define-read-only (get-beneficiary-verification (beneficiary principal))
  (map-get? verified-beneficiaries beneficiary)
)

;; Get total donations
(define-read-only (get-total-donations)
  (var-get total-donations)
)

;; Get total donation amount
(define-read-only (get-total-donation-amount)
  (var-get total-donation-amount)
)

;; Get next donation ID
(define-read-only (get-next-donation-id)
  (var-get next-donation-id)
)

;; Check if donation exists
(define-read-only (donation-exists (donation-id uint))
  (is-some (map-get? donations donation-id))
)

;; Check if donation is anonymous
(define-read-only (is-donation-anonymous (donation-id uint))
  (default-to false (map-get? anonymous-donations donation-id))
)

;; Get contract balance
(define-read-only (get-contract-balance)
  (stx-get-balance (as-contract tx-sender))
)

;; Get contract owner
(define-read-only (get-contract-owner)
  contract-owner
)

