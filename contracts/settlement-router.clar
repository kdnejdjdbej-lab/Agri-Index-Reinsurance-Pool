;; settlement-router.clar
;; Netting engine for multi-product loss events

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u300))
(define-constant err-not-found (err u301))
(define-constant err-invalid-amount (err u302))
(define-constant err-already-settled (err u303))
(define-constant err-unauthorized (err u304))
(define-constant err-invalid-priority (err u305))
(define-constant err-insufficient-balance (err u306))
(define-constant err-settlement-locked (err u307))

;; Data variables
(define-data-var loss-event-counter uint u0)
(define-data-var settlement-counter uint u0)
(define-data-var total-losses-reported uint u0)
(define-data-var total-settlements-paid uint u0)

;; Data maps
(define-map loss-events
  uint
  {
    product-id: principal,
    tranche-id: uint,
    reported-loss: uint,
    net-loss: uint,
    is-processed: bool,
    created-at: uint,
    processed-at: uint,
    priority: uint
  }
)

(define-map settlement-records
  uint
  {
    loss-event-id: uint,
    beneficiary: principal,
    settlement-amount: uint,
    is-paid: bool,
    paid-at: uint,
    payment-source: (string-ascii 20)
  }
)

(define-map product-loss-aggregates
  principal
  {
    total-reported: uint,
    total-settled: uint,
    event-count: uint
  }
)

(define-map tranche-settlements
  { tranche-id: uint, block: uint }
  uint
)

(define-map authorized-reporters
  principal
  bool
)

(define-data-var settlement-lock bool false)

;; Authorization functions
(define-public (add-reporter (reporter principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorized-reporters reporter true))
  )
)

(define-public (remove-reporter (reporter principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-delete authorized-reporters reporter))
  )
)

(define-read-only (is-authorized-reporter (reporter principal))
  (default-to false (map-get? authorized-reporters reporter))
)

;; Toggle settlement lock
(define-public (toggle-settlement-lock)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (var-set settlement-lock (not (var-get settlement-lock))))
  )
)

;; Report loss event
(define-public (report-loss (product-id principal) (tranche-id uint) (loss-amount uint) (priority uint))
  (let
    (
      (event-id (+ (var-get loss-event-counter) u1))
      (product-aggregate (default-to { total-reported: u0, total-settled: u0, event-count: u0 } 
                                     (map-get? product-loss-aggregates product-id)))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-reporter tx-sender)) err-unauthorized)
    (asserts! (> loss-amount u0) err-invalid-amount)
    (asserts! (<= priority u10) err-invalid-priority)
    
    ;; Create loss event
    (map-set loss-events event-id {
      product-id: product-id,
      tranche-id: tranche-id,
      reported-loss: loss-amount,
      net-loss: loss-amount,
      is-processed: false,
      created-at: stacks-block-height,
      processed-at: u0,
      priority: priority
    })
    
    ;; Update product aggregate
    (map-set product-loss-aggregates product-id {
      total-reported: (+ (get total-reported product-aggregate) loss-amount),
      total-settled: (get total-settled product-aggregate),
      event-count: (+ (get event-count product-aggregate) u1)
    })
    
    ;; Update global counter
    (var-set loss-event-counter event-id)
    (var-set total-losses-reported (+ (var-get total-losses-reported) loss-amount))
    
    (ok event-id)
  )
)

;; Apply netting to loss event
(define-public (apply-netting (event-id uint) (offset-amount uint))
  (let
    (
      (loss-event (unwrap! (map-get? loss-events event-id) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-reporter tx-sender)) err-unauthorized)
    (asserts! (not (get is-processed loss-event)) err-already-settled)
    (asserts! (<= offset-amount (get reported-loss loss-event)) err-invalid-amount)
    
    (ok (map-set loss-events event-id (merge loss-event {
      net-loss: (- (get reported-loss loss-event) offset-amount)
    })))
  )
)

;; Create settlement for loss event
(define-public (create-settlement (event-id uint) (beneficiary principal) (settlement-amount uint) (payment-source (string-ascii 20)))
  (let
    (
      (loss-event (unwrap! (map-get? loss-events event-id) err-not-found))
      (settlement-id (+ (var-get settlement-counter) u1))
      (product-aggregate (unwrap! (map-get? product-loss-aggregates (get product-id loss-event)) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-reporter tx-sender)) err-unauthorized)
    (asserts! (not (var-get settlement-lock)) err-settlement-locked)
    (asserts! (<= settlement-amount (get net-loss loss-event)) err-invalid-amount)
    (asserts! (> settlement-amount u0) err-invalid-amount)
    
    ;; Create settlement record
    (map-set settlement-records settlement-id {
      loss-event-id: event-id,
      beneficiary: beneficiary,
      settlement-amount: settlement-amount,
      is-paid: false,
      paid-at: u0,
      payment-source: payment-source
    })
    
    ;; Update product aggregate
    (map-set product-loss-aggregates (get product-id loss-event) (merge product-aggregate {
      total-settled: (+ (get total-settled product-aggregate) settlement-amount)
    }))
    
    ;; Update tranche settlement tracking
    (let
      (
        (current-tranche-settlement (default-to u0 (map-get? tranche-settlements 
                                                     { tranche-id: (get tranche-id loss-event), block: stacks-block-height })))
      )
      (map-set tranche-settlements 
               { tranche-id: (get tranche-id loss-event), block: stacks-block-height }
               (+ current-tranche-settlement settlement-amount))
    )
    
    (var-set settlement-counter settlement-id)
    
    (ok settlement-id)
  )
)

;; Mark settlement as paid
(define-public (mark-settlement-paid (settlement-id uint))
  (let
    (
      (settlement (unwrap! (map-get? settlement-records settlement-id) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-reporter tx-sender)) err-unauthorized)
    (asserts! (not (get is-paid settlement)) err-already-settled)
    
    (map-set settlement-records settlement-id (merge settlement {
      is-paid: true,
      paid-at: stacks-block-height
    }))
    
    (var-set total-settlements-paid (+ (var-get total-settlements-paid) (get settlement-amount settlement)))
    
    (ok true)
  )
)

;; Process loss event (mark as processed)
(define-public (process-loss-event (event-id uint))
  (let
    (
      (loss-event (unwrap! (map-get? loss-events event-id) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-reporter tx-sender)) err-unauthorized)
    (asserts! (not (get is-processed loss-event)) err-already-settled)
    
    (ok (map-set loss-events event-id (merge loss-event {
      is-processed: true,
      processed-at: stacks-block-height
    })))
  )
)

;; Read-only functions
(define-read-only (get-loss-event (event-id uint))
  (map-get? loss-events event-id)
)

(define-read-only (get-settlement (settlement-id uint))
  (map-get? settlement-records settlement-id)
)

(define-read-only (get-product-aggregate (product-id principal))
  (map-get? product-loss-aggregates product-id)
)

(define-read-only (get-tranche-settlement (tranche-id uint) (block uint))
  (default-to u0 (map-get? tranche-settlements { tranche-id: tranche-id, block: block }))
)

(define-read-only (get-total-losses-reported)
  (var-get total-losses-reported)
)

(define-read-only (get-total-settlements-paid)
  (var-get total-settlements-paid)
)

(define-read-only (get-loss-event-count)
  (var-get loss-event-counter)
)

(define-read-only (get-settlement-count)
  (var-get settlement-counter)
)

(define-read-only (is-settlement-locked)
  (var-get settlement-lock)
)

(define-read-only (calculate-netting-efficiency)
  (let
    (
      (total-reported (var-get total-losses-reported))
      (total-settled (var-get total-settlements-paid))
    )
    (if (> total-reported u0)
      (ok (/ (* (- total-reported total-settled) u10000) total-reported))
      (ok u0)
    )
  )
)

;; title: settlement-router
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

