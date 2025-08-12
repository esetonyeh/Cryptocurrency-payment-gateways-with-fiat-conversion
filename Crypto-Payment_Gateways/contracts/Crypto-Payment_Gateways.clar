;; Cryptocurrency Payment Gateway with Fiat Conversion
;; A comprehensive smart contract for handling crypto payments with fiat conversion rates

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-OWNER-ONLY (err u100))
(define-constant ERR-INVALID-PAYMENT (err u101))
(define-constant ERR-INSUFFICIENT-BALANCE (err u102))
(define-constant ERR-PAYMENT-NOT-FOUND (err u103))
(define-constant ERR-ALREADY-PROCESSED (err u104))
(define-constant ERR-INVALID-RATE (err u105))
(define-constant ERR-MERCHANT-NOT-FOUND (err u106))

;; Data Variables
(define-data-var next-payment-id uint u1)
(define-data-var gateway-fee-percent uint u250) ;; 2.5% fee (250/10000)
(define-data-var timestamp-counter uint u1) ;; Simple timestamp counter

;; Exchange rates (stored as price per 1 STX in USD cents)
(define-map exchange-rates 
  { currency: (string-ascii 10) }
  { 
    rate: uint,           ;; Rate in cents (e.g., 12050 = $120.50)
    last-updated: uint    ;; Timestamp counter when updated
  }
)

;; Merchant accounts
(define-map merchants
  { merchant-id: (string-ascii 64) }
  {
    owner: principal,
    name: (string-ascii 100),
    webhook-url: (string-ascii 200),
    is-active: bool,
    total-volume: uint,
    fee-rate: uint  ;; Custom fee rate for this merchant
  }
)

;; Payment records
(define-map payments
  { payment-id: uint }
  {
    merchant-id: (string-ascii 64),
    customer: principal,
    amount-crypto: uint,      ;; Amount in micro-STX
    amount-fiat: uint,        ;; Amount in fiat cents
    fiat-currency: (string-ascii 10),
    status: (string-ascii 20), ;; "pending", "completed", "failed", "refunded"
    created-at: uint,         ;; Timestamp counter
    processed-at: (optional uint),
    reference: (string-ascii 100),
    metadata: (string-ascii 500)
  }
)

;; Merchant balances (in micro-STX)
(define-map merchant-balances
  { merchant-id: (string-ascii 64) }
  { balance: uint }
)

;; Payment confirmations
(define-map payment-confirmations
  { payment-id: uint }
  {
    confirmed-by: principal,
    confirmed-at: uint,
    transaction-hash: (buff 32)
  }
)

;; Public Functions

;; Register a new merchant
(define-public (register-merchant 
    (merchant-id (string-ascii 64))
    (name (string-ascii 100))
    (webhook-url (string-ascii 200)))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-OWNER-ONLY)
    (ok (map-set merchants
      { merchant-id: merchant-id }
      {
        owner: tx-sender,
        name: name,
        webhook-url: webhook-url,
        is-active: true,
        total-volume: u0,
        fee-rate: (var-get gateway-fee-percent)
      }
    ))
  )
)

;; Helper function to get current timestamp
(define-private (get-current-timestamp)
  (let ((current (var-get timestamp-counter)))
    (var-set timestamp-counter (+ current u1))
    current
  )
)

;; Update exchange rate (only owner)
(define-public (update-exchange-rate 
    (currency (string-ascii 10))
    (rate uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-OWNER-ONLY)
    (asserts! (> rate u0) ERR-INVALID-RATE)
    (ok (map-set exchange-rates
      { currency: currency }
      {
        rate: rate,
        last-updated: (get-current-timestamp)
      }
    ))
  )
)

;; Create a payment request
(define-public (create-payment
    (merchant-id (string-ascii 64))
    (amount-fiat uint)
    (fiat-currency (string-ascii 10))
    (reference (string-ascii 100))
    (metadata (string-ascii 500)))
  (let (
    (payment-id (var-get next-payment-id))
    (merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-FOUND))
    (exchange-rate (unwrap! (map-get? exchange-rates { currency: fiat-currency }) ERR-INVALID-RATE))
    (amount-crypto (/ (* amount-fiat u1000000) (get rate exchange-rate))) ;; Convert to micro-STX
  )
    (asserts! (get is-active merchant) ERR-MERCHANT-NOT-FOUND)
    (asserts! (> amount-fiat u0) ERR-INVALID-PAYMENT)
    
    ;; Create payment record
    (map-set payments
      { payment-id: payment-id }
      {
        merchant-id: merchant-id,
        customer: tx-sender,
        amount-crypto: amount-crypto,
        amount-fiat: amount-fiat,
        fiat-currency: fiat-currency,
        status: "pending",
        created-at: (get-current-timestamp),
        processed-at: none,
        reference: reference,
        metadata: metadata
      }
    )
    
    ;; Increment payment ID
    (var-set next-payment-id (+ payment-id u1))
    (ok payment-id)
  )
)

;; Process payment (transfer STX to contract)
(define-public (process-payment (payment-id uint))
  (let (
    (payment (unwrap! (map-get? payments { payment-id: payment-id }) ERR-PAYMENT-NOT-FOUND))
    (merchant (unwrap! (map-get? merchants { merchant-id: (get merchant-id payment) }) ERR-MERCHANT-NOT-FOUND))
    (amount (get amount-crypto payment))
    (fee-amount (/ (* amount (get fee-rate merchant)) u10000))
    (merchant-amount (- amount fee-amount))
    (current-balance (default-to u0 (get balance (map-get? merchant-balances { merchant-id: (get merchant-id payment) }))))
  )
    (asserts! (is-eq tx-sender (get customer payment)) ERR-OWNER-ONLY)
    (asserts! (is-eq (get status payment) "pending") ERR-ALREADY-PROCESSED)
    
    ;; Transfer STX to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update payment status
    (map-set payments
      { payment-id: payment-id }
      (merge payment {
        status: "completed",
        processed-at: (some (get-current-timestamp))
      })
    )
    
    ;; Update merchant balance
    (map-set merchant-balances
      { merchant-id: (get merchant-id payment) }
      { balance: (+ current-balance merchant-amount) }
    )
    
    ;; Update merchant total volume
    (map-set merchants
      { merchant-id: (get merchant-id payment) }
      (merge merchant {
        total-volume: (+ (get total-volume merchant) amount)
      })
    )
    
    (ok true)
  )
)

;; Merchant withdrawal
(define-public (withdraw-balance (merchant-id (string-ascii 64)) (amount uint))
  (let (
    (merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-FOUND))
    (balance-record (unwrap! (map-get? merchant-balances { merchant-id: merchant-id }) ERR-INSUFFICIENT-BALANCE))
    (current-balance (get balance balance-record))
  )
    (asserts! (is-eq tx-sender (get owner merchant)) ERR-OWNER-ONLY)
    (asserts! (>= current-balance amount) ERR-INSUFFICIENT-BALANCE)
    
    ;; Transfer STX to merchant
    (try! (as-contract (stx-transfer? amount tx-sender (get owner merchant))))
    
    ;; Update balance
    (map-set merchant-balances
      { merchant-id: merchant-id }
      { balance: (- current-balance amount) }
    )
    
    (ok amount)
  )
)

;; Refund payment (only merchant owner)
(define-public (refund-payment (payment-id uint))
  (let (
    (payment (unwrap! (map-get? payments { payment-id: payment-id }) ERR-PAYMENT-NOT-FOUND))
    (merchant (unwrap! (map-get? merchants { merchant-id: (get merchant-id payment) }) ERR-MERCHANT-NOT-FOUND))
    (amount (get amount-crypto payment))
  )
    (asserts! (is-eq tx-sender (get owner merchant)) ERR-OWNER-ONLY)
    (asserts! (is-eq (get status payment) "completed") ERR-INVALID-PAYMENT)
    
    ;; Transfer STX back to customer
    (try! (as-contract (stx-transfer? amount tx-sender (get customer payment))))
    
    ;; Update payment status
    (map-set payments
      { payment-id: payment-id }
      (merge payment {
        status: "refunded",
        processed-at: (some (get-current-timestamp))
      })
    )
    
    (ok true)
  )
)

;; Admin function to update gateway fee
(define-public (set-gateway-fee (new-fee-percent uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-OWNER-ONLY)
    (asserts! (<= new-fee-percent u1000) ERR-INVALID-RATE) ;; Max 10%
    (ok (var-set gateway-fee-percent new-fee-percent))
  )
)

;; Read-only functions

;; Get payment details
(define-read-only (get-payment (payment-id uint))
  (map-get? payments { payment-id: payment-id })
)

;; Get merchant details
(define-read-only (get-merchant (merchant-id (string-ascii 64)))
  (map-get? merchants { merchant-id: merchant-id })
)

;; Get merchant balance
(define-read-only (get-merchant-balance (merchant-id (string-ascii 64)))
  (default-to u0 (get balance (map-get? merchant-balances { merchant-id: merchant-id })))
)

;; Get exchange rate
(define-read-only (get-exchange-rate (currency (string-ascii 10)))
  (map-get? exchange-rates { currency: currency })
)

;; Calculate payment amount in crypto
(define-read-only (calculate-crypto-amount 
    (fiat-amount uint)
    (fiat-currency (string-ascii 10)))
  (match (map-get? exchange-rates { currency: fiat-currency })
    rate-data (some (/ (* fiat-amount u1000000) (get rate rate-data)))
    none
  )
)

;; Get payment status
(define-read-only (get-payment-status (payment-id uint))
  (match (map-get? payments { payment-id: payment-id })
    payment-data (some (get status payment-data))
    none
  )
)

;; Get gateway fee percentage
(define-read-only (get-gateway-fee)
  (var-get gateway-fee-percent)
)

;; Get next payment ID
(define-read-only (get-next-payment-id)
  (var-get next-payment-id)
)

;; Helper function to convert fiat to crypto with fee calculation
(define-read-only (quote-payment
    (merchant-id (string-ascii 64))
    (fiat-amount uint)
    (fiat-currency (string-ascii 10)))
  (match (map-get? merchants { merchant-id: merchant-id })
    merchant-data
      (match (map-get? exchange-rates { currency: fiat-currency })
        rate-data
          (let (
            (crypto-amount (/ (* fiat-amount u1000000) (get rate rate-data)))
            (fee-amount (/ (* crypto-amount (get fee-rate merchant-data)) u10000))
            (total-amount (+ crypto-amount fee-amount))
          )
            (some {
              crypto-amount: crypto-amount,
              fee-amount: fee-amount,
              total-amount: total-amount,
              exchange-rate: (get rate rate-data)
            })
          )
        none
      )
    none
  )
)

;; Initialize default exchange rates
(map-set exchange-rates { currency: "USD" } { rate: u120000, last-updated: u0 }) ;; $1200.00 per STX
(map-set exchange-rates { currency: "EUR" } { rate: u110000, last-updated: u0 }) ;; 1100.00 EUR per STX
(map-set exchange-rates { currency: "GBP" } { rate: u95000, last-updated: u0 })  ;; 950.00 GBP per STX