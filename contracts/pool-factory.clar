;; pool-factory.clar
;; Creates per-index tranches with capacity caps for reinsurance pool

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-invalid-capacity (err u103))
(define-constant err-tranche-inactive (err u104))
(define-constant err-insufficient-capacity (err u105))
(define-constant err-invalid-amount (err u106))
(define-constant err-unauthorized (err u107))

;; Data variables
(define-data-var tranche-counter uint u0)
(define-data-var total-pool-capacity uint u0)

;; Data maps
(define-map tranches
  uint
  {
    index-name: (string-ascii 50),
    max-capacity: uint,
    utilized-capacity: uint,
    available-capacity: uint,
    is-active: bool,
    created-at: uint,
    manager: principal
  }
)

(define-map tranche-by-index
  (string-ascii 50)
  uint
)

(define-map capacity-allocations
  { tranche-id: uint, product: principal }
  uint
)

(define-map authorized-managers
  principal
  bool
)

;; Authorization functions
(define-public (add-manager (manager principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorized-managers manager true))
  )
)

(define-public (remove-manager (manager principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-delete authorized-managers manager))
  )
)

(define-read-only (is-authorized-manager (manager principal))
  (default-to false (map-get? authorized-managers manager))
)

;; Core tranche creation function
(define-public (create-tranche (index-name (string-ascii 50)) (max-capacity uint))
  (let
    (
      (tranche-id (+ (var-get tranche-counter) u1))
      (existing-tranche (map-get? tranche-by-index index-name))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-authorized-manager tx-sender)) err-unauthorized)
    (asserts! (is-none existing-tranche) err-already-exists)
    (asserts! (> max-capacity u0) err-invalid-capacity)
    
    (map-set tranches tranche-id {
      index-name: index-name,
      max-capacity: max-capacity,
      utilized-capacity: u0,
      available-capacity: max-capacity,
      is-active: true,
      created-at: stacks-block-height,
      manager: tx-sender
    })
    
    (map-set tranche-by-index index-name tranche-id)
    (var-set tranche-counter tranche-id)
    (var-set total-pool-capacity (+ (var-get total-pool-capacity) max-capacity))
    
    (ok tranche-id)
  )
)

;; Allocate capacity to a product
(define-public (allocate-capacity (tranche-id uint) (product principal) (amount uint))
  (let
    (
      (tranche (unwrap! (map-get? tranches tranche-id) err-not-found))
      (current-allocation (default-to u0 (map-get? capacity-allocations { tranche-id: tranche-id, product: product })))
    )
    (asserts! (or (is-eq tx-sender contract-owner) 
                  (is-authorized-manager tx-sender)
                  (is-eq tx-sender (get manager tranche))) err-unauthorized)
    (asserts! (get is-active tranche) err-tranche-inactive)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= amount (get available-capacity tranche)) err-insufficient-capacity)
    
    (map-set capacity-allocations { tranche-id: tranche-id, product: product } (+ current-allocation amount))
    
    (map-set tranches tranche-id (merge tranche {
      utilized-capacity: (+ (get utilized-capacity tranche) amount),
      available-capacity: (- (get available-capacity tranche) amount)
    }))
    
    (ok amount)
  )
)

;; Release capacity from a product
(define-public (release-capacity (tranche-id uint) (product principal) (amount uint))
  (let
    (
      (tranche (unwrap! (map-get? tranches tranche-id) err-not-found))
      (current-allocation (unwrap! (map-get? capacity-allocations { tranche-id: tranche-id, product: product }) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) 
                  (is-authorized-manager tx-sender)
                  (is-eq tx-sender (get manager tranche))) err-unauthorized)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= amount current-allocation) err-invalid-amount)
    
    (map-set capacity-allocations { tranche-id: tranche-id, product: product } (- current-allocation amount))
    
    (map-set tranches tranche-id (merge tranche {
      utilized-capacity: (- (get utilized-capacity tranche) amount),
      available-capacity: (+ (get available-capacity tranche) amount)
    }))
    
    (ok amount)
  )
)

;; Update tranche capacity
(define-public (update-tranche-capacity (tranche-id uint) (new-max-capacity uint))
  (let
    (
      (tranche (unwrap! (map-get? tranches tranche-id) err-not-found))
      (capacity-diff (if (> new-max-capacity (get max-capacity tranche))
                        (- new-max-capacity (get max-capacity tranche))
                        u0))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-eq tx-sender (get manager tranche))) err-unauthorized)
    (asserts! (> new-max-capacity u0) err-invalid-capacity)
    (asserts! (>= new-max-capacity (get utilized-capacity tranche)) err-invalid-capacity)
    
    (map-set tranches tranche-id (merge tranche {
      max-capacity: new-max-capacity,
      available-capacity: (- new-max-capacity (get utilized-capacity tranche))
    }))
    
    (if (> new-max-capacity (get max-capacity tranche))
      (var-set total-pool-capacity (+ (var-get total-pool-capacity) capacity-diff))
      (var-set total-pool-capacity (- (var-get total-pool-capacity) (- (get max-capacity tranche) new-max-capacity)))
    )
    
    (ok new-max-capacity)
  )
)

;; Toggle tranche active status
(define-public (toggle-tranche-status (tranche-id uint))
  (let
    (
      (tranche (unwrap! (map-get? tranches tranche-id) err-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-eq tx-sender (get manager tranche))) err-unauthorized)
    
    (ok (map-set tranches tranche-id (merge tranche {
      is-active: (not (get is-active tranche))
    })))
  )
)

;; Read-only functions
(define-read-only (get-tranche (tranche-id uint))
  (map-get? tranches tranche-id)
)

(define-read-only (get-tranche-by-index (index-name (string-ascii 50)))
  (match (map-get? tranche-by-index index-name)
    tranche-id (map-get? tranches tranche-id)
    none
  )
)

(define-read-only (get-capacity-allocation (tranche-id uint) (product principal))
  (default-to u0 (map-get? capacity-allocations { tranche-id: tranche-id, product: product }))
)

(define-read-only (get-total-pool-capacity)
  (var-get total-pool-capacity)
)

(define-read-only (get-tranche-count)
  (var-get tranche-counter)
)

(define-read-only (calculate-utilization-rate (tranche-id uint))
  (match (map-get? tranches tranche-id)
    tranche (if (> (get max-capacity tranche) u0)
              (ok (/ (* (get utilized-capacity tranche) u10000) (get max-capacity tranche)))
              (ok u0))
    err-not-found
  )
)

;; title: pool-factory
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

