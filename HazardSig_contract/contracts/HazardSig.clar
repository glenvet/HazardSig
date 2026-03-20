;; HazardSig - Financial Risk-Assessor Accuracy Scoring Contract
;; Scores risk assessors by backtesting their predictions against
;; realized volatility and loss events on the Stacks blockchain.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-AUTHORIZED        (err u101))
(define-constant ERR-ASSESSOR-EXISTS       (err u102))
(define-constant ERR-ASSESSOR-NOT-FOUND    (err u103))
(define-constant ERR-PREDICTION-NOT-FOUND  (err u104))
(define-constant ERR-ALREADY-RESOLVED      (err u105))
(define-constant ERR-NOT-RESOLVED          (err u106))
(define-constant ERR-WINDOW-NOT-CLOSED     (err u107))
(define-constant ERR-INVALID-PARAMS        (err u108))
(define-constant ERR-ORACLE-EXISTS         (err u109))
(define-constant ERR-ORACLE-NOT-FOUND      (err u110))
(define-constant ERR-STALE-DATA            (err u111))
(define-constant ERR-SCORE-OVERFLOW        (err u112))

;; Scoring constants (basis points, 1 bp = 0.01%)
;; Max score per prediction: 10000 bp = 100%
(define-constant MAX-SCORE-BP           u10000)
;; Penalty applied when predicted volatility >> realized (over-predicted risk)
(define-constant OVER-PRED-PENALTY-BP   u2000)
;; Penalty applied when predicted volatility << realized (under-predicted risk)
(define-constant UNDER-PRED-PENALTY-BP  u5000)
;; Bonus for correctly predicting a loss event
(define-constant LOSS-EVENT-BONUS-BP    u3000)
;; Minimum window (in blocks) before a prediction can be resolved
(define-constant MIN-RESOLUTION-WINDOW  u144)   ;; ~1 day
;; Maximum staleness for oracle data (in blocks)
(define-constant MAX-ORACLE-STALENESS   u288)   ;; ~2 days

;; Volatility bands (in basis points of annualized vol)
;; LOW     : < 1000 bp  (< 10% annualized)
;; MED     : 1000-3000  (10-30%)
;; HIGH    : 3000-7000  (30-70%)
;; EXTREME : > 7000     (> 70%)
(define-constant VOL-BAND-LOW     u1000)
(define-constant VOL-BAND-MED     u3000)
(define-constant VOL-BAND-HIGH    u7000)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var next-prediction-id uint u1)
(define-data-var next-assessor-id    uint u1)
(define-data-var total-predictions   uint u0)
(define-data-var total-resolved      uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Registered risk assessors
(define-map assessors
  { assessor-id: uint }
  {
    principal:            principal,
    name:                 (string-ascii 64),
    registered-at:        uint,
    total-score-bp:       uint,   ;; cumulative score in basis points
    predictions-made:     uint,
    predictions-resolved: uint,
    active:               bool
  }
)

;; Reverse lookup: principal -> assessor-id
(define-map assessor-by-principal
  { who: principal }
  { assessor-id: uint }
)

;; Approved oracles for submitting realized data
(define-map oracles
  { oracle: principal }
  {
    name:        (string-ascii 64),
    added-at:    uint,
    submissions: uint,
    active:      bool
  }
)

;; Risk predictions made by assessors.
;; Predicted volatility is expressed in basis points (annualized).
;; Predicted loss probability is 0-10000 (basis points of 100%).
(define-map predictions
  { prediction-id: uint }
  {
    assessor-id:             uint,
    asset-id:                (string-ascii 32),  ;; e.g. "BTC-USD"
    created-at-block:        uint,
    resolution-block:        uint,               ;; block after which resolution is valid
    predicted-vol-bp:        uint,               ;; predicted annualized volatility in bp
    predicted-loss-prob:     uint,               ;; predicted loss probability (0-10000 bp)
    loss-threshold-bp:       uint,               ;; drawdown bp that constitutes a loss event
    resolved:                bool,
    resolution-block-actual: uint,
    realized-vol-bp:         uint,               ;; filled on resolution
    loss-event-occurred:     bool,               ;; filled on resolution
    score-bp:                uint,               ;; computed score on resolution
    resolved-by:             (optional principal)
  }
)

;; Realized market data submitted by oracles.
;; Keyed by (asset-id, reference-block) for auditability.
(define-map realized-data
  { asset-id: (string-ascii 32), reference-block: uint }
  {
    oracle:           principal,
    submitted-at:     uint,
    realized-vol-bp:  uint,
    max-drawdown-bp:  uint,   ;; max drawdown over the window in bp
    data-block-start: uint,
    data-block-end:   uint
  }
)

;; Leaderboard entry keyed by assessor-id for easy sorted retrieval
(define-map leaderboard
  { assessor-id: uint }
  {
    avg-score-bp: uint,   ;; average score across resolved predictions
    rank-score:   uint    ;; clamped to 0-10000
  }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

;; Compute absolute difference of two uints
(define-private (abs-diff (a uint) (b uint))
  (if (>= a b) (- a b) (- b a))
)

;; Clamp a uint to [0, max-val]
(define-private (clamp (val uint) (max-val uint))
  (if (> val max-val) max-val val)
)

;; Determine the volatility band for a given vol value in bp.
;; Returns 0=LOW, 1=MED, 2=HIGH, 3=EXTREME
(define-private (vol-band (vol-bp uint))
  (if (< vol-bp VOL-BAND-LOW)
    u0
    (if (< vol-bp VOL-BAND-MED)
      u1
      (if (< vol-bp VOL-BAND-HIGH)
        u2
        u3
      )
    )
  )
)

;; Core scoring logic. Returns a score in basis points (0-10000).
;;
;; Algorithm:
;;  1. Start with MAX-SCORE-BP.
;;  2. Compute volatility error = abs(predicted - realized) / realized (capped at 1).
;;     Deduct proportional penalty:
;;       - Over-prediction (predicted > realized): OVER-PRED-PENALTY-BP * error-ratio
;;       - Under-prediction (predicted < realized): UNDER-PRED-PENALTY-BP * error-ratio
;;  3. If loss occurred and was predicted (predicted-loss-prob > 5000 bp), add bonus.
;;  4. If loss occurred but was NOT predicted, apply under-pred penalty.
;;  5. If no loss but loss was predicted, apply half the over-pred penalty.
(define-private (compute-score
    (predicted-vol-bp    uint)
    (realized-vol-bp-val uint)
    (predicted-loss-prob uint)
    (loss-threshold-bp   uint)
    (loss-occurred       bool)
  )
  (let
    (
      ;; Volatility accuracy
      (denom (if (> realized-vol-bp-val u0) realized-vol-bp-val u1))
      (vol-diff (abs-diff predicted-vol-bp realized-vol-bp-val))
      (raw-error-bp (/ (* vol-diff MAX-SCORE-BP) denom))
      (error-bp (clamp raw-error-bp MAX-SCORE-BP))

      (vol-deduction
        (if (> predicted-vol-bp realized-vol-bp-val)
          (/ (* OVER-PRED-PENALTY-BP error-bp) MAX-SCORE-BP)
          (/ (* UNDER-PRED-PENALTY-BP error-bp) MAX-SCORE-BP)
        )
      )

      ;; Loss event accuracy -- "predicted loss" means prob > 50%
      (predicted-loss (> predicted-loss-prob u5000))

      (loss-deduction
        (if loss-occurred
          (if predicted-loss
            u0
            UNDER-PRED-PENALTY-BP
          )
          (if predicted-loss
            (/ OVER-PRED-PENALTY-BP u2)
            u0
          )
        )
      )

      ;; Bonus for correctly calling a loss event
      (loss-bonus
        (if (and loss-occurred predicted-loss)
          LOSS-EVENT-BONUS-BP
          u0
        )
      )

      (total-deduction (+ vol-deduction loss-deduction))

      (pre-bonus-score
        (if (>= MAX-SCORE-BP total-deduction)
          (- MAX-SCORE-BP total-deduction)
          u0
        )
      )
      (final-score (clamp (+ pre-bonus-score loss-bonus) MAX-SCORE-BP))
    )
    final-score
  )
)

;; Check that the caller is an active oracle
(define-private (is-active-oracle (who principal))
  (match (map-get? oracles { oracle: who })
    oracle-data (get active oracle-data)
    false
  )
)

;; Return the assessor-id for a principal, if registered
(define-private (get-assessor-id-for (who principal))
  (match (map-get? assessor-by-principal { who: who })
    entry (some (get assessor-id entry))
    none
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

;; Add an approved oracle
(define-public (add-oracle (oracle-principal principal) (oracle-name (string-ascii 64)))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-none (map-get? oracles { oracle: oracle-principal })) ERR-ORACLE-EXISTS)
    (map-set oracles
      { oracle: oracle-principal }
      {
        name:        oracle-name,
        added-at:    stacks-block-height,
        submissions: u0,
        active:      true
      }
    )
    (ok true)
  )
)

;; Deactivate an oracle
(define-public (deactivate-oracle (oracle-principal principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (match (map-get? oracles { oracle: oracle-principal })
      oracle-data
        (begin
          (map-set oracles
            { oracle: oracle-principal }
            (merge oracle-data { active: false })
          )
          (ok true)
        )
      ERR-ORACLE-NOT-FOUND
    )
  )
)

;; ============================================================
;; ASSESSOR REGISTRATION
;; ============================================================

(define-public (register-assessor (assessor-name (string-ascii 64)))
  (let
    (
      (new-id (var-get next-assessor-id))
    )
    (asserts! (is-none (map-get? assessor-by-principal { who: tx-sender })) ERR-ASSESSOR-EXISTS)
    (asserts! (> (len assessor-name) u0) ERR-INVALID-PARAMS)
    (map-set assessors
      { assessor-id: new-id }
      {
        principal:            tx-sender,
        name:                 assessor-name,
        registered-at:        stacks-block-height,
        total-score-bp:       u0,
        predictions-made:     u0,
        predictions-resolved: u0,
        active:               true
      }
    )
    (map-set assessor-by-principal
      { who: tx-sender }
      { assessor-id: new-id }
    )
    (var-set next-assessor-id (+ new-id u1))
    (ok new-id)
  )
)

;; ============================================================
;; PREDICTION SUBMISSION
;; ============================================================

;; Submit a new risk prediction.
;;
;; Parameters:
;;   asset-id            - Asset identifier string (e.g. "BTC-USD")
;;   resolution-window   - Blocks until prediction resolves (min MIN-RESOLUTION-WINDOW)
;;   predicted-vol-bp    - Predicted annualized volatility in basis points
;;   predicted-loss-prob - Probability of a loss event (0-10000 bp)
;;   loss-threshold-bp   - Drawdown in bp that constitutes a loss event
(define-public (submit-prediction
    (asset-id            (string-ascii 32))
    (resolution-window   uint)
    (predicted-vol-bp    uint)
    (predicted-loss-prob uint)
    (loss-threshold-bp   uint)
  )
  (let
    (
      (pred-id         (var-get next-prediction-id))
      (assessor-id-opt (get-assessor-id-for tx-sender))
    )
    (asserts! (is-some assessor-id-opt) ERR-ASSESSOR-NOT-FOUND)
    (asserts! (>= resolution-window MIN-RESOLUTION-WINDOW) ERR-INVALID-PARAMS)
    (asserts! (<= predicted-loss-prob MAX-SCORE-BP) ERR-INVALID-PARAMS)
    (asserts! (> (len asset-id) u0) ERR-INVALID-PARAMS)
    (let
      (
        (assessor-id      (unwrap-panic assessor-id-opt))
        (resolution-block (+ stacks-block-height resolution-window))
      )
      (map-set predictions
        { prediction-id: pred-id }
        {
          assessor-id:             assessor-id,
          asset-id:                asset-id,
          created-at-block:        stacks-block-height,
          resolution-block:        resolution-block,
          predicted-vol-bp:        predicted-vol-bp,
          predicted-loss-prob:     predicted-loss-prob,
          loss-threshold-bp:       loss-threshold-bp,
          resolved:                false,
          resolution-block-actual: u0,
          realized-vol-bp:         u0,
          loss-event-occurred:     false,
          score-bp:                u0,
          resolved-by:             none
        }
      )
      ;; Increment assessor prediction count
      (match (map-get? assessors { assessor-id: assessor-id })
        assr
          (map-set assessors
            { assessor-id: assessor-id }
            (merge assr { predictions-made: (+ (get predictions-made assr) u1) })
          )
        false
      )
      (var-set next-prediction-id (+ pred-id u1))
      (var-set total-predictions  (+ (var-get total-predictions) u1))
      (ok pred-id)
    )
  )
)

;; ============================================================
;; ORACLE DATA SUBMISSION
;; ============================================================

;; Oracles submit realized market data for an asset over a block range.
;;
;; Parameters:
;;   asset-id          - Asset identifier string
;;   reference-block   - Canonical block for this data point (must be <= current block)
;;   realized-vol-bp   - Realized annualized volatility (basis points)
;;   max-drawdown-bp   - Maximum drawdown observed in the window (basis points)
;;   data-block-start  - Start of the measurement window
;;   data-block-end    - End of the measurement window
(define-public (submit-realized-data
    (asset-id         (string-ascii 32))
    (reference-block  uint)
    (realized-vol-bp  uint)
    (max-drawdown-bp  uint)
    (data-block-start uint)
    (data-block-end   uint)
  )
  (begin
    (asserts! (is-active-oracle tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (> (len asset-id) u0) ERR-INVALID-PARAMS)
    (asserts! (<= data-block-start data-block-end) ERR-INVALID-PARAMS)
    (asserts! (<= reference-block stacks-block-height) ERR-INVALID-PARAMS)
    ;; Reject if the reference block is older than MAX-ORACLE-STALENESS
    (asserts!
      (<= (- stacks-block-height reference-block) MAX-ORACLE-STALENESS)
      ERR-STALE-DATA
    )
    (map-set realized-data
      { asset-id: asset-id, reference-block: reference-block }
      {
        oracle:           tx-sender,
        submitted-at:     stacks-block-height,
        realized-vol-bp:  realized-vol-bp,
        max-drawdown-bp:  max-drawdown-bp,
        data-block-start: data-block-start,
        data-block-end:   data-block-end
      }
    )
    ;; Increment oracle submission count
    (match (map-get? oracles { oracle: tx-sender })
      odata
        (map-set oracles
          { oracle: tx-sender }
          (merge odata { submissions: (+ (get submissions odata) u1) })
        )
      false
    )
    (ok true)
  )
)

;; ============================================================
;; PREDICTION RESOLUTION
;; ============================================================

;; Resolve a prediction by matching it with oracle realized data.
;; Can be called by any active oracle or the contract owner once the
;; resolution window has elapsed.
;;
;; Parameters:
;;   prediction-id   - ID of the prediction to resolve
;;   reference-block - The oracle data reference block covering this window
(define-public (resolve-prediction
    (prediction-id   uint)
    (reference-block uint)
  )
  (begin
    (asserts!
      (or (is-active-oracle tx-sender) (is-eq tx-sender CONTRACT-OWNER))
      ERR-NOT-AUTHORIZED
    )
    (match (map-get? predictions { prediction-id: prediction-id })
      pred
        (begin
          (asserts! (not (get resolved pred)) ERR-ALREADY-RESOLVED)
          (asserts!
            (>= stacks-block-height (get resolution-block pred))
            ERR-WINDOW-NOT-CLOSED
          )
          (match (map-get? realized-data
              { asset-id: (get asset-id pred), reference-block: reference-block })
            rdata
              (let
                (
                  (loss-occurred
                    (>= (get max-drawdown-bp rdata) (get loss-threshold-bp pred))
                  )
                  (score
                    (compute-score
                      (get predicted-vol-bp pred)
                      (get realized-vol-bp  rdata)
                      (get predicted-loss-prob pred)
                      (get loss-threshold-bp   pred)
                      loss-occurred
                    )
                  )
                  (assessor-id (get assessor-id pred))
                )
                ;; Update prediction record
                (map-set predictions
                  { prediction-id: prediction-id }
                  (merge pred
                    {
                      resolved:                true,
                      resolution-block-actual: stacks-block-height,
                      realized-vol-bp:         (get realized-vol-bp rdata),
                      loss-event-occurred:     loss-occurred,
                      score-bp:                score,
                      resolved-by:             (some tx-sender)
                    }
                  )
                )
                ;; Update assessor cumulative stats and leaderboard
                (match (map-get? assessors { assessor-id: assessor-id })
                  assr
                    (let
                      (
                        (new-total    (+ (get total-score-bp       assr) score))
                        (new-resolved (+ (get predictions-resolved assr) u1))
                        (avg-score
                          (if (> new-resolved u0)
                            (/ new-total new-resolved)
                            u0
                          )
                        )
                      )
                      (map-set assessors
                        { assessor-id: assessor-id }
                        (merge assr
                          {
                            total-score-bp:       new-total,
                            predictions-resolved: new-resolved
                          }
                        )
                      )
                      (map-set leaderboard
                        { assessor-id: assessor-id }
                        {
                          avg-score-bp: avg-score,
                          rank-score:   (clamp avg-score MAX-SCORE-BP)
                        }
                      )
                    )
                  false
                )
                (var-set total-resolved (+ (var-get total-resolved) u1))
                (ok score)
              )
            ERR-PREDICTION-NOT-FOUND
          )
        )
      ERR-PREDICTION-NOT-FOUND
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

;; Get assessor details by ID
(define-read-only (get-assessor (assessor-id uint))
  (map-get? assessors { assessor-id: assessor-id })
)

;; Get assessor details by principal
(define-read-only (get-assessor-by-principal (who principal))
  (match (map-get? assessor-by-principal { who: who })
    entry (map-get? assessors { assessor-id: (get assessor-id entry) })
    none
  )
)

;; Get prediction details by ID
(define-read-only (get-prediction (prediction-id uint))
  (map-get? predictions { prediction-id: prediction-id })
)

;; Get realized data for an asset at a reference block
(define-read-only (get-realized-data (asset-id (string-ascii 32)) (reference-block uint))
  (map-get? realized-data { asset-id: asset-id, reference-block: reference-block })
)

;; Get leaderboard entry for an assessor
(define-read-only (get-leaderboard-entry (assessor-id uint))
  (map-get? leaderboard { assessor-id: assessor-id })
)

;; Get oracle info
(define-read-only (get-oracle-info (oracle-principal principal))
  (map-get? oracles { oracle: oracle-principal })
)

;; Get global contract statistics
(define-read-only (get-contract-stats)
  {
    total-predictions:  (var-get total-predictions),
    total-resolved:     (var-get total-resolved),
    next-prediction-id: (var-get next-prediction-id),
    total-assessors:    (- (var-get next-assessor-id) u1),
    current-block:      stacks-block-height
  }
)

;; Simulate a score without changing on-chain state.
;; Useful for assessors previewing their score before submitting.
(define-read-only (simulate-score
    (predicted-vol-bp    uint)
    (realized-vol-bp-val uint)
    (predicted-loss-prob uint)
    (loss-threshold-bp   uint)
    (loss-occurred       bool)
  )
  (compute-score
    predicted-vol-bp
    realized-vol-bp-val
    predicted-loss-prob
    loss-threshold-bp
    loss-occurred
  )
)

;; Return the volatility band category for a given vol in bp.
;; 0=LOW (<10%), 1=MED (10-30%), 2=HIGH (30-70%), 3=EXTREME (>70%)
(define-read-only (get-vol-band (vol-bp uint))
  (vol-band vol-bp)
)

;; Check whether a given principal is an active oracle
(define-read-only (check-oracle (who principal))
  (is-active-oracle who)
)

;; Check whether a prediction window has closed and the prediction is unresolved
(define-read-only (is-resolution-ready (prediction-id uint))
  (match (map-get? predictions { prediction-id: prediction-id })
    pred
      (and
        (not (get resolved pred))
        (>= stacks-block-height (get resolution-block pred))
      )
    false
  )
)
