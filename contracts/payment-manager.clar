;; title: payment-manager
;; version: 1.0.0
;; summary: Payment Manager Contract - Installment Processing & Tracking
;; description: Manages installment payments, payment schedules, and completion tracking for layaway reservations

;; traits
;;

;; token definitions
;;

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-payment-not-found (err u201))
(define-constant err-invalid-amount (err u202))
(define-constant err-not-authorized (err u203))
(define-constant err-already-paid (err u204))
(define-constant err-insufficient-payment (err u205))
(define-constant err-payment-schedule-not-found (err u206))
(define-constant err-reservation-not-active (err u207))
(define-constant err-invalid-schedule (err u208))
(define-constant err-payment-overdue (err u209))
(define-constant err-insufficient-balance (err u210))

;; Payment status constants
(define-constant payment-status-pending u1)
(define-constant payment-status-paid u2)
(define-constant payment-status-overdue u3)
(define-constant payment-status-cancelled u4)

;; Minimum payment amount (in microSTX)
(define-constant min-payment-amount u100000)  ;; 0.1 STX minimum
(define-constant late-fee-percent u5)  ;; 5% late fee
(define-constant max-installments u24)  ;; Maximum 24 installments

;; data vars
(define-data-var next-payment-id uint u1)
(define-data-var next-schedule-id uint u1)
(define-data-var total-payments uint u0)
(define-data-var total-amount-processed uint u0)

;; data maps

;; Payment schedules for reservations
(define-map payment-schedules uint {
  reservation-id: uint,
  customer: principal,
  merchant: principal,
  total-amount: uint,
  paid-amount: uint,
  remaining-amount: uint,
  installment-amount: uint,
  installments-paid: uint,
  total-installments: uint,
  next-due-date: uint,
  installment-period: uint,
  late-fees: uint,
  status: uint,  ;; 1=active, 2=completed, 3=cancelled
  created-at: uint
})

;; Individual payment records
(define-map payments uint {
  schedule-id: uint,
  reservation-id: uint,
  payer: principal,
  recipient: principal,
  amount: uint,
  late-fee: uint,
  installment-number: uint,
  payment-date: uint,
  due-date: uint,
  status: uint  ;; 1=pending, 2=paid, 3=overdue, 4=cancelled
})

;; Customer payment history
(define-map customer-payments principal (list 100 uint))

;; Merchant received payments
(define-map merchant-payments principal (list 200 uint))

;; Schedule to reservation mapping
(define-map reservation-schedules uint uint)

;; Payment receipts for completed payments
(define-map payment-receipts uint {
  payment-id: uint,
  transaction-hash: (buff 32),
  confirmed-at: uint,
  amount-paid: uint
})

;; public functions

;; Create payment schedule for a reservation
(define-public (create-payment-schedule 
  (reservation-id uint)
  (customer principal)
  (merchant principal)
  (remaining-amount uint)
  (installments uint)
  (installment-period uint))
  (let (
    (schedule-id (var-get next-schedule-id))
    (installment-amount (/ remaining-amount installments))
    (next-due (+ stacks-block-height installment-period))
  )
    ;; Validation
    (asserts! (> remaining-amount u0) err-invalid-amount)
    (asserts! (and (> installments u0) (<= installments max-installments)) err-invalid-schedule)
    (asserts! (> installment-period u0) err-invalid-schedule)
    (asserts! (>= installment-amount min-payment-amount) err-invalid-amount)
    (asserts! (is-none (map-get? reservation-schedules reservation-id)) err-already-paid)
    
    ;; Create payment schedule
    (map-set payment-schedules schedule-id {
      reservation-id: reservation-id,
      customer: customer,
      merchant: merchant,
      total-amount: remaining-amount,
      paid-amount: u0,
      remaining-amount: remaining-amount,
      installment-amount: installment-amount,
      installments-paid: u0,
      total-installments: installments,
      next-due-date: next-due,
      installment-period: installment-period,
      late-fees: u0,
      status: payment-status-pending,
      created-at: stacks-block-height
    })
    
    ;; Map reservation to schedule
    (map-set reservation-schedules reservation-id schedule-id)
    
    ;; Individual payment entries will be created as needed
    
    ;; Update counters
    (var-set next-schedule-id (+ schedule-id u1))
    
    (print { action: "create-payment-schedule", schedule-id: schedule-id, reservation-id: reservation-id, installments: installments })
    (ok schedule-id)
  )
)

;; Make an installment payment
(define-public (make-payment (payment-id uint))
  (let (
    (payment (unwrap! (map-get? payments payment-id) err-payment-not-found))
    (schedule (unwrap! (map-get? payment-schedules (get schedule-id payment)) err-payment-schedule-not-found))
    (payment-amount (get amount payment))
    (late-fee (if (> stacks-block-height (get due-date payment))
                  (/ (* payment-amount late-fee-percent) u100)
                  u0))
    (total-due (+ payment-amount late-fee))
    (customer-payments-list (default-to (list) (map-get? customer-payments tx-sender)))
    (merchant-payments-list (default-to (list) (map-get? merchant-payments (get recipient payment))))
  )
    ;; Validation
    (asserts! (is-eq tx-sender (get payer payment)) err-not-authorized)
    (asserts! (is-eq (get status payment) payment-status-pending) err-already-paid)
    (asserts! (>= (stx-get-balance tx-sender) total-due) err-insufficient-balance)
    
    ;; Transfer payment to merchant
    (try! (stx-transfer? total-due tx-sender (get recipient payment)))
    
    ;; Update payment record
    (map-set payments payment-id (merge payment {
      status: payment-status-paid,
      late-fee: late-fee,
      payment-date: stacks-block-height
    }))
    
    ;; Update payment schedule
    (map-set payment-schedules (get schedule-id payment) (merge schedule {
      paid-amount: (+ (get paid-amount schedule) total-due),
      remaining-amount: (- (get remaining-amount schedule) payment-amount),
      installments-paid: (+ (get installments-paid schedule) u1),
      late-fees: (+ (get late-fees schedule) late-fee),
      next-due-date: (if (< (+ (get installments-paid schedule) u1) (get total-installments schedule))
                         (+ stacks-block-height (get installment-period schedule))
                         u0)
    }))
    
    ;; Update customer and merchant payment lists
    (map-set customer-payments tx-sender 
             (unwrap! (as-max-len? (append customer-payments-list payment-id) u100) err-invalid-amount))
    (map-set merchant-payments (get recipient payment)
             (unwrap! (as-max-len? (append merchant-payments-list payment-id) u200) err-invalid-amount))
    
    ;; Create payment receipt
    (map-set payment-receipts payment-id {
      payment-id: payment-id,
      transaction-hash: 0x0000000000000000000000000000000000000000000000000000000000000000,  ;; Placeholder
      confirmed-at: stacks-block-height,
      amount-paid: total-due
    })
    
    ;; Update global counters
    (var-set total-payments (+ (var-get total-payments) u1))
    (var-set total-amount-processed (+ (var-get total-amount-processed) total-due))
    
    ;; Check if schedule is completed
    (if (is-eq (+ (get installments-paid schedule) u1) (get total-installments schedule))
        (map-set payment-schedules (get schedule-id payment) 
                 (merge (unwrap-panic (map-get? payment-schedules (get schedule-id payment))) { status: payment-status-paid }))
        true
    )
    
    (print { 
      action: "make-payment", 
      payment-id: payment-id, 
      amount: payment-amount, 
      late-fee: late-fee, 
      total-paid: total-due,
      schedule-completed: (is-eq (+ (get installments-paid schedule) u1) (get total-installments schedule))
    })
    (ok total-due)
  )
)

;; Mark payment as overdue (can be called by anyone after due date)
(define-public (mark-payment-overdue (payment-id uint))
  (let (
    (payment (unwrap! (map-get? payments payment-id) err-payment-not-found))
  )
    (asserts! (is-eq (get status payment) payment-status-pending) err-already-paid)
    (asserts! (> stacks-block-height (get due-date payment)) err-payment-overdue)
    
    (map-set payments payment-id (merge payment { status: payment-status-overdue }))
    
    (print { action: "mark-payment-overdue", payment-id: payment-id })
    (ok true)
  )
)

;; Cancel payment schedule (merchant or customer)
(define-public (cancel-payment-schedule (schedule-id uint))
  (let (
    (schedule (unwrap! (map-get? payment-schedules schedule-id) err-payment-schedule-not-found))
  )
    (asserts! (or (is-eq tx-sender (get customer schedule))
                  (is-eq tx-sender (get merchant schedule))
                  (is-eq tx-sender contract-owner)) err-not-authorized)
    
    ;; Update schedule status
    (map-set payment-schedules schedule-id (merge schedule { status: payment-status-cancelled }))
    
    (print { action: "cancel-payment-schedule", schedule-id: schedule-id, cancelled-by: tx-sender })
    (ok true)
  )
)

;; Get payment amount due with late fees
(define-public (get-payment-due (payment-id uint))
  (let (
    (payment (unwrap! (map-get? payments payment-id) err-payment-not-found))
    (base-amount (get amount payment))
    (late-fee (if (and (is-eq (get status payment) payment-status-pending)
                       (> stacks-block-height (get due-date payment)))
                  (/ (* base-amount late-fee-percent) u100)
                  u0))
  )
    (ok (+ base-amount late-fee))
  )
)

;; Create a payment entry for schedule (merchant or customer)
(define-public (create-payment-for-schedule (schedule-id uint) (amount uint))
  (let (
    (schedule (unwrap! (map-get? payment-schedules schedule-id) err-payment-schedule-not-found))
    (payment-id (var-get next-payment-id))
    (due-date (+ stacks-block-height (get installment-period schedule)))
  )
    (asserts! (or (is-eq tx-sender (get customer schedule))
                  (is-eq tx-sender (get merchant schedule))) err-not-authorized)
    (asserts! (> amount u0) err-invalid-amount)
    
    (map-set payments payment-id {
      schedule-id: schedule-id,
      reservation-id: (get reservation-id schedule),
      payer: (get customer schedule),
      recipient: (get merchant schedule),
      amount: amount,
      late-fee: u0,
      installment-number: (+ (get installments-paid schedule) u1),
      payment-date: u0,
      due-date: due-date,
      status: payment-status-pending
    })
    
    (var-set next-payment-id (+ payment-id u1))
    
    (print { action: "create-payment-for-schedule", schedule-id: schedule-id, payment-id: payment-id })
    (ok payment-id)
  )
)

;; Update payment due date (merchant only, for extensions)
(define-public (extend-payment-due-date (payment-id uint) (new-due-date uint))
  (let (
    (payment (unwrap! (map-get? payments payment-id) err-payment-not-found))
    (schedule (unwrap! (map-get? payment-schedules (get schedule-id payment)) err-payment-schedule-not-found))
  )
    (asserts! (is-eq tx-sender (get merchant schedule)) err-not-authorized)
    (asserts! (is-eq (get status payment) payment-status-pending) err-already-paid)
    (asserts! (> new-due-date stacks-block-height) err-invalid-amount)
    
    (map-set payments payment-id (merge payment { due-date: new-due-date }))
    
    (print { action: "extend-payment-due-date", payment-id: payment-id, new-due-date: new-due-date })
    (ok true)
  )
)

;; read only functions

;; Get payment schedule information
(define-read-only (get-payment-schedule (schedule-id uint))
  (map-get? payment-schedules schedule-id)
)

;; Get payment information
(define-read-only (get-payment (payment-id uint))
  (map-get? payments payment-id)
)

;; Get payment schedule by reservation ID
(define-read-only (get-schedule-by-reservation (reservation-id uint))
  (match (map-get? reservation-schedules reservation-id)
    schedule-id (map-get? payment-schedules schedule-id)
    none
  )
)

;; Get customer payment history
(define-read-only (get-customer-payment-history (customer principal))
  (default-to (list) (map-get? customer-payments customer))
)

;; Get merchant payment history
(define-read-only (get-merchant-payment-history (merchant principal))
  (default-to (list) (map-get? merchant-payments merchant))
)

;; Get payment receipt
(define-read-only (get-payment-receipt (payment-id uint))
  (map-get? payment-receipts payment-id)
)

;; Get next payment due for a schedule
(define-read-only (get-next-payment-due (schedule-id uint))
  (match (map-get? payment-schedules schedule-id)
    schedule (if (< (get installments-paid schedule) (get total-installments schedule))
                 (some (get next-due-date schedule))
                 none)
    none
  )
)

;; Calculate total amount still owed for a schedule
(define-read-only (get-remaining-balance (schedule-id uint))
  (match (map-get? payment-schedules schedule-id)
    schedule (some (get remaining-amount schedule))
    none
  )
)

;; Get total payments processed
(define-read-only (get-total-payments)
  (var-get total-payments)
)

;; Get total amount processed
(define-read-only (get-total-amount-processed)
  (var-get total-amount-processed)
)

;; Check if schedule is completed
(define-read-only (is-schedule-completed (schedule-id uint))
  (match (map-get? payment-schedules schedule-id)
    schedule (is-eq (get status schedule) payment-status-paid)
    false
  )
)

;; Get overdue payments for a schedule
(define-read-only (get-overdue-payments (schedule-id uint))
  (match (map-get? payment-schedules schedule-id)
    schedule (if (> stacks-block-height (get next-due-date schedule))
                 (some (get next-due-date schedule))
                 none)
    none
  )
)

;; private functions

;; Create a single payment entry when needed
(define-private (create-payment-entry (schedule-id uint) (payer principal) (recipient principal) (amount uint) (due-date uint))
  (let (
    (payment-id (var-get next-payment-id))
  )
    (map-set payments payment-id {
      schedule-id: schedule-id,
      reservation-id: u0,  ;; Will be set when needed
      payer: payer,
      recipient: recipient,
      amount: amount,
      late-fee: u0,
      installment-number: u1,  ;; Simplified for now
      payment-date: u0,
      due-date: due-date,
      status: payment-status-pending
    })
    (var-set next-payment-id (+ payment-id u1))
    (ok payment-id)
  )
)


;; Calculate late fee for overdue payment
(define-private (calculate-late-fee (amount uint) (days-overdue uint))
  (/ (* (* amount late-fee-percent) days-overdue) (* u100 u144))  ;; Assuming 144 blocks per day
)
