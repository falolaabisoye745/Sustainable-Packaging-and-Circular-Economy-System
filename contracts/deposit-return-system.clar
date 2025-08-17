;; Deposit and Return System Contract
;; Manages deposit collection and return incentives for sustainable packaging

;; Error codes
(define-constant ERR-NOT-AUTHORIZED (err u200))
(define-constant ERR-INSUFFICIENT-BALANCE (err u201))
(define-constant ERR-DEPOSIT-NOT-FOUND (err u202))
(define-constant ERR-ALREADY-RETURNED (err u203))
(define-constant ERR-INVALID-AMOUNT (err u204))
(define-constant ERR-LOCATION-NOT-FOUND (err u205))
(define-constant ERR-PACKAGING-NOT-ELIGIBLE (err u206))

;; Return location types
(define-constant LOCATION-RETAIL u1)
(define-constant LOCATION-COLLECTION-POINT u2)
(define-constant LOCATION-RECYCLING-CENTER u3)

;; Data structures
(define-map deposit-records
  { packaging-id: (string-ascii 64), consumer: principal }
  {
    deposit-amount: uint,
    purchase-timestamp: uint,
    purchase-location: (optional (string-ascii 64)),
    returned: bool,
    return-timestamp: (optional uint),
    return-location: (optional (string-ascii 64)),
    return-bonus: uint
  }
)

(define-map return-locations
  { location-id: (string-ascii 64) }
  {
    name: (string-ascii 128),
    location-type: uint,
    operator: principal,
    active: bool,
    total-returns: uint,
    bonus-multiplier: uint,
    created-at: uint
  }
)

(define-map consumer-balances
  { consumer: principal }
  {
    total-deposits: uint,
    total-returns: uint,
    pending-refunds: uint,
    bonus-earned: uint,
    return-count: uint
  }
)

(define-map location-operator-balances
  { operator: principal }
  {
    collected-deposits: uint,
    processed-returns: uint,
    earned-fees: uint
  }
)

;; Data variables
(define-data-var contract-owner principal tx-sender)
(define-data-var total-deposits-collected uint u0)
(define-data-var total-returns-processed uint u0)
(define-data-var base-return-bonus uint u5) ;; 5 micro-STX base bonus
(define-data-var operator-fee-rate uint u10) ;; 10% fee for operators

;; Authorization functions
(define-private (is-contract-owner)
  (is-eq tx-sender (var-get contract-owner))
)

(define-private (is-location-operator (location-id (string-ascii 64)))
  (match (map-get? return-locations { location-id: location-id })
    location (is-eq tx-sender (get operator location))
    false
  )
)

;; Core deposit functions
(define-public (collect-deposit
  (packaging-id (string-ascii 64))
  (consumer principal)
  (deposit-amount uint)
  (purchase-location (optional (string-ascii 64)))
)
  (begin
    ;; Validate inputs
    (asserts! (> deposit-amount u0) ERR-INVALID-AMOUNT)

    ;; Check if deposit already exists
    (asserts! (is-none (map-get? deposit-records { packaging-id: packaging-id, consumer: consumer })) ERR-DEPOSIT-NOT-FOUND)

    ;; Record the deposit
    (map-set deposit-records
      { packaging-id: packaging-id, consumer: consumer }
      {
        deposit-amount: deposit-amount,
        purchase-timestamp: block-height,
        purchase-location: purchase-location,
        returned: false,
        return-timestamp: none,
        return-location: none,
        return-bonus: u0
      }
    )

    ;; Update consumer balance
    (match (map-get? consumer-balances { consumer: consumer })
      balance (map-set consumer-balances
        { consumer: consumer }
        {
          total-deposits: (+ (get total-deposits balance) deposit-amount),
          total-returns: (get total-returns balance),
          pending-refunds: (get pending-refunds balance),
          bonus-earned: (get bonus-earned balance),
          return-count: (get return-count balance)
        }
      )
      (map-set consumer-balances
        { consumer: consumer }
        {
          total-deposits: deposit-amount,
          total-returns: u0,
          pending-refunds: u0,
          bonus-earned: u0,
          return-count: u0
        }
      )
    )

    ;; Update global counter
    (var-set total-deposits-collected (+ (var-get total-deposits-collected) deposit-amount))

    (ok true)
  )
)

(define-public (process-return
  (packaging-id (string-ascii 64))
  (consumer principal)
  (location-id (string-ascii 64))
)
  (let (
    (deposit-record (unwrap! (map-get? deposit-records { packaging-id: packaging-id, consumer: consumer }) ERR-DEPOSIT-NOT-FOUND))
    (return-location (unwrap! (map-get? return-locations { location-id: location-id }) ERR-LOCATION-NOT-FOUND))
    (consumer-balance (unwrap! (map-get? consumer-balances { consumer: consumer }) ERR-INSUFFICIENT-BALANCE))
    (deposit-amount (get deposit-amount deposit-record))
    (bonus-multiplier (get bonus-multiplier return-location))
    (return-bonus (* (var-get base-return-bonus) bonus-multiplier))
    (operator-fee (/ (* deposit-amount (var-get operator-fee-rate)) u100))
    (refund-amount (+ deposit-amount return-bonus))
  )
    ;; Validate return eligibility
    (asserts! (not (get returned deposit-record)) ERR-ALREADY-RETURNED)
    (asserts! (get active return-location) ERR-LOCATION-NOT-FOUND)
    (asserts! (or (is-location-operator location-id) (is-contract-owner)) ERR-NOT-AUTHORIZED)

    ;; Update deposit record
    (map-set deposit-records
      { packaging-id: packaging-id, consumer: consumer }
      (merge deposit-record {
        returned: true,
        return-timestamp: (some block-height),
        return-location: (some location-id),
        return-bonus: return-bonus
      })
    )

    ;; Update consumer balance
    (map-set consumer-balances
      { consumer: consumer }
      {
        total-deposits: (get total-deposits consumer-balance),
        total-returns: (+ (get total-returns consumer-balance) refund-amount),
        pending-refunds: (+ (get pending-refunds consumer-balance) refund-amount),
        bonus-earned: (+ (get bonus-earned consumer-balance) return-bonus),
        return-count: (+ (get return-count consumer-balance) u1)
      }
    )

    ;; Update return location stats
    (map-set return-locations
      { location-id: location-id }
      (merge return-location {
        total-returns: (+ (get total-returns return-location) u1)
      })
    )

    ;; Update operator balance
    (let ((operator (get operator return-location)))
      (match (map-get? location-operator-balances { operator: operator })
        op-balance (map-set location-operator-balances
          { operator: operator }
          {
            collected-deposits: (+ (get collected-deposits op-balance) deposit-amount),
            processed-returns: (+ (get processed-returns op-balance) u1),
            earned-fees: (+ (get earned-fees op-balance) operator-fee)
          }
        )
        (map-set location-operator-balances
          { operator: operator }
          {
            collected-deposits: deposit-amount,
            processed-returns: u1,
            earned-fees: operator-fee
          }
        )
      )
    )

    ;; Update global counter
    (var-set total-returns-processed (+ (var-get total-returns-processed) u1))

    (ok refund-amount)
  )
)

(define-public (claim-refund (consumer principal))
  (let (
    (consumer-balance (unwrap! (map-get? consumer-balances { consumer: consumer }) ERR-INSUFFICIENT-BALANCE))
    (pending-amount (get pending-refunds consumer-balance))
  )
    ;; Validate refund amount
    (asserts! (> pending-amount u0) ERR-INSUFFICIENT-BALANCE)
    (asserts! (or (is-eq tx-sender consumer) (is-contract-owner)) ERR-NOT-AUTHORIZED)

    ;; Transfer refund (in a real implementation, this would transfer STX)
    ;; For this contract, we'll just clear the pending refunds
    (map-set consumer-balances
      { consumer: consumer }
      (merge consumer-balance {
        pending-refunds: u0
      })
    )

    (ok pending-amount)
  )
)

;; Location management functions
(define-public (register-return-location
  (location-id (string-ascii 64))
  (name (string-ascii 128))
  (location-type uint)
  (bonus-multiplier uint)
)
  (begin
    ;; Validate inputs
    (asserts! (> (len location-id) u0) ERR-INVALID-AMOUNT)
    (asserts! (> (len name) u0) ERR-INVALID-AMOUNT)
    (asserts! (and (>= location-type u1) (<= location-type u3)) ERR-INVALID-AMOUNT)
    (asserts! (and (>= bonus-multiplier u1) (<= bonus-multiplier u5)) ERR-INVALID-AMOUNT)

    ;; Check if location already exists
    (asserts! (is-none (map-get? return-locations { location-id: location-id })) ERR-LOCATION-NOT-FOUND)

    ;; Register location
    (map-set return-locations
      { location-id: location-id }
      {
        name: name,
        location-type: location-type,
        operator: tx-sender,
        active: true,
        total-returns: u0,
        bonus-multiplier: bonus-multiplier,
        created-at: block-height
      }
    )

    (ok true)
  )
)

(define-public (update-location-status
  (location-id (string-ascii 64))
  (active bool)
)
  (let (
    (location (unwrap! (map-get? return-locations { location-id: location-id }) ERR-LOCATION-NOT-FOUND))
  )
    ;; Check authorization
    (asserts! (or (is-location-operator location-id) (is-contract-owner)) ERR-NOT-AUTHORIZED)

    ;; Update location
    (map-set return-locations
      { location-id: location-id }
      (merge location { active: active })
    )

    (ok true)
  )
)

;; Read-only functions
(define-read-only (get-deposit-record (packaging-id (string-ascii 64)) (consumer principal))
  (map-get? deposit-records { packaging-id: packaging-id, consumer: consumer })
)

(define-read-only (get-consumer-balance (consumer principal))
  (map-get? consumer-balances { consumer: consumer })
)

(define-read-only (get-return-location (location-id (string-ascii 64)))
  (map-get? return-locations { location-id: location-id })
)

(define-read-only (get-operator-balance (operator principal))
  (map-get? location-operator-balances { operator: operator })
)

(define-read-only (get-system-stats)
  {
    total-deposits-collected: (var-get total-deposits-collected),
    total-returns-processed: (var-get total-returns-processed),
    base-return-bonus: (var-get base-return-bonus),
    operator-fee-rate: (var-get operator-fee-rate)
  }
)

(define-read-only (calculate-return-value (packaging-id (string-ascii 64)) (consumer principal) (location-id (string-ascii 64)))
  (match (map-get? deposit-records { packaging-id: packaging-id, consumer: consumer })
    deposit-record (match (map-get? return-locations { location-id: location-id })
      location (let (
        (deposit-amount (get deposit-amount deposit-record))
        (bonus-multiplier (get bonus-multiplier location))
        (return-bonus (* (var-get base-return-bonus) bonus-multiplier))
      )
        (some (+ deposit-amount return-bonus))
      )
      none
    )
    none
  )
)

;; Admin functions
(define-public (set-base-return-bonus (new-bonus uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-bonus u100) ERR-INVALID-AMOUNT)
    (var-set base-return-bonus new-bonus)
    (ok true)
  )
)

(define-public (set-operator-fee-rate (new-rate uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-rate u50) ERR-INVALID-AMOUNT)
    (var-set operator-fee-rate new-rate)
    (ok true)
  )
)

(define-public (set-contract-owner (new-owner principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set contract-owner new-owner)
    (ok true)
  )
)
