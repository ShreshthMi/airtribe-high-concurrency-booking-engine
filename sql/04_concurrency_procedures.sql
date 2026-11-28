-- =====================================================================
-- P1 (concurrency): seat holds, hold expiry, idempotent payment webhooks
-- Run after 01_schema.sql:  mysql -u root -p < sql/04_concurrency_procedures.sql
--
-- These are the exact statements the application runs, wrapped in stored
-- procedures so they can be executed and tested directly on MySQL.
-- Isolation level: InnoDB default REPEATABLE READ. Correctness does not rely
-- on it -- it relies on row locks taken by FOR UPDATE / UPDATE and on
-- conditional WHERE clauses ("compare-and-set").
-- =====================================================================
USE booking_engine;

DROP PROCEDURE IF EXISTS sp_hold_seats;
DROP PROCEDURE IF EXISTS sp_process_payment_webhook;
DROP PROCEDURE IF EXISTS sp_release_expired_holds;

DELIMITER $$

-- ---------------------------------------------------------------------
-- 1) Hold seats (all-or-nothing).
--    p_seat_ids: JSON array of seat_id, e.g. '[41, 42]'
--    Returns p_booking_id = new booking id, or NULL if any seat was taken.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_hold_seats(
    IN  p_customer_id   BIGINT UNSIGNED,
    IN  p_show_id       BIGINT UNSIGNED,
    IN  p_seat_ids      JSON,
    IN  p_hold_seconds  INT,
    OUT p_booking_id    BIGINT UNSIGNED
)
BEGIN
    DECLARE v_requested INT;
    DECLARE v_locked    INT;
    DECLARE v_updated   INT;
    DECLARE v_now       DATETIME DEFAULT NOW();

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;               -- e.g. deadlock 1213: caller retries
    END;

    SET p_booking_id = NULL;

    DROP TEMPORARY TABLE IF EXISTS tmp_req_seat;
    CREATE TEMPORARY TABLE tmp_req_seat (seat_id INT UNSIGNED PRIMARY KEY) ENGINE=InnoDB;
    INSERT IGNORE INTO tmp_req_seat (seat_id)
    SELECT j.seat_id FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) j;
    SELECT COUNT(*) INTO v_requested FROM tmp_req_seat;

    START TRANSACTION;

    -- (a) Pessimistic lock on exactly the requested inventory rows, in
    --     primary-key order, so concurrent buyers of overlapping seats queue
    --     up instead of deadlocking. Nobody else can change these rows until
    --     we COMMIT/ROLLBACK.
    SELECT COUNT(*) INTO v_locked
    FROM (SELECT ss.seat_id
          FROM show_seat ss
          JOIN tmp_req_seat r ON r.seat_id = ss.seat_id
          WHERE ss.show_id = p_show_id
          ORDER BY ss.seat_id
          FOR UPDATE) locked_rows;

    IF v_requested = 0 OR IFNULL(p_hold_seconds, 0) <= 0
       OR v_locked <> v_requested THEN       -- empty request / bad hold / unknown seat / wrong screen
        ROLLBACK;
    ELSE
        -- (b) Lazily reclaim any of these seats whose hold already expired
        --     (the sweeper may not have run yet) -> no seat is lost to a
        --     dead hold.
        UPDATE show_seat ss
        JOIN tmp_req_seat r ON r.seat_id = ss.seat_id
        JOIN booking b      ON b.booking_id = ss.booking_id
        SET ss.status = 'AVAILABLE', ss.booking_id = NULL, ss.version = ss.version + 1
        WHERE ss.show_id = p_show_id
          AND ss.status = 'HELD'
          AND b.status = 'PENDING_PAYMENT'
          AND b.hold_expires_at <= v_now;
        -- (the old booking row is flipped to EXPIRED by the sweeper; if its
        --  payment arrives late it finds no HELD seats and is refunded)

        INSERT INTO booking (customer_id, show_id, status, hold_expires_at)
        VALUES (p_customer_id, p_show_id, 'PENDING_PAYMENT',
                v_now + INTERVAL p_hold_seconds SECOND);
        SET p_booking_id = LAST_INSERT_ID();

        -- (c) Compare-and-set: only AVAILABLE seats flip to HELD.
        UPDATE show_seat ss
        JOIN tmp_req_seat r ON r.seat_id = ss.seat_id
        SET ss.status = 'HELD', ss.booking_id = p_booking_id, ss.version = ss.version + 1
        WHERE ss.show_id = p_show_id
          AND ss.status = 'AVAILABLE';
        SET v_updated = ROW_COUNT();

        IF v_updated <> v_requested THEN      -- someone else owns >= 1 seat
            ROLLBACK;                         -- all-or-nothing, booking row vanishes too
            SET p_booking_id = NULL;
        ELSE
            INSERT INTO booking_item (booking_id, seat_id, price)
            SELECT p_booking_id, st.seat_id, sp.price
            FROM tmp_req_seat r
            JOIN seat st       ON st.seat_id = r.seat_id
            JOIN show_price sp ON sp.show_id = p_show_id AND sp.seat_type = st.seat_type;

            UPDATE booking
            SET total_amount = (SELECT SUM(price) FROM booking_item WHERE booking_id = p_booking_id)
            WHERE booking_id = p_booking_id;

            COMMIT;
        END IF;
    END IF;

    DROP TEMPORARY TABLE IF EXISTS tmp_req_seat;
END$$

-- ---------------------------------------------------------------------
-- 2) Idempotent payment webhook.
--    The gateway may deliver the same event many times, concurrently, or
--    out of order. The UNIQUE (provider, provider_event_id) key makes the
--    first delivery win; every repeat returns DUPLICATE_IGNORED and changes
--    nothing.
--    p_outcome: 'SUCCESS' | 'FAILED'
--    p_result : CONFIRMED | ALREADY_CONFIRMED | PAYMENT_FAILED |
--               HOLD_LOST_REFUND | DUPLICATE_IGNORED | UNKNOWN_BOOKING |
--               DUPLICATE_PAYMENT_REFUND | PAYMENT_BOOKING_MISMATCH |
--               ALREADY_REFUNDED | IGNORED_STALE_FAILURE |
--               AMOUNT_MISMATCH_REFUND
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_process_payment_webhook(
    IN  p_provider            VARCHAR(30),
    IN  p_provider_event_id   VARCHAR(100),
    IN  p_event_type          VARCHAR(50),
    IN  p_provider_payment_id VARCHAR(100),
    IN  p_booking_id          BIGINT UNSIGNED,
    IN  p_amount              DECIMAL(10,2),
    IN  p_outcome             VARCHAR(10),
    IN  p_payload             JSON,
    OUT p_result              VARCHAR(40)
)
BEGIN
    DECLARE v_status      VARCHAR(20);
    DECLARE v_items       INT;
    DECLARE v_still_held  INT;
    DECLARE v_payment_id  BIGINT UNSIGNED;
    DECLARE v_event_row   BIGINT UNSIGNED;
    DECLARE v_pay_booking BIGINT UNSIGNED;
    DECLARE v_pay_status  VARCHAR(20);
    DECLARE v_total       DECIMAL(10,2);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;               -- gateway gets a 5xx and retries later
    END;

    START TRANSACTION;

    -- (a) Idempotency gate. A concurrent duplicate blocks on the unique-key
    --     lock until we commit, then sees the row and is ignored.
    INSERT IGNORE INTO payment_webhook_event (provider, provider_event_id, event_type, payload)
    VALUES (p_provider, p_provider_event_id, p_event_type, p_payload);

    IF ROW_COUNT() = 0 THEN
        COMMIT;
        SET p_result = 'DUPLICATE_IGNORED';
    ELSE
        SET v_event_row = LAST_INSERT_ID();

        -- (b) Serialise everything that touches this booking (other
        --     webhooks, the expiry sweeper).
        SELECT status, total_amount INTO v_status, v_total
        FROM booking WHERE booking_id = p_booking_id FOR UPDATE;

        IF v_status IS NULL THEN
            SET p_result = 'UNKNOWN_BOOKING';
        ELSE
            -- (c) Get or create the payment row WITHOUT changing an existing one,
            --     then read its owner and current status under the row lock.
            INSERT INTO payment (booking_id, provider, provider_payment_id, amount, status)
            VALUES (p_booking_id, p_provider, p_provider_payment_id, p_amount, 'INITIATED')
            ON DUPLICATE KEY UPDATE payment_id = LAST_INSERT_ID(payment_id);
            SET v_payment_id = LAST_INSERT_ID();
            SELECT booking_id, status INTO v_pay_booking, v_pay_status
            FROM payment WHERE payment_id = v_payment_id FOR UPDATE;

            IF v_pay_booking <> p_booking_id THEN
                -- one gateway payment can never pay for a second booking
                SET p_result = 'PAYMENT_BOOKING_MISMATCH';

            ELSEIF v_pay_status IN ('REFUND_PENDING', 'REFUNDED') THEN
                -- a refund in progress or done is never overwritten or re-queued
                SET p_result = 'ALREADY_REFUNDED';

            ELSEIF p_outcome = 'SUCCESS' AND v_status = 'CONFIRMED' THEN
                IF v_pay_status = 'SUCCESS' THEN
                    SET p_result = 'ALREADY_CONFIRMED';         -- same payment seen again
                ELSE
                    -- a second, different capture for a paid booking: refund it
                    UPDATE payment SET status = 'REFUND_PENDING' WHERE payment_id = v_payment_id;
                    SET p_result = 'DUPLICATE_PAYMENT_REFUND';
                END IF;

            ELSEIF p_outcome = 'SUCCESS' AND v_status = 'PENDING_PAYMENT'
                   AND (p_amount IS NULL OR p_amount <> v_total) THEN
                -- captured amount differs from what the booking costs: never
                -- confirm on it; refund this payment and keep the hold so the
                -- customer can still pay the right amount before it expires
                UPDATE payment SET status = 'REFUND_PENDING' WHERE payment_id = v_payment_id;
                SET p_result = 'AMOUNT_MISMATCH_REFUND';

            ELSEIF p_outcome = 'SUCCESS' THEN
                SELECT COUNT(*) INTO v_items FROM booking_item WHERE booking_id = p_booking_id;
                SELECT COUNT(*) INTO v_still_held
                FROM show_seat
                WHERE booking_id = p_booking_id AND status = 'HELD'
                FOR UPDATE;

                IF v_status = 'PENDING_PAYMENT' AND v_items > 0 AND v_still_held = v_items THEN
                    -- Seats are still ours (even if a few seconds past expiry,
                    -- nobody has reclaimed them) -> confirm.
                    UPDATE show_seat SET status = 'BOOKED', version = version + 1
                    WHERE booking_id = p_booking_id AND status = 'HELD';
                    UPDATE booking SET status = 'CONFIRMED' WHERE booking_id = p_booking_id;
                    UPDATE payment SET status = 'SUCCESS' WHERE payment_id = v_payment_id;
                    SET p_result = 'CONFIRMED';
                ELSE
                    -- Hold expired and the seats were released / resold:
                    -- money captured but no seats -> refund.
                    UPDATE show_seat SET status = 'AVAILABLE', booking_id = NULL, version = version + 1
                    WHERE booking_id = p_booking_id AND status = 'HELD';
                    UPDATE booking SET status = 'FAILED' WHERE booking_id = p_booking_id;
                    UPDATE payment SET status = 'REFUND_PENDING' WHERE payment_id = v_payment_id;
                    SET p_result = 'HOLD_LOST_REFUND';
                END IF;

            ELSEIF v_pay_status = 'SUCCESS' THEN
                -- a late 'failed' never downgrades a captured payment
                SET p_result = 'IGNORED_STALE_FAILURE';

            ELSE  -- payment failed: release the hold right away
                UPDATE payment SET status = 'FAILED' WHERE payment_id = v_payment_id;
                IF v_status = 'PENDING_PAYMENT' THEN
                    UPDATE show_seat SET status = 'AVAILABLE', booking_id = NULL, version = version + 1
                    WHERE booking_id = p_booking_id AND status = 'HELD';
                    UPDATE booking SET status = 'FAILED' WHERE booking_id = p_booking_id;
                END IF;
                SET p_result = 'PAYMENT_FAILED';
            END IF;

            UPDATE payment_webhook_event SET payment_id = v_payment_id WHERE webhook_event_id = v_event_row;
        END IF;

        UPDATE payment_webhook_event
        SET processed_at = NOW(), result = p_result
        WHERE webhook_event_id = v_event_row;

        COMMIT;
    END IF;
END$$

-- ---------------------------------------------------------------------
-- 3) Hold-expiry sweeper. Run every few seconds (MySQL EVENT below, or a
--    cron/worker; with Redis the key-expiry notification can trigger it).
--    Returns the number of seats released.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_release_expired_holds(OUT p_released INT)
BEGIN
    DECLARE v_now DATETIME DEFAULT NOW();

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    -- Lock the expired bookings first (same order as the webhook: booking,
    -- then seats) so the sweeper and a late webhook never both win.
    DROP TEMPORARY TABLE IF EXISTS tmp_expired;
    CREATE TEMPORARY TABLE tmp_expired (booking_id BIGINT UNSIGNED PRIMARY KEY) ENGINE=InnoDB;
    INSERT INTO tmp_expired (booking_id)
    SELECT booking_id FROM booking
    WHERE status = 'PENDING_PAYMENT' AND hold_expires_at <= v_now
    ORDER BY hold_expires_at, booking_id      -- index order: no filesort, so
    LIMIT 1000                                -- the batch also bounds the locks
    FOR UPDATE;

    UPDATE show_seat ss
    JOIN tmp_expired e ON e.booking_id = ss.booking_id
    SET ss.status = 'AVAILABLE', ss.booking_id = NULL, ss.version = ss.version + 1
    WHERE ss.status = 'HELD';
    SET p_released = ROW_COUNT();

    UPDATE booking b
    JOIN tmp_expired e ON e.booking_id = b.booking_id
    SET b.status = 'EXPIRED';

    COMMIT;
    DROP TEMPORARY TABLE IF EXISTS tmp_expired;
END$$

DELIMITER ;

-- Optional: let MySQL run the sweeper itself (needs event_scheduler=ON).
DROP EVENT IF EXISTS ev_release_expired_holds;
CREATE EVENT ev_release_expired_holds
    ON SCHEDULE EVERY 10 SECOND
    DO CALL sp_release_expired_holds(@released);
