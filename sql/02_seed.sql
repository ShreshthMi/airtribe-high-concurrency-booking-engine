-- =====================================================================
-- P1: Sample data
-- Run after 01_schema.sql:  mysql -u root -p < sql/02_seed.sql
-- =====================================================================
USE booking_engine;

INSERT INTO city (city_id, name, state) VALUES
    (1, 'Bengaluru', 'Karnataka'),
    (2, 'Mumbai',    'Maharashtra');

INSERT INTO theatre (theatre_id, city_id, name, address) VALUES
    (1, 1, 'PVR Orion Mall',      'Dr Rajkumar Rd, Rajajinagar, Bengaluru'),
    (2, 1, 'INOX Garuda Mall',    'Magrath Rd, Ashok Nagar, Bengaluru'),
    (3, 2, 'Cinepolis Andheri',   'Andheri West, Mumbai');

INSERT INTO screen (screen_id, theatre_id, name) VALUES
    (1, 1, 'Audi 1'),
    (2, 1, 'Audi 2'),
    (3, 2, 'Screen 1'),
    (4, 3, 'Screen 1');

-- Seat layout: every screen gets rows A-D x seats 1-10.
-- Rows A-B REGULAR, C PREMIUM, D RECLINER  (40 seats per screen).
INSERT INTO seat (screen_id, row_label, seat_number, seat_type)
WITH RECURSIVE n AS (SELECT 1 AS k UNION ALL SELECT k + 1 FROM n WHERE k < 10)
SELECT s.screen_id, r.row_label, n.k, r.seat_type
FROM screen s
CROSS JOIN (SELECT 'A' AS row_label, 'REGULAR'  AS seat_type UNION ALL
            SELECT 'B', 'REGULAR'  UNION ALL
            SELECT 'C', 'PREMIUM'  UNION ALL
            SELECT 'D', 'RECLINER') r
CROSS JOIN n
ORDER BY s.screen_id, r.row_label, n.k;

INSERT INTO movie (movie_id, title, language, duration_min, certificate, release_date) VALUES
    (1, 'Interstellar (Re-release)', 'English', 169, 'UA', '2026-11-14'),
    (2, 'Kantara Chapter 2',         'Kannada', 155, 'UA', '2026-11-21'),
    (3, 'Stree 3',                   'Hindi',   140, 'UA', '2026-11-27');

INSERT INTO shows (show_id, movie_id, screen_id, start_time, end_time, format) VALUES
    -- PVR Orion Mall, 2026-11-29
    (1, 1, 1, '2026-11-29 10:00:00', '2026-11-29 12:49:00', 'IMAX'),
    (2, 1, 1, '2026-11-29 14:30:00', '2026-11-29 17:19:00', 'IMAX'),
    (3, 1, 1, '2026-11-29 21:45:00', '2026-11-30 00:34:00', 'IMAX'),
    (4, 2, 2, '2026-11-29 11:15:00', '2026-11-29 13:50:00', '2D'),
    (5, 2, 2, '2026-11-29 18:00:00', '2026-11-29 20:35:00', '2D'),
    (6, 3, 2, '2026-11-29 21:30:00', '2026-11-29 23:50:00', '2D'),
    -- PVR Orion Mall, 2026-11-30
    (7, 1, 1, '2026-11-30 13:00:00', '2026-11-30 15:49:00', 'IMAX'),
    (8, 3, 2, '2026-11-30 19:00:00', '2026-11-30 21:20:00', '2D'),
    -- INOX Garuda Mall, 2026-11-29
    (9, 3, 3, '2026-11-29 16:00:00', '2026-11-29 18:20:00', '2D'),
    -- Cinepolis Andheri, 2026-11-29
    (10, 3, 4, '2026-11-29 20:00:00', '2026-11-29 22:20:00', '3D');

-- Price per seat type for every show.
INSERT INTO show_price (show_id, seat_type, price)
SELECT s.show_id, t.seat_type,
       CASE t.seat_type WHEN 'REGULAR' THEN 200 WHEN 'PREMIUM' THEN 320 ELSE 550 END
       * CASE s.format WHEN 'IMAX' THEN 1.5 WHEN '3D' THEN 1.2 ELSE 1 END
FROM shows s
CROSS JOIN (SELECT 'REGULAR' AS seat_type UNION ALL SELECT 'PREMIUM' UNION ALL SELECT 'RECLINER') t;

-- Materialise per-show seat inventory (one row per seat of the show's screen).
-- In production this runs once when a show is scheduled.
INSERT INTO show_seat (show_id, seat_id, status)
SELECT sh.show_id, st.seat_id, 'AVAILABLE'
FROM shows sh
JOIN seat st ON st.screen_id = sh.screen_id;

INSERT INTO customer (customer_id, name, email, phone) VALUES
    (1, 'Aarav Sharma',  'aarav@example.com',  '9800000001'),
    (2, 'Diya Patel',    'diya@example.com',   '9800000002'),
    (3, 'Kabir Rao',     'kabir@example.com',  '9800000003');

-- One confirmed booking: customer 1 bought A1, A2 for show 1 (IMAX, 300 each).
INSERT INTO booking (booking_id, customer_id, show_id, status, hold_expires_at, total_amount, created_at)
VALUES (1, 1, 1, 'CONFIRMED', '2026-11-28 18:10:00', 600.00, '2026-11-28 18:00:00');

INSERT INTO booking_item (booking_id, seat_id, price)
SELECT 1, seat_id, 300.00 FROM seat WHERE screen_id = 1 AND row_label = 'A' AND seat_number IN (1, 2);

UPDATE show_seat ss
JOIN booking_item bi ON bi.seat_id = ss.seat_id AND bi.booking_id = 1
SET ss.status = 'BOOKED', ss.booking_id = 1, ss.version = ss.version + 2
WHERE ss.show_id = 1;

INSERT INTO payment (payment_id, booking_id, provider, provider_payment_id, amount, status, created_at)
VALUES (1, 1, 'RAZORPAY', 'pay_SEED0001', 600.00, 'SUCCESS', '2026-11-28 18:02:11');

INSERT INTO payment_webhook_event (provider, provider_event_id, payment_id, event_type, payload, received_at, processed_at, result)
VALUES ('RAZORPAY', 'evt_SEED0001', 1, 'payment.captured',
        JSON_OBJECT('payment_id', 'pay_SEED0001', 'booking_id', 1, 'amount', 600.00),
        '2026-11-28 18:02:10', '2026-11-28 18:02:11', 'CONFIRMED');
