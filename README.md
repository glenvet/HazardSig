# HazardSig

A Stacks smart contract that scores financial risk-assessor accuracy by backtesting their predictions against realized volatility and loss events recorded on-chain.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Scoring Algorithm](#scoring-algorithm)
- [Contract Architecture](#contract-architecture)
  - [Constants](#constants)
  - [Data Structures](#data-structures)
  - [Admin Functions](#admin-functions)
  - [Assessor Functions](#assessor-functions)
  - [Oracle Functions](#oracle-functions)
  - [Resolution Functions](#resolution-functions)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Installation](#installation)
- [Deployment](#deployment)
- [Usage Walkthrough](#usage-walkthrough)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

HazardSig provides a permissionless, auditable reputation layer for financial risk assessors operating on the Stacks blockchain. Risk assessors register on-chain, submit forward-looking volatility and loss-probability predictions for any asset, and receive a basis-point score once approved oracles supply the realized market data after the prediction window closes.

All scoring is deterministic and transparent. Any party can audit a prediction and its outcome by reading the contract state directly.

---

## Features

- **Assessor registration** -- Any principal can register as a risk assessor with a unique on-chain identity.
- **Structured predictions** -- Assessors submit annualized volatility forecasts and loss-event probabilities for arbitrary asset identifiers (e.g., `BTC-USD`).
- **Oracle-sourced realized data** -- Contract-owner-approved oracles submit realized volatility and maximum drawdown data, keyed by asset and reference block for full auditability.
- **Automated backtesting score** -- On resolution, a deterministic scoring function compares predicted versus realized values and produces a basis-point score (0-10000).
- **Loss-event accuracy bonus** -- Assessors who correctly call a loss event receive a bonus on top of their volatility accuracy score.
- **Cumulative leaderboard** -- Each resolved prediction updates the assessor's running average score and leaderboard rank.
- **Score simulation** -- A read-only simulation function lets assessors preview their score against any hypothetical realized data before submitting.
- **Staleness protection** -- Oracle data older than 288 blocks (~2 days) is rejected.
- **Minimum resolution window** -- Predictions cannot be resolved until at least 144 blocks (~1 day) have elapsed.

---

## Scoring Algorithm

All values are expressed in **basis points** (bp), where 10 000 bp = 100%.

### Step 1 -- Volatility accuracy

```
vol_error_ratio = abs(predicted_vol - realized_vol) / realized_vol   (capped at 1.0)

if predicted_vol > realized_vol:
    vol_deduction = OVER_PRED_PENALTY_BP  * vol_error_ratio   ;; 2000 bp max
else:
    vol_deduction = UNDER_PRED_PENALTY_BP * vol_error_ratio   ;; 5000 bp max
```

Under-prediction is penalized more heavily than over-prediction because failing to anticipate realized risk is considered the more dangerous error.

### Step 2 -- Loss-event accuracy

| Loss occurred | Loss predicted (prob > 50%) | Result |
|---|---|---|
| Yes | Yes | +3000 bp bonus, no deduction |
| Yes | No | -5000 bp deduction |
| No | Yes | -1000 bp deduction (half of over-pred penalty) |
| No | No | no adjustment |

### Step 3 -- Final score

```
pre_bonus = max(10000 - vol_deduction - loss_deduction, 0)
final     = clamp(pre_bonus + loss_bonus, 0, 10000)
```

### Volatility bands

| Band | Range (annualized vol) | Numeric value |
|---|---|---|
| LOW | < 10% | 0 |
| MED | 10% - 30% | 1 |
| HIGH | 30% - 70% | 2 |
| EXTREME | > 70% | 3 |

---

## Contract Architecture

### Constants

| Constant | Value | Description |
|---|---|---|
| `MAX-SCORE-BP` | 10 000 | Maximum score per prediction |
| `OVER-PRED-PENALTY-BP` | 2 000 | Max penalty for over-predicting volatility |
| `UNDER-PRED-PENALTY-BP` | 5 000 | Max penalty for under-predicting volatility |
| `LOSS-EVENT-BONUS-BP` | 3 000 | Bonus for correctly predicting a loss event |
| `MIN-RESOLUTION-WINDOW` | 144 blocks | Minimum blocks before resolution (~1 day) |
| `MAX-ORACLE-STALENESS` | 288 blocks | Maximum oracle data age accepted (~2 days) |
| `VOL-BAND-LOW` | 1 000 bp | Upper threshold for LOW band |
| `VOL-BAND-MED` | 3 000 bp | Upper threshold for MED band |
| `VOL-BAND-HIGH` | 7 000 bp | Upper threshold for HIGH band |

---

### Data Structures

#### `assessors` map

Keyed by `assessor-id`.

| Field | Type | Description |
|---|---|---|
| `principal` | principal | Assessor's Stacks address |
| `name` | string-ascii 64 | Display name |
| `registered-at` | uint | Block height at registration |
| `total-score-bp` | uint | Cumulative basis-point score |
| `predictions-made` | uint | Total predictions submitted |
| `predictions-resolved` | uint | Total predictions resolved |
| `active` | bool | Active status flag |

#### `predictions` map

Keyed by `prediction-id`.

| Field | Type | Description |
|---|---|---|
| `assessor-id` | uint | Issuing assessor |
| `asset-id` | string-ascii 32 | Asset identifier (e.g., `BTC-USD`) |
| `created-at-block` | uint | Submission block height |
| `resolution-block` | uint | Earliest block at which resolution is valid |
| `predicted-vol-bp` | uint | Predicted annualized volatility (bp) |
| `predicted-loss-prob` | uint | Predicted loss probability (0-10000 bp) |
| `loss-threshold-bp` | uint | Drawdown bp threshold defining a loss event |
| `resolved` | bool | Whether the prediction has been resolved |
| `resolution-block-actual` | uint | Block at which resolution occurred |
| `realized-vol-bp` | uint | Realized volatility filled on resolution |
| `loss-event-occurred` | bool | Whether the loss threshold was breached |
| `score-bp` | uint | Computed score on resolution |
| `resolved-by` | optional principal | Resolver's address |

#### `realized-data` map

Keyed by `(asset-id, reference-block)`.

| Field | Type | Description |
|---|---|---|
| `oracle` | principal | Submitting oracle address |
| `submitted-at` | uint | Submission block height |
| `realized-vol-bp` | uint | Realized annualized volatility (bp) |
| `max-drawdown-bp` | uint | Maximum drawdown over the window (bp) |
| `data-block-start` | uint | Start of measurement window |
| `data-block-end` | uint | End of measurement window |

#### `oracles` map

Keyed by `oracle` principal.

| Field | Type | Description |
|---|---|---|
| `name` | string-ascii 64 | Oracle display name |
| `added-at` | uint | Block height when added |
| `submissions` | uint | Total data points submitted |
| `active` | bool | Active status flag |

#### `leaderboard` map

Keyed by `assessor-id`.

| Field | Type | Description |
|---|---|---|
| `avg-score-bp` | uint | Average score across all resolved predictions |
| `rank-score` | uint | Average score clamped to 0-10000 |

---

### Admin Functions

#### `add-oracle`

```clarity
(add-oracle (oracle-principal principal) (oracle-name (string-ascii 64)))
```

Registers a new oracle authorized to submit realized market data. Only callable by the contract owner. Returns `(ok true)` on success.

| Parameter | Type | Description |
|---|---|---|
| `oracle-principal` | principal | Stacks address of the oracle |
| `oracle-name` | string-ascii 64 | Human-readable oracle name |

**Errors:** `ERR-NOT-OWNER` (u100), `ERR-ORACLE-EXISTS` (u109)

---

#### `deactivate-oracle`

```clarity
(deactivate-oracle (oracle-principal principal))
```

Sets an oracle's `active` flag to `false`, preventing further data submissions. Only callable by the contract owner. Returns `(ok true)` on success.

| Parameter | Type | Description |
|---|---|---|
| `oracle-principal` | principal | Address of the oracle to deactivate |

**Errors:** `ERR-NOT-OWNER` (u100), `ERR-ORACLE-NOT-FOUND` (u110)

---

### Assessor Functions

#### `register-assessor`

```clarity
(register-assessor (assessor-name (string-ascii 64)))
```

Registers the calling principal as a risk assessor. Each principal may only register once. Returns `(ok assessor-id)` on success.

| Parameter | Type | Description |
|---|---|---|
| `assessor-name` | string-ascii 64 | Display name for the assessor (must be non-empty) |

**Errors:** `ERR-ASSESSOR-EXISTS` (u102), `ERR-INVALID-PARAMS` (u108)

---

#### `submit-prediction`

```clarity
(submit-prediction
  (asset-id            (string-ascii 32))
  (resolution-window   uint)
  (predicted-vol-bp    uint)
  (predicted-loss-prob uint)
  (loss-threshold-bp   uint))
```

Submits a new risk prediction for an asset. The calling principal must be a registered assessor. Returns `(ok prediction-id)` on success.

| Parameter | Type | Description |
|---|---|---|
| `asset-id` | string-ascii 32 | Asset identifier, e.g., `BTC-USD` |
| `resolution-window` | uint | Blocks until resolution is permitted (minimum 144) |
| `predicted-vol-bp` | uint | Annualized volatility forecast in basis points |
| `predicted-loss-prob` | uint | Probability of a loss event (0-10000 bp) |
| `loss-threshold-bp` | uint | Drawdown in bp that constitutes a loss event |

**Errors:** `ERR-ASSESSOR-NOT-FOUND` (u103), `ERR-INVALID-PARAMS` (u108)

---

### Oracle Functions

#### `submit-realized-data`

```clarity
(submit-realized-data
  (asset-id         (string-ascii 32))
  (reference-block  uint)
  (realized-vol-bp  uint)
  (max-drawdown-bp  uint)
  (data-block-start uint)
  (data-block-end   uint))
```

Submits realized market data for a given asset and reference block. Only callable by active oracles. The reference block must be at or before the current block and no older than `MAX-ORACLE-STALENESS` (288 blocks). Returns `(ok true)` on success.

| Parameter | Type | Description |
|---|---|---|
| `asset-id` | string-ascii 32 | Asset identifier |
| `reference-block` | uint | Canonical block height for this data point |
| `realized-vol-bp` | uint | Realized annualized volatility in basis points |
| `max-drawdown-bp` | uint | Maximum drawdown observed over the window in basis points |
| `data-block-start` | uint | Start block of the measurement window |
| `data-block-end` | uint | End block of the measurement window |

**Errors:** `ERR-NOT-AUTHORIZED` (u101), `ERR-INVALID-PARAMS` (u108), `ERR-STALE-DATA` (u111)

---

### Resolution Functions

#### `resolve-prediction`

```clarity
(resolve-prediction (prediction-id uint) (reference-block uint))
```

Resolves a prediction by matching it against on-chain realized data. Callable by any active oracle or the contract owner once the prediction's resolution window has elapsed. Computes and stores the score, updates the assessor's cumulative stats, and refreshes the leaderboard. Returns `(ok score-bp)` on success.

| Parameter | Type | Description |
|---|---|---|
| `prediction-id` | uint | ID of the prediction to resolve |
| `reference-block` | uint | Reference block of the oracle data to use |

**Errors:** `ERR-NOT-AUTHORIZED` (u101), `ERR-PREDICTION-NOT-FOUND` (u104), `ERR-ALREADY-RESOLVED` (u105), `ERR-WINDOW-NOT-CLOSED` (u107)

---

### Read-Only Functions

#### `get-assessor`

```clarity
(get-assessor (assessor-id uint))
```

Returns the full assessor record for a given `assessor-id`, or `none` if not found.

---

#### `get-assessor-by-principal`

```clarity
(get-assessor-by-principal (who principal))
```

Returns the assessor record for the given principal, or `none` if not registered.

---

#### `get-prediction`

```clarity
(get-prediction (prediction-id uint))
```

Returns the full prediction record for the given ID, or `none` if not found.

---

#### `get-realized-data`

```clarity
(get-realized-data (asset-id (string-ascii 32)) (reference-block uint))
```

Returns the oracle-submitted realized data for a given asset and reference block, or `none` if not found.

---

#### `get-leaderboard-entry`

```clarity
(get-leaderboard-entry (assessor-id uint))
```

Returns the leaderboard entry (average score and rank score) for the given assessor, or `none` if the assessor has no resolved predictions.

---

#### `get-oracle-info`

```clarity
(get-oracle-info (oracle-principal principal))
```

Returns oracle metadata for the given principal, or `none` if not registered.

---

#### `get-contract-stats`

```clarity
(get-contract-stats)
```

Returns a tuple with global contract statistics.

```clarity
{
  total-predictions:  uint,
  total-resolved:     uint,
  next-prediction-id: uint,
  total-assessors:    uint,
  current-block:      uint
}
```

---

#### `simulate-score`

```clarity
(simulate-score
  (predicted-vol-bp    uint)
  (realized-vol-bp-val uint)
  (predicted-loss-prob uint)
  (loss-threshold-bp   uint)
  (loss-occurred       bool))
```

Runs the scoring algorithm against hypothetical inputs without modifying chain state. Useful for assessors previewing expected scores before committing a prediction. Returns a `uint` score in basis points.

---

#### `get-vol-band`

```clarity
(get-vol-band (vol-bp uint))
```

Returns the volatility band category (`u0`=LOW, `u1`=MED, `u2`=HIGH, `u3`=EXTREME) for a given volatility value in basis points.

---

#### `check-oracle`

```clarity
(check-oracle (who principal))
```

Returns `true` if the given principal is a currently active oracle, `false` otherwise.

---

#### `is-resolution-ready`

```clarity
(is-resolution-ready (prediction-id uint))
```

Returns `true` if the prediction exists, is unresolved, and its resolution window has elapsed.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | `ERR-NOT-OWNER` | Caller is not the contract owner |
| u101 | `ERR-NOT-AUTHORIZED` | Caller is not an active oracle |
| u102 | `ERR-ASSESSOR-EXISTS` | Principal is already registered as an assessor |
| u103 | `ERR-ASSESSOR-NOT-FOUND` | No assessor found for this principal |
| u104 | `ERR-PREDICTION-NOT-FOUND` | Prediction ID does not exist or oracle data missing |
| u105 | `ERR-ALREADY-RESOLVED` | Prediction has already been resolved |
| u106 | `ERR-NOT-RESOLVED` | Prediction has not been resolved yet |
| u107 | `ERR-WINDOW-NOT-CLOSED` | Resolution window has not elapsed |
| u108 | `ERR-INVALID-PARAMS` | One or more parameters failed validation |
| u109 | `ERR-ORACLE-EXISTS` | Oracle principal is already registered |
| u110 | `ERR-ORACLE-NOT-FOUND` | Oracle principal is not registered |
| u111 | `ERR-STALE-DATA` | Oracle reference block is older than MAX-ORACLE-STALENESS |
| u112 | `ERR-SCORE-OVERFLOW` | Reserved for score overflow guard |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (optional, for off-chain tooling)
- A Stacks wallet (e.g., [Leather](https://leather.io/)) for mainnet or testnet deployment

### Clone and initialize

```bash
git clone https://github.com/your-org/hazardsig.git
cd hazardsig
clarinet check
```

`clarinet check` compiles the contract and reports any syntax or type errors.

### Run tests

```bash
clarinet test
```

### Start a local devnet

```bash
clarinet devnet start
```

This launches a local Stacks node with a pre-funded deployer account.

---

## Deployment

### Testnet

1. Configure your deployer account in `settings/Testnet.toml` with a funded mnemonic or private key.

2. Deploy to the Stacks testnet:

```bash
clarinet deployments apply --testnet
```

3. Confirm the deployment transaction on the [Stacks Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet

1. Configure your deployer account in `settings/Mainnet.toml`.

2. Review the deployment plan generated by Clarinet:

```bash
clarinet deployments generate --mainnet
```

3. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

4. Confirm the transaction on the [Stacks Explorer](https://explorer.hiro.so/).

---

## Usage Walkthrough

The following sequence illustrates a complete prediction lifecycle.

### 1. Contract owner adds an oracle

```clarity
(contract-call? .hazardsig add-oracle
  'SP3FBR2AGK5H9QBDH3EEN6DF8EK8JY7RX8QJ5SVTE
  "Chainlink-BTC-Vol")
```

### 2. Assessor registers

```clarity
(contract-call? .hazardsig register-assessor "Alpha Risk Partners")
```

Returns the new `assessor-id`, e.g., `(ok u1)`.

### 3. Assessor submits a prediction

```clarity
(contract-call? .hazardsig submit-prediction
  "BTC-USD"    ;; asset-id
  u144         ;; resolution-window (144 blocks, ~1 day)
  u4500        ;; predicted-vol-bp (45% annualized)
  u6000        ;; predicted-loss-prob (60% chance of a loss event)
  u1000        ;; loss-threshold-bp (10% drawdown = loss event)
)
```

Returns `(ok prediction-id)`, e.g., `(ok u1)`.

### 4. Oracle submits realized data after the window closes

```clarity
(contract-call? .hazardsig submit-realized-data
  "BTC-USD"    ;; asset-id
  u200         ;; reference-block
  u3800        ;; realized-vol-bp (38% annualized)
  u1200        ;; max-drawdown-bp (12% max drawdown -- exceeds threshold)
  u56          ;; data-block-start
  u200         ;; data-block-end
)
```

### 5. Oracle resolves the prediction

```clarity
(contract-call? .hazardsig resolve-prediction u1 u200)
```

Returns `(ok score-bp)`. The assessor's leaderboard entry is updated automatically.

### 6. Read the result

```clarity
(contract-call? .hazardsig get-prediction u1)
(contract-call? .hazardsig get-leaderboard-entry u1)
```

### 7. Simulate a score before submitting

```clarity
(contract-call? .hazardsig simulate-score
  u4500    ;; predicted-vol-bp
  u3800    ;; realized-vol-bp
  u6000    ;; predicted-loss-prob
  u1000    ;; loss-threshold-bp
  true     ;; loss-occurred
)
```

---

## Security Considerations

- **Oracle trust model** -- All realized data originates from contract-owner-approved oracle principals. The integrity of scoring is contingent on oracle honesty. Consider a multisig owner or a time-locked governance mechanism for production deployments.
- **Single resolution** -- Predictions can only be resolved once. The resolved flag is checked before any state mutation to prevent re-entrancy or double-resolution attacks.
- **Staleness guard** -- Oracle data submitted more than 288 blocks after the reference block is rejected, limiting the ability to supply retroactively manipulated data.
- **No STX transfers** -- This contract does not hold or transfer any STX or SIP-010 tokens. There is no financial custody risk within the contract itself.
- **Integer arithmetic** -- All arithmetic is performed with unsigned integers. Division by zero is avoided by substituting a denominator of `u1` when realized volatility is zero. Score overflow is prevented by the `clamp` helper.
- **Assessor impersonation** -- Registration is keyed to `tx-sender`. A principal cannot register on behalf of another address.

---

## License

This project is released under the MIT License. See [LICENSE](LICENSE) for details.