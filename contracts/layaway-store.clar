;; title: layaway-store
;; version: 1.0.0
;; summary: Layaway Store Contract - Product Management & Reservations
;; description: Manages product inventory, layaway reservations, and merchant operations for the layaway payment system

;; traits
;;

;; token definitions
;;

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-invalid-amount (err u102))
(define-constant err-insufficient-stock (err u103))
(define-constant err-not-authorized (err u104))
(define-constant err-already-exists (err u105))
(define-constant err-invalid-status (err u106))
(define-constant err-insufficient-deposit (err u107))
(define-constant err-invalid-terms (err u108))
(define-constant err-reservation-not-found (err u109))
(define-constant err-invalid-merchant (err u110))

;; Status constants
(define-constant status-active u1)
(define-constant status-completed u2)
(define-constant status-cancelled u3)
(define-constant status-defaulted u4)

;; Minimum values
(define-constant min-deposit-percent u10)  ;; 10% minimum deposit
(define-constant max-deposit-percent u50)  ;; 50% maximum deposit
(define-constant min-installment-period u1440)  ;; 24 hours in blocks (assuming ~10min blocks)
(define-constant max-layaway-duration u144000)  ;; 1000 days in blocks

;; data vars
(define-data-var next-product-id uint u1)
(define-data-var next-reservation-id uint u1)
(define-data-var total-products uint u0)
(define-data-var total-reservations uint u0)

;; data maps

;; Product information
(define-map products uint {
  merchant: principal,
  name: (string-ascii 100),
  description: (string-ascii 500),
  price: uint,
  stock: uint,
  deposit-percent: uint,     ;; Percentage of price required as deposit
  installment-period: uint,  ;; Blocks between required payments
  max-duration: uint,        ;; Maximum layaway duration in blocks
  active: bool,
  created-at: uint
})

;; Layaway reservations
(define-map reservations uint {
  product-id: uint,
  customer: principal,
  merchant: principal,
  total-price: uint,
  deposit-paid: uint,
  remaining-balance: uint,
  status: uint,              ;; 1=active, 2=completed, 3=cancelled, 4=defaulted
  created-at: uint,
  due-date: uint,           ;; Next payment due date
  fulfilled: bool
})

;; Customer reservations tracking
(define-map customer-reservations principal (list 20 uint))

;; Merchant products tracking
(define-map merchant-products principal (list 50 uint))

;; Product reservation count
(define-map product-reservations uint uint)

;; public functions

;; Add a new product (merchant only)
(define-public (add-product 
  (name (string-ascii 100))
  (description (string-ascii 500))
  (price uint)
  (stock uint)
  (deposit-percent uint)
  (installment-period uint)
  (max-duration uint))
  (let (
    (product-id (var-get next-product-id))
    (merchant-products-list (default-to (list) (map-get? merchant-products tx-sender)))
  )
    ;; Validation
    (asserts! (> price u0) err-invalid-amount)
    (asserts! (> stock u0) err-invalid-amount)
    (asserts! (and (>= deposit-percent min-deposit-percent) (<= deposit-percent max-deposit-percent)) err-invalid-terms)
    (asserts! (>= installment-period min-installment-period) err-invalid-terms)
    (asserts! (and (> max-duration u0) (<= max-duration max-layaway-duration)) err-invalid-terms)
    
    ;; Create product
    (map-set products product-id {
      merchant: tx-sender,
      name: name,
      description: description,
      price: price,
      stock: stock,
      deposit-percent: deposit-percent,
      installment-period: installment-period,
      max-duration: max-duration,
      active: true,
      created-at: stacks-block-height
    })
    
    ;; Update merchant products list
    (map-set merchant-products tx-sender (unwrap! (as-max-len? (append merchant-products-list product-id) u50) err-invalid-amount))
    
    ;; Initialize reservation count
    (map-set product-reservations product-id u0)
    
    ;; Update counters
    (var-set next-product-id (+ product-id u1))
    (var-set total-products (+ (var-get total-products) u1))
    
    (print { action: "add-product", product-id: product-id, merchant: tx-sender })
    (ok product-id)
  )
)

;; Update product stock (merchant only)
(define-public (update-stock (product-id uint) (new-stock uint))
  (let (
    (product (unwrap! (map-get? products product-id) err-not-found))
  )
    (asserts! (is-eq tx-sender (get merchant product)) err-not-authorized)
    (asserts! (get active product) err-invalid-status)
    
    (map-set products product-id (merge product { stock: new-stock }))
    
    (print { action: "update-stock", product-id: product-id, new-stock: new-stock })
    (ok true)
  )
)

;; Create layaway reservation
(define-public (create-reservation (product-id uint))
  (let (
    (product (unwrap! (map-get? products product-id) err-not-found))
    (reservation-id (var-get next-reservation-id))
    (deposit-amount (/ (* (get price product) (get deposit-percent product)) u100))
    (customer-reservations-list (default-to (list) (map-get? customer-reservations tx-sender)))
    (current-reservations (default-to u0 (map-get? product-reservations product-id)))
  )
    ;; Validation
    (asserts! (get active product) err-invalid-status)
    (asserts! (> (get stock product) u0) err-insufficient-stock)
    (asserts! (not (is-eq tx-sender (get merchant product))) err-not-authorized)
    (asserts! (>= (stx-get-balance tx-sender) deposit-amount) err-insufficient-deposit)
    
    ;; Transfer deposit to merchant
    (try! (stx-transfer? deposit-amount tx-sender (get merchant product)))
    
    ;; Create reservation
    (map-set reservations reservation-id {
      product-id: product-id,
      customer: tx-sender,
      merchant: (get merchant product),
      total-price: (get price product),
      deposit-paid: deposit-amount,
      remaining-balance: (- (get price product) deposit-amount),
      status: status-active,
      created-at: stacks-block-height,
      due-date: (+ stacks-block-height (get installment-period product)),
      fulfilled: false
    })
    
    ;; Update customer reservations list
    (map-set customer-reservations tx-sender 
             (unwrap! (as-max-len? (append customer-reservations-list reservation-id) u20) err-invalid-amount))
    
    ;; Update product stock and reservation count
    (map-set products product-id (merge product { stock: (- (get stock product) u1) }))
    (map-set product-reservations product-id (+ current-reservations u1))
    
    ;; Update counters
    (var-set next-reservation-id (+ reservation-id u1))
    (var-set total-reservations (+ (var-get total-reservations) u1))
    
    (print { action: "create-reservation", reservation-id: reservation-id, product-id: product-id, customer: tx-sender, deposit: deposit-amount })
    (ok reservation-id)
  )
)

;; Cancel reservation (customer or merchant)
(define-public (cancel-reservation (reservation-id uint))
  (let (
    (reservation (unwrap! (map-get? reservations reservation-id) err-reservation-not-found))
    (product (unwrap! (map-get? products (get product-id reservation)) err-not-found))
  )
    ;; Authorization check
    (asserts! (or (is-eq tx-sender (get customer reservation)) 
                  (is-eq tx-sender (get merchant reservation))
                  (is-eq tx-sender contract-owner)) err-not-authorized)
    (asserts! (is-eq (get status reservation) status-active) err-invalid-status)
    
    ;; Update reservation status
    (map-set reservations reservation-id (merge reservation { status: status-cancelled }))
    
    ;; Return stock to product
    (map-set products (get product-id reservation) 
             (merge product { stock: (+ (get stock product) u1) }))
    
    ;; Update product reservation count
    (map-set product-reservations (get product-id reservation)
             (- (default-to u0 (map-get? product-reservations (get product-id reservation))) u1))
    
    (print { action: "cancel-reservation", reservation-id: reservation-id, cancelled-by: tx-sender })
    (ok true)
  )
)

;; Mark reservation as completed (merchant only - called after full payment)
(define-public (complete-reservation (reservation-id uint))
  (let (
    (reservation (unwrap! (map-get? reservations reservation-id) err-reservation-not-found))
  )
    (asserts! (is-eq tx-sender (get merchant reservation)) err-not-authorized)
    (asserts! (is-eq (get status reservation) status-active) err-invalid-status)
    (asserts! (is-eq (get remaining-balance reservation) u0) err-invalid-status)
    
    ;; Update reservation status
    (map-set reservations reservation-id (merge reservation { status: status-completed }))
    
    (print { action: "complete-reservation", reservation-id: reservation-id })
    (ok true)
  )
)

;; Fulfill reservation (merchant delivers item)
(define-public (fulfill-reservation (reservation-id uint))
  (let (
    (reservation (unwrap! (map-get? reservations reservation-id) err-reservation-not-found))
  )
    (asserts! (is-eq tx-sender (get merchant reservation)) err-not-authorized)
    (asserts! (is-eq (get status reservation) status-completed) err-invalid-status)
    (asserts! (not (get fulfilled reservation)) err-invalid-status)
    
    ;; Mark as fulfilled
    (map-set reservations reservation-id (merge reservation { fulfilled: true }))
    
    (print { action: "fulfill-reservation", reservation-id: reservation-id, customer: (get customer reservation) })
    (ok true)
  )
)

;; Mark reservation as defaulted (merchant only - for overdue payments)
(define-public (mark-defaulted (reservation-id uint))
  (let (
    (reservation (unwrap! (map-get? reservations reservation-id) err-reservation-not-found))
  )
    (asserts! (is-eq tx-sender (get merchant reservation)) err-not-authorized)
    (asserts! (is-eq (get status reservation) status-active) err-invalid-status)
    (asserts! (> stacks-block-height (get due-date reservation)) err-invalid-status)
    
    ;; Update reservation status and return stock
    (map-set reservations reservation-id (merge reservation { status: status-defaulted }))
    
    (let (
      (product (unwrap! (map-get? products (get product-id reservation)) err-not-found))
    )
      (map-set products (get product-id reservation)
               (merge product { stock: (+ (get stock product) u1) }))
    )
    
    ;; Update product reservation count
    (map-set product-reservations (get product-id reservation)
             (- (default-to u0 (map-get? product-reservations (get product-id reservation))) u1))
    
    (print { action: "mark-defaulted", reservation-id: reservation-id })
    (ok true)
  )
)

;; Deactivate product (merchant only)
(define-public (deactivate-product (product-id uint))
  (let (
    (product (unwrap! (map-get? products product-id) err-not-found))
  )
    (asserts! (is-eq tx-sender (get merchant product)) err-not-authorized)
    
    (map-set products product-id (merge product { active: false }))
    
    (print { action: "deactivate-product", product-id: product-id })
    (ok true)
  )
)

;; read only functions

;; Get product info
(define-read-only (get-product (product-id uint))
  (map-get? products product-id)
)

;; Get reservation info
(define-read-only (get-reservation (reservation-id uint))
  (map-get? reservations reservation-id)
)

;; Get customer reservations
(define-read-only (get-customer-reservations (customer principal))
  (default-to (list) (map-get? customer-reservations customer))
)

;; Get merchant products
(define-read-only (get-merchant-products (merchant principal))
  (default-to (list) (map-get? merchant-products merchant))
)

;; Get product reservation count
(define-read-only (get-product-reservation-count (product-id uint))
  (default-to u0 (map-get? product-reservations product-id))
)

;; Get total products count
(define-read-only (get-total-products)
  (var-get total-products)
)

;; Get total reservations count
(define-read-only (get-total-reservations)
  (var-get total-reservations)
)

;; Get next product ID
(define-read-only (get-next-product-id)
  (var-get next-product-id)
)

;; Get next reservation ID
(define-read-only (get-next-reservation-id)
  (var-get next-reservation-id)
)

;; Check if reservation is overdue
(define-read-only (is-reservation-overdue (reservation-id uint))
  (match (map-get? reservations reservation-id)
    reservation (and 
                  (is-eq (get status reservation) status-active)
                  (> stacks-block-height (get due-date reservation)))
    false
  )
)

;; Calculate required deposit for product
(define-read-only (calculate-deposit (product-id uint))
  (match (map-get? products product-id)
    product (some (/ (* (get price product) (get deposit-percent product)) u100))
    none
  )
)

;; private functions

;; Validate product exists and is active
(define-private (is-product-available (product-id uint))
  (match (map-get? products product-id)
    product (and (get active product) (> (get stock product) u0))
    false
  )
)
