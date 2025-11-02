;; retrocession-hooks.clar
;; Routes excess losses to external reinsurers

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-found (err u201))
(define-constant err-already-exists (err u202))
(define-constant err-invalid-amount (err u203))
(define-constant err-reinsurer-inactive (err u204))
(define-constant err-insufficient-capacity (err u205))
(define-constant err-unauthorized (err u206))
(define-constant err-claim-not-found (err u207))
(define-constant err-claim-already-settled (err u208))
(define-constant err-invalid-status (err u209))

;; Data variables
(define-data-var reinsurer-counter uint u0)
(define-data-var claim-counter uint u0)
(define-data-var total-retro-capacity uint u0)
(define-data-var total-claims-routed uint u0)

;; Data maps
(define-map external-reinsurers
  uint
  {
    reinsurer-address: principal,
    max-capacity: uint,
    utilized-capacity: uint,
    available-capacity: uint,
    is-active: bool,
    priority-level: uint,
    registered-at: uint
  }
)

(define-map reinsurer-by-address
  principal
  uint
)

(define-map retrocession-claims
  uint
  {
    reinsurer-id: uint,
    loss-amount: uint,
    product-id: principal,
    tranche-id: uint,
    is-settled: bool,
    settled-amount: uint,
    created-at: uint,
    settled-at: uint
  }
)

(define-map claim-status-log
  { claim-id: uint, status: (string-ascii 20) }
  uint
)

;; Authorization map
(define-map authorized-routers
  principal
  bool
)

;; Authorization functions
(define-public (add-router (router principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorized-routers router true))
  )
)

(define-public (remove-router (router principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-delete authorized-routers router))
  )
)

(define-read-only (is-authorized-router (router principal))
  (default-to false (map-get? authorized-routers router))
)

;; Register external reinsurer
(define-public (register-reinsurer (reinsurer-address principal) (max-capacity uint) (priority-level uint))
  (let
    (
      (reinsurer-id (+ (var-get reinsurer-counter) u1))
      (existing-reinsurer (map-get? reinsurer-by-address reinsurer-address))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-none existing-reinsurer) err-already-exists)
    (asserts! (> max-capacity u0) err-invalid-amount)
    
    (map-set external-reinsurers reinsurer-id {
      reinsurer-address: reinsurer-address,
      max-capacity: max-capacity,
      utilized-capacity: u0,
      available-capacity: max-capacity,
      is-active: true,
      priority-level: priority-level,
      registered-at: stacks-block-height
    })
    
    (map-set reinsurer-by-address reinsurer-address reinsurer-id)
    (var-set reinsurer-counter reinsurer-id)
    (var-set total-retro-capacity (+ (var-get total-retro-capacity) max-capacity))
    
    (ok reinsurer-id)
  )
)

;; Update reinsurer capacity
(define-public (update-reinsurer-capacity (reinsurer-id uint) (new-max-capacity uint))
  (let
    (
      (reinsurer (unwrap! (map-get? external-reinsurers reinsurer-id) err-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (> new-max-capacity u0) err-invalid-amount)
    (asserts! (>= new-max-capacity (get utilized-capacity reinsurer)) err-invalid-amount)
    
    (map-set external-reinsurers reinsurer-id (merge reinsurer {
      max-capacity: new-max-capacity,
      available-capacity: (- new-max-capacity (get utilized-capacity reinsurer))
    }))
    
    (if (> new-max-capacity (get max-capacity reinsurer))
      (var-set total-retro-capacity (+ (var-get total-retro-capacity) (- new-max-capacity (get max-capacity reinsurer))))
      (var-set total-retro-capacity (- (var-get total-retro-capacity) (- (get max-capacity reinsurer) new-max-capacity)))
    )
    
    (ok new-max-capacity)
  )
)

;; Toggle reinsurer active status
(define-public (toggle-reinsurer-status (reinsurer-id uint))
  (let
    (
      (reinsurer (unwrap! (map-get? external-reinsurers reinsurer-id) err-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    
    (ok (map-set external-reinsurers reinsurer-id (merge reinsurer {
      is-active: (not (get is-active reinsurer))
    })))
  )
)

;; Route excess loss to external reinsurer
(define-public (route-excess-loss (reinsurer-id uint) (loss-amount uint) (product-id principal) (tranche-id uint))
  (let
    (
      (reinsurer (unwrap! (map-get? external-reinsurers reinsurer-id) err-not-found))
      (claim-id (+ (var-get claim-counter) u1))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-router tx-sender)) err-unauthorized)
    (asserts! (get is-active reinsurer) err-reinsurer-inactive)
    (asserts! (> loss-amount u0) err-invalid-amount)
    (asserts! (<= loss-amount (get available-capacity reinsurer)) err-insufficient-capacity)
    
    ;; Create claim record
    (map-set retrocession-claims claim-id {
      reinsurer-id: reinsurer-id,
      loss-amount: loss-amount,
      product-id: product-id,
      tranche-id: tranche-id,
      is-settled: false,
      settled-amount: u0,
      created-at: stacks-block-height,
      settled-at: u0
    })
    
    ;; Update reinsurer capacity
    (map-set external-reinsurers reinsurer-id (merge reinsurer {
      utilized-capacity: (+ (get utilized-capacity reinsurer) loss-amount),
      available-capacity: (- (get available-capacity reinsurer) loss-amount)
    }))
    
    ;; Update counters
    (var-set claim-counter claim-id)
    (var-set total-claims-routed (+ (var-get total-claims-routed) loss-amount))
    
    ;; Log claim status
    (map-set claim-status-log { claim-id: claim-id, status: "routed" } stacks-block-height)
    
    (ok claim-id)
  )
)

;; Settle retrocession claim
(define-public (settle-claim (claim-id uint) (settled-amount uint))
  (let
    (
      (claim (unwrap! (map-get? retrocession-claims claim-id) err-claim-not-found))
      (reinsurer (unwrap! (map-get? external-reinsurers (get reinsurer-id claim)) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-router tx-sender)) err-unauthorized)
    (asserts! (not (get is-settled claim)) err-claim-already-settled)
    (asserts! (<= settled-amount (get loss-amount claim)) err-invalid-amount)
    
    ;; Update claim record
    (map-set retrocession-claims claim-id (merge claim {
      is-settled: true,
      settled-amount: settled-amount,
      settled-at: stacks-block-height
    }))
    
    ;; Release unutilized capacity
    (let
      (
        (unused-amount (- (get loss-amount claim) settled-amount))
      )
      (map-set external-reinsurers (get reinsurer-id claim) (merge reinsurer {
        utilized-capacity: (- (get utilized-capacity reinsurer) unused-amount),
        available-capacity: (+ (get available-capacity reinsurer) unused-amount)
      }))
    )
    
    ;; Log settlement
    (map-set claim-status-log { claim-id: claim-id, status: "settled" } stacks-block-height)
    
    (ok settled-amount)
  )
)

;; Read-only functions
(define-read-only (get-reinsurer (reinsurer-id uint))
  (map-get? external-reinsurers reinsurer-id)
)

(define-read-only (get-reinsurer-by-address (reinsurer-address principal))
  (match (map-get? reinsurer-by-address reinsurer-address)
    reinsurer-id (map-get? external-reinsurers reinsurer-id)
    none
  )
)

(define-read-only (get-claim (claim-id uint))
  (map-get? retrocession-claims claim-id)
)

(define-read-only (get-total-retro-capacity)
  (var-get total-retro-capacity)
)

(define-read-only (get-total-claims-routed)
  (var-get total-claims-routed)
)

(define-read-only (get-reinsurer-count)
  (var-get reinsurer-counter)
)

(define-read-only (get-claim-count)
  (var-get claim-counter)
)

(define-read-only (calculate-reinsurer-utilization (reinsurer-id uint))
  (match (map-get? external-reinsurers reinsurer-id)
    reinsurer (if (> (get max-capacity reinsurer) u0)
                (ok (/ (* (get utilized-capacity reinsurer) u10000) (get max-capacity reinsurer)))
                (ok u0))
    err-not-found
  )
)

;; title: retrocession-hooks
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

