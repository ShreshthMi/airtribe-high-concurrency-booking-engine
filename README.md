# High-Concurrency Booking Engine (BookMyShow-style)

Airtribe Data Modelling core project. A ticketing backend where thousands of users
compete for the same seats: seat-level locking prevents double-booking, holds expire
automatically, and payment webhooks are processed idempotently.

All SQL is plain MySQL 8 and was run on **MySQL 8.0.46** (InnoDB).

| File | What it contains |
|---|---|
| [`sql/01_schema.sql`](sql/01_schema.sql) | **P1** – `CREATE TABLE` for every entity, keys, indexes, constraints |
| [`sql/02_seed.sql`](sql/02_seed.sql) | **P1** – sample rows (cities, theatres, screens, 160 seats, movies, 10 shows, inventory, a confirmed booking + payment) |
| [`sql/03_p2_shows_by_theatre_date.sql`](sql/03_p2_shows_by_theatre_date.sql) | **P2** – shows at a theatre on a date, with timings |
| [`sql/04_concurrency_procedures.sql`](sql/04_concurrency_procedures.sql) | **P1 (concurrency)** – hold seats, idempotent payment webhook, hold-expiry sweeper |
| [`tests/concurrency_test.sh`](tests/concurrency_test.sh) | 100 parallel clients racing for the same seats + duplicate webhooks + hold expiry + payment guards |

```bash
mysql -u root -p < sql/01_schema.sql                 # creates database booking_engine
mysql -u root -p < sql/02_seed.sql
mysql -u root -p < sql/04_concurrency_procedures.sql
mysql -u root -p -t < sql/03_p2_shows_by_theatre_date.sql
MYSQL="mysql -uroot -pSECRET" ./tests/concurrency_test.sh 100   # rebuilds the DB, then races
```

---

## 1. Entities and relationships

```
city 1─* theatre 1─* screen 1─* seat
                         │
movie 1─* shows *─1 ─────┘          shows 1─* show_price   (price per seat type)
              │
              ├─1─* show_seat *─1 seat        (per-show seat inventory = the lock)
              │        │ *
              │        └─0..1 booking
customer 1─* booking 1─* booking_item         (seats + price snapshot)
             booking 1─* payment 1─* payment_webhook_event
```

| Entity | Meaning |
|---|---|
| **city** | City a theatre is in |
| **theatre** | A cinema (e.g. PVR Orion Mall) |
| **screen** | An auditorium inside a theatre |
| **seat** | A physical seat in a screen (row, number, type) – does not change per show |
| **movie** | Film metadata |
| **shows** | One screening of a movie on a screen at a start time (`show` is a MySQL keyword) |
| **show_price** | Ticket price for a seat type in a show |
| **show_seat** | Inventory: one row per seat per show with its state (AVAILABLE / HELD / BOOKED). **All locking happens here.** |
| **customer** | The user booking tickets |
| **booking** | A customer's order for a show; starts as a timed hold (`PENDING_PAYMENT` + `hold_expires_at`) |
| **booking_item** | Seats in a booking and the price charged (kept after a hold expires, for history/refunds) |
| **payment** | A gateway payment against a booking |
| **payment_webhook_event** | Every webhook delivery, unique per gateway event id (idempotency) |

## 2. Tables, attributes and example rows

PK = primary key, FK = foreign key, UQ = unique.

### city
| Column | Type | Notes |
|---|---|---|
| city_id | INT UNSIGNED | PK |
| name | VARCHAR(100) | UQ(name, state) |
| state | VARCHAR(100) | |

| city_id | name | state |
|---|---|---|
| 1 | Bengaluru | Karnataka |
| 2 | Mumbai | Maharashtra |

### theatre
| Column | Type | Notes |
|---|---|---|
| theatre_id | INT UNSIGNED | PK |
| city_id | INT UNSIGNED | FK → city |
| name | VARCHAR(150) | UQ(city_id, name) |
| address | VARCHAR(255) | |

| theatre_id | city_id | name | address |
|---|---|---|---|
| 1 | 1 | PVR Orion Mall | Dr Rajkumar Rd, Rajajinagar, Bengaluru |
| 2 | 1 | INOX Garuda Mall | Magrath Rd, Ashok Nagar, Bengaluru |
| 3 | 2 | Cinepolis Andheri | Andheri West, Mumbai |

### screen
| Column | Type | Notes |
|---|---|---|
| screen_id | INT UNSIGNED | PK |
| theatre_id | INT UNSIGNED | FK → theatre, UQ(theatre_id, name) |
| name | VARCHAR(50) | |

| screen_id | theatre_id | name |
|---|---|---|
| 1 | 1 | Audi 1 |
| 2 | 1 | Audi 2 |
| 3 | 2 | Screen 1 |

### seat
| Column | Type | Notes |
|---|---|---|
| seat_id | INT UNSIGNED | PK |
| screen_id | INT UNSIGNED | FK → screen |
| row_label | CHAR(2) | UQ(screen_id, row_label, seat_number) |
| seat_number | SMALLINT UNSIGNED | |
| seat_type | ENUM(REGULAR, PREMIUM, RECLINER) | |

| seat_id | screen_id | row_label | seat_number | seat_type |
|---|---|---|---|---|
| 1 | 1 | A | 1 | REGULAR |
| 25 | 1 | C | 5 | PREMIUM |
| 31 | 1 | D | 1 | RECLINER |

### movie
| Column | Type | Notes |
|---|---|---|
| movie_id | INT UNSIGNED | PK |
| title | VARCHAR(200) | UQ(title, language) |
| language | VARCHAR(30) | |
| duration_min | SMALLINT UNSIGNED | |
| certificate | ENUM(U, UA, A, S) | |
| release_date | DATE | |

| movie_id | title | language | duration_min | certificate | release_date |
|---|---|---|---|---|---|
| 1 | Interstellar (Re-release) | English | 169 | UA | 2026-11-14 |
| 2 | Kantara Chapter 2 | Kannada | 155 | UA | 2026-11-21 |
| 3 | Stree 3 | Hindi | 140 | UA | 2026-11-27 |

### shows
| Column | Type | Notes |
|---|---|---|
| show_id | BIGINT UNSIGNED | PK |
| movie_id | INT UNSIGNED | FK → movie; index (movie_id, start_time) |
| screen_id | INT UNSIGNED | FK → screen; **UQ(screen_id, start_time)** – also the P2 index |
| start_time | DATETIME | |
| end_time | DATETIME | CHECK end_time > start_time; scheduled end, stored on purpose (see §3) |
| format | ENUM(2D, 3D, IMAX, 4DX) | |

| show_id | movie_id | screen_id | start_time | end_time | format |
|---|---|---|---|---|---|
| 1 | 1 | 1 | 2026-11-29 10:00:00 | 2026-11-29 12:49:00 | IMAX |
| 4 | 2 | 2 | 2026-11-29 11:15:00 | 2026-11-29 13:50:00 | 2D |
| 6 | 3 | 2 | 2026-11-29 21:30:00 | 2026-11-29 23:50:00 | 2D |

### show_price
| Column | Type | Notes |
|---|---|---|
| show_id | BIGINT UNSIGNED | PK part, FK → shows |
| seat_type | ENUM(REGULAR, PREMIUM, RECLINER) | PK part |
| price | DECIMAL(8,2) | CHECK > 0 |

| show_id | seat_type | price |
|---|---|---|
| 1 | REGULAR | 300.00 |
| 1 | PREMIUM | 480.00 |
| 1 | RECLINER | 825.00 |

### customer
| Column | Type | Notes |
|---|---|---|
| customer_id | BIGINT UNSIGNED | PK |
| name | VARCHAR(120) | |
| email | VARCHAR(190) | UQ |
| phone | VARCHAR(15) | UQ |
| created_at | DATETIME | |

| customer_id | name | email | phone |
|---|---|---|---|
| 1 | Aarav Sharma | aarav@example.com | 9800000001 |
| 2 | Diya Patel | diya@example.com | 9800000002 |

### booking
| Column | Type | Notes |
|---|---|---|
| booking_id | BIGINT UNSIGNED | PK; UQ(booking_id, show_id) is the target of show_seat's composite FK |
| customer_id | BIGINT UNSIGNED | FK → customer |
| show_id | BIGINT UNSIGNED | FK → shows |
| status | ENUM(PENDING_PAYMENT, CONFIRMED, EXPIRED, FAILED, CANCELLED) | index (status, hold_expires_at) for the sweeper |
| hold_expires_at | DATETIME | when the seat hold lapses |
| total_amount | DECIMAL(10,2) | |
| created_at / updated_at | DATETIME | |

| booking_id | customer_id | show_id | status | hold_expires_at | total_amount |
|---|---|---|---|---|---|
| 1 | 1 | 1 | CONFIRMED | 2026-11-28 18:10:00 | 600.00 |

### show_seat (the lock)
| Column | Type | Notes |
|---|---|---|
| show_id | BIGINT UNSIGNED | **PK(show_id, seat_id)**, FK → shows |
| seat_id | INT UNSIGNED | FK → seat |
| status | ENUM(AVAILABLE, HELD, BOOKED) | |
| booking_id | BIGINT UNSIGNED NULL | current owner. FK (booking_id, show_id) → booking, so the owner is always a booking for this show. CHECK: NULL iff AVAILABLE |
| version | INT UNSIGNED | optimistic-lock counter, +1 on every change |

| show_id | seat_id | status | booking_id | version |
|---|---|---|---|---|
| 1 | 1 | BOOKED | 1 | 2 |
| 1 | 2 | BOOKED | 1 | 2 |
| 1 | 3 | AVAILABLE | NULL | 0 |

### booking_item
| Column | Type | Notes |
|---|---|---|
| booking_id | BIGINT UNSIGNED | PK part, FK → booking |
| seat_id | INT UNSIGNED | PK part, FK → seat |
| price | DECIMAL(8,2) | price snapshot at hold time |

| booking_id | seat_id | price |
|---|---|---|
| 1 | 1 | 300.00 |
| 1 | 2 | 300.00 |

### payment
| Column | Type | Notes |
|---|---|---|
| payment_id | BIGINT UNSIGNED | PK |
| booking_id | BIGINT UNSIGNED | FK → booking |
| provider | VARCHAR(30) | **UQ(provider, provider_payment_id)** |
| provider_payment_id | VARCHAR(100) | gateway's id |
| amount | DECIMAL(10,2) | |
| status | ENUM(INITIATED, SUCCESS, FAILED, REFUND_PENDING, REFUNDED) | a captured or refunding payment is never downgraded |
| created_at / updated_at | DATETIME | |

| payment_id | booking_id | provider | provider_payment_id | amount | status |
|---|---|---|---|---|---|
| 1 | 1 | RAZORPAY | pay_SEED0001 | 600.00 | SUCCESS |

### payment_webhook_event
| Column | Type | Notes |
|---|---|---|
| webhook_event_id | BIGINT UNSIGNED | PK |
| provider | VARCHAR(30) | **UQ(provider, provider_event_id)** = idempotency key |
| provider_event_id | VARCHAR(100) | |
| payment_id | BIGINT UNSIGNED NULL | FK → payment |
| event_type | VARCHAR(50) | payment.captured / payment.failed |
| payload | JSON | raw body, for audit |
| received_at / processed_at | DATETIME | |
| result | VARCHAR(40) | CONFIRMED, DUPLICATE_IGNORED, HOLD_LOST_REFUND, ... |

| webhook_event_id | provider | provider_event_id | payment_id | event_type | result |
|---|---|---|---|---|---|
| 1 | RAZORPAY | evt_SEED0001 | 1 | payment.captured | CONFIRMED |

## 3. Normalisation (1NF → BCNF)

- **1NF** – every column is atomic (no seat lists, no comma-separated timings; a booking's seats are rows in `booking_item`), every table has a primary key.
- **2NF** – tables with composite keys have no partial dependencies:
  `show_seat(show_id, seat_id)` → status/owner depend on the *pair*; `show_price(show_id, seat_type)` → price depends on both; `booking_item(booking_id, seat_id)` → price depends on both.
  `screen_id` is deliberately **not** copied into `show_seat` (it depends on `show_id` alone).
- **3NF** – no transitive dependencies: `theatre_id` is not stored in `shows` (it follows from `screen_id`), `city` is not stored in `theatre` as text, a seat's price is not stored on `seat` (it depends on the show), hold expiry lives on `booking`, not repeated on each `show_seat`.
- **BCNF** – 11 of the 13 tables are in BCNF: every determinant is a candidate key (`(screen_id, row_label, seat_number)` → seat, `(screen_id, start_time)` → show, `(provider, provider_payment_id)` → payment, `(provider, provider_event_id)` → webhook event, `email` or `phone` → customer).
- **Two tables stop short of BCNF on purpose.**
  - `show_seat`: a booking is for one show, so `booking_id → show_id`, and `booking_id` is not a key of `show_seat`. 3NF allows this because `show_id` is part of the key; BCNF does not. The BCNF split, `(booking_id, show_id)` + `(booking_id, seat_id)`, would lose the key `(show_id, seat_id)`, which is the constraint that makes double booking impossible. The composite FK `(booking_id, show_id) → booking` keeps the repeated `show_id` consistent.
  - `payment_webhook_event`: `payment_id → provider`, again with `provider` part of a key. The event row and its `(provider, provider_event_id)` key must exist before the payment row does, because it is the idempotency gate, so `provider` stays on the event.

Derived values that are intentionally stored: `booking.total_amount` (a sum of `booking_item.price`, written once inside the booking transaction), `show_seat.status` (the lock state itself) and `shows.end_time` (the scheduled end; in the sample data it equals `start_time + movie.duration_min`, but a real schedule adds ads and cleaning time, so it is kept as its own fact). `total_amount` and `status` are written only by the procedures below.

## 4. Concurrency strategy (no double-booked seats, no lost holds)

### 4.1 Why `show_seat` is the lock
There is exactly one row per seat per show (`PRIMARY KEY (show_id, seat_id)`). A seat can only change owner via an `UPDATE` of that row, so the database itself serialises competing buyers on that seat – no application-level mutex is needed. Lock granularity is one seat in one show, so people buying different seats, or seats in different shows, never block each other.

### 4.2 Holding seats – `sp_hold_seats` (pessimistic + compare-and-set)
1. `SELECT … FROM show_seat WHERE show_id = ? AND seat_id IN (…) ORDER BY seat_id FOR UPDATE` – row-locks exactly the requested seats, **always in seat_id order**, so two users grabbing overlapping seats queue instead of deadlocking.
2. Reclaim any of those seats whose hold has already expired (the sweeper may not have run yet).
3. Insert the `booking` (`PENDING_PAYMENT`, `hold_expires_at = NOW() + 10 min`).
4. `UPDATE show_seat SET status='HELD', booking_id=?, version=version+1 WHERE … AND status='AVAILABLE'`; if `ROW_COUNT()` ≠ seats requested → `ROLLBACK` (all-or-nothing; the booking row disappears too). Otherwise write `booking_item` with prices and `COMMIT`.

**Pessimistic vs optimistic.** The `FOR UPDATE` step is pessimistic locking: perfect for the hot case (a blockbuster's front rows, where conflicts are the norm) because losers wait milliseconds and then get a clean "seat taken" instead of failing and retrying in a loop. The `WHERE status='AVAILABLE'` + `version` column give an optimistic path for low-contention flows: a client can do `UPDATE show_seat … WHERE show_id=? AND seat_id=? AND version=?` without holding locks across a round trip and treat 0 affected rows as "someone got there first". Both rely on the same row, so they can coexist safely. The procedures here use only the pessimistic path; `version` is maintained for that optimistic client flow.

### 4.3 Timed holds and expiry (no lost holds)
- A hold **is** a booking in `PENDING_PAYMENT` with `hold_expires_at`; the seats point to it via `show_seat.booking_id`.
- `sp_release_expired_holds` (run by the MySQL event `ev_release_expired_holds` every 10 s, or by a worker) locks expired bookings (`booking` first, then seats – the same order as the webhook), sets their seats back to `AVAILABLE` and the booking to `EXPIRED`. Batched to 1,000 per run, read in `(hold_expires_at, booking_id)` order to match `idx_booking_status_expiry`, so a run also locks at most 1,000 bookings.
- `sp_hold_seats` also reclaims expired holds on the seats it wants, so a seat is never stuck behind a dead hold even if the sweeper is behind.
- If a payment arrives after the seats were reclaimed, the webhook sees the seats are no longer `HELD` by that booking, marks it `FAILED` and the payment `REFUND_PENDING` (never a double booking).

**With Redis in front (production).** Redis absorbs the burst so MySQL only sees requests that can win:
```
SET hold:{show_id}:{seat_id} {booking_token} NX PX 600000   # per seat, 10-min TTL
```
Multi-seat holds use a Lua script that checks all keys and sets them atomically, and release uses compare-and-delete (`if GET == token then DEL`). Users who lose in Redis get "seat taken" without touching MySQL; winners run `sp_hold_seats`, which stays the source of truth (if Redis is flushed or a key expires early, the MySQL `WHERE status='AVAILABLE'` still prevents double booking). Key-expiry notifications can trigger the sweeper sooner. For extreme bursts (ticket sales opening), requests go into a queue partitioned by `show_id` so each show's seat map is processed by one consumer in order.

### 4.4 Idempotent payment webhooks – `sp_process_payment_webhook`
1. `INSERT IGNORE INTO payment_webhook_event (provider, provider_event_id, …)` – the unique key is the idempotency gate. If the row already exists → return `DUPLICATE_IGNORED` (HTTP 200 to the gateway) and change nothing. Concurrent duplicates block on the unique-key lock until the first commits, then are ignored.
2. `SELECT … FROM booking WHERE booking_id = ? FOR UPDATE` – serialises with the sweeper and other events for the same booking.
3. Get or create the `payment` row on `UQ(provider, provider_payment_id)` **without overwriting an existing one**, then read its real owner and status under a row lock.
4. Decide from that state:
   - payment id already belongs to another booking → `PAYMENT_BOOKING_MISMATCH`, nothing changes (one payment can never confirm two bookings);
   - payment already `REFUND_PENDING` / `REFUNDED` → `ALREADY_REFUNDED` (a refund never moves backwards);
   - success on a booking that is already `CONFIRMED`: the same payment → `ALREADY_CONFIRMED`; a different, second capture → `DUPLICATE_PAYMENT_REFUND` (payment marked `REFUND_PENDING`);
   - success on a pending booking whose captured amount ≠ `booking.total_amount` → `AMOUNT_MISMATCH_REFUND`: the payment is marked `REFUND_PENDING` and the booking is never confirmed on it; the hold stays, so the customer can still pay the right amount before it expires;
   - success and seats still held → seats `BOOKED`, booking `CONFIRMED`, payment `SUCCESS`; success but seats gone → `HOLD_LOST_REFUND`;
   - a late `failed` for a captured payment → `IGNORED_STALE_FAILURE`; otherwise failure → payment `FAILED`, seats released immediately.
5. All in one transaction, so a crash mid-way rolls back the event row as well and the gateway's retry is processed normally.

### 4.5 Indexes
| Index | Serves |
|---|---|
| `shows UQ(screen_id, start_time)` | P2 (theatre → screens → shows in a time range), prevents two shows at the same start on a screen |
| `screen UQ(theatre_id, name)` | P2 join from theatre to its screens |
| `show_seat PK(show_id, seat_id)` | seat locking, seat map for a show |
| `show_seat (show_id, status)` | "available seats for show" count |
| `show_seat (booking_id, show_id)` | confirm/release all seats of a booking; backs the composite FK to booking |
| `booking UQ(booking_id, show_id)` | target of show_seat's composite FK |
| `booking (status, hold_expires_at)` | sweeper finds expired holds without a scan |
| `payment UQ(provider, provider_payment_id)`, `payment_webhook_event UQ(provider, provider_event_id)` | idempotency |

`EXPLAIN` of the P2 query depends on data size. On a test load of about 60k shows (100 theatres, 500 screens), MySQL 8.0.46 used `uq_screen_theatre_name` on `screen` and then `uq_show_screen_start` on `shows`, and `EXPLAIN ANALYZE` returned a theatre's 20 shows for one day in under 1 ms. On the 10-row sample data, the optimizer prefers a full scan of `shows` because that is cheaper.

## 5. P2 – shows at a theatre on a date

```sql
SET @theatre_id = 1;
SET @show_date  = '2026-11-29';

SELECT  m.title                                AS movie,
        m.language,
        m.certificate,
        sh.format,
        sc.name                                AS screen,
        sh.show_id,
        TIME_FORMAT(sh.start_time, '%h:%i %p') AS show_time,
        TIME_FORMAT(sh.end_time,   '%h:%i %p') AS end_time
FROM    shows   sh
JOIN    screen  sc ON sc.screen_id = sh.screen_id
JOIN    movie   m  ON m.movie_id   = sh.movie_id
WHERE   sc.theatre_id  = @theatre_id
  AND   sh.start_time >= @show_date
  AND   sh.start_time <  @show_date + INTERVAL 1 DAY
ORDER BY m.title, sh.start_time;
```

The date filter is a half-open range on `start_time` instead of `DATE(start_time) = ?`, so the index on `(screen_id, start_time)` is used.

Output on the sample data:

| movie | language | certificate | format | screen | show_id | show_time | end_time |
|---|---|---|---|---|---|---|---|
| Interstellar (Re-release) | English | UA | IMAX | Audi 1 | 1 | 10:00 AM | 12:49 PM |
| Interstellar (Re-release) | English | UA | IMAX | Audi 1 | 2 | 02:30 PM | 05:19 PM |
| Interstellar (Re-release) | English | UA | IMAX | Audi 1 | 3 | 09:45 PM | 12:34 AM |
| Kantara Chapter 2 | Kannada | UA | 2D | Audi 2 | 4 | 11:15 AM | 01:50 PM |
| Kantara Chapter 2 | Kannada | UA | 2D | Audi 2 | 5 | 06:00 PM | 08:35 PM |
| Stree 3 | Hindi | UA | 2D | Audi 2 | 6 | 09:30 PM | 11:50 PM |

Grouped the way the app shows it (one row per movie, query (b) in the file):

| movie | language | format | show_timings |
|---|---|---|---|
| Interstellar (Re-release) | English | IMAX | 10:00 AM, 02:30 PM, 09:45 PM |
| Kantara Chapter 2 | Kannada | 2D | 11:15 AM, 06:00 PM |
| Stree 3 | Hindi | 2D | 09:30 PM |

The file also has query (c), the "next 7 dates" strip: all 7 dates from `@show_date`, with the number of shows on each (0 on empty days).

## 6. Concurrency test results

`tests/concurrency_test.sh 100` on MySQL 8.0.46 (passed 3 runs in a row):

```
== Test 1: 100 concurrent clients try to hold seats [25, 26] on show 2
   winners=1 rejected=99 errors(deadlock/timeout, client would retry)=0
   show_seat: HELD x2 owner=2
   PASS: exactly one hold (booking 2, amount 960.00)
== Test 2: the same payment webhook delivered 20 times concurrently
         1 CONFIRMED
        19 DUPLICATE_IGNORED
   PASS: processed once, 1 payment row, 2 seats BOOKED
== Test 3: hold expires -> seats come back, late payment is refunded
   first hold=102 (1s), second customer after expiry got booking=103
   late webhook for booking 102 -> HOLD_LOST_REFUND
   sweeper: booking 102 is now FAILED
   PASS
== Test 4: payment guards (second charge, reused payment id, refund kept, wrong amount, empty request)
   second capture on paid booking 2 -> DUPLICATE_PAYMENT_REFUND
   booking 104 paid with booking 2's payment id -> PAYMENT_BOOKING_MISMATCH
   late failed event for refunded pay_T3 -> ALREADY_REFUNDED, payment stays REFUND_PENDING
   booking 104 paid 1.00 instead of its total -> AMOUNT_MISMATCH_REFUND, booking/payment = PENDING_PAYMENT/REFUND_PENDING
   then paid the right amount 960.00 -> CONFIRMED
   PASS
== Invariants: every owned seat agrees with its booking; confirmed bookings own all their seats
   PASS
ALL TESTS PASSED
```

### Load-test design (for the full system)
- **Scenario:** 10,000 virtual users open the seat map of one show in the first minute of sales; 70% target the same 50 "best" seats, the rest pick randomly. Tool: k6 or Locust against the hold → pay → webhook API.
- **Assertions (checked in SQL after the run):** no `(show_id, seat_id)` in two `CONFIRMED` bookings; `COUNT(BOOKED) = SUM(items of CONFIRMED bookings)`; every expired hold released within sweeper interval + 10 s; each webhook event id processed once.
- **Metrics:** hold p95/p99 latency, rejection rate, deadlock count (`SHOW ENGINE INNODB STATUS`), lock waits (`performance_schema.data_lock_waits`), webhook duplicate rate.
- **Chaos:** replay every webhook 3× out of order, kill app instances mid-transaction, pause the sweeper.
