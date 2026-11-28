-- =====================================================================
-- High-Concurrency Booking Engine (BookMyShow-style) -- P1: Schema
-- Target: MySQL 8.0+, InnoDB, utf8mb4
-- Run:    mysql -u root -p < sql/01_schema.sql
-- =====================================================================

DROP DATABASE IF EXISTS booking_engine;
CREATE DATABASE booking_engine CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE booking_engine;

-- ---------------------------------------------------------------------
-- Reference / catalogue data
-- ---------------------------------------------------------------------

CREATE TABLE city (
    city_id     INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    name        VARCHAR(100)  NOT NULL,
    state       VARCHAR(100)  NOT NULL,
    PRIMARY KEY (city_id),
    UNIQUE KEY uq_city_name_state (name, state)
) ENGINE=InnoDB;

CREATE TABLE theatre (
    theatre_id  INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    city_id     INT UNSIGNED  NOT NULL,
    name        VARCHAR(150)  NOT NULL,
    address     VARCHAR(255)  NOT NULL,
    PRIMARY KEY (theatre_id),
    UNIQUE KEY uq_theatre_city_name (city_id, name),
    CONSTRAINT fk_theatre_city FOREIGN KEY (city_id) REFERENCES city (city_id)
) ENGINE=InnoDB;

-- A theatre has many screens (auditoriums).
CREATE TABLE screen (
    screen_id   INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    theatre_id  INT UNSIGNED  NOT NULL,
    name        VARCHAR(50)   NOT NULL,             -- e.g. 'Audi 1'
    PRIMARY KEY (screen_id),
    UNIQUE KEY uq_screen_theatre_name (theatre_id, name),
    CONSTRAINT fk_screen_theatre FOREIGN KEY (theatre_id) REFERENCES theatre (theatre_id)
) ENGINE=InnoDB;

-- Physical seat layout of a screen (does not change per show).
CREATE TABLE seat (
    seat_id     INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    screen_id   INT UNSIGNED  NOT NULL,
    row_label   CHAR(2)       NOT NULL,             -- 'A', 'B', ...
    seat_number SMALLINT UNSIGNED NOT NULL,         -- 1, 2, ...
    seat_type   ENUM('REGULAR','PREMIUM','RECLINER') NOT NULL DEFAULT 'REGULAR',
    PRIMARY KEY (seat_id),
    UNIQUE KEY uq_seat_position (screen_id, row_label, seat_number),
    CONSTRAINT fk_seat_screen FOREIGN KEY (screen_id) REFERENCES screen (screen_id)
) ENGINE=InnoDB;

CREATE TABLE movie (
    movie_id        INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    title           VARCHAR(200)  NOT NULL,
    language        VARCHAR(30)   NOT NULL,
    duration_min    SMALLINT UNSIGNED NOT NULL,
    certificate     ENUM('U','UA','A','S') NOT NULL,
    release_date    DATE          NOT NULL,
    PRIMARY KEY (movie_id),
    UNIQUE KEY uq_movie_title_lang (title, language)
) ENGINE=InnoDB;

-- One screening of a movie on a screen at a point in time.
-- ("show" is a MySQL keyword, so the table is called `shows`.)
CREATE TABLE shows (
    show_id     BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    movie_id    INT UNSIGNED    NOT NULL,
    screen_id   INT UNSIGNED    NOT NULL,
    start_time  DATETIME        NOT NULL,
    end_time    DATETIME        NOT NULL,
    format      ENUM('2D','3D','IMAX','4DX') NOT NULL DEFAULT '2D',
    PRIMARY KEY (show_id),
    -- A screen cannot start two shows at the same moment; this index also
    -- serves the P2 query (screen_id equality + start_time range).
    UNIQUE KEY uq_show_screen_start (screen_id, start_time),
    KEY idx_show_movie_start (movie_id, start_time),
    CONSTRAINT fk_show_movie  FOREIGN KEY (movie_id)  REFERENCES movie (movie_id),
    CONSTRAINT fk_show_screen FOREIGN KEY (screen_id) REFERENCES screen (screen_id),
    CONSTRAINT chk_show_time CHECK (end_time > start_time)
) ENGINE=InnoDB;

-- Price depends on (show, seat_type) -- not on the individual seat.
CREATE TABLE show_price (
    show_id     BIGINT UNSIGNED NOT NULL,
    seat_type   ENUM('REGULAR','PREMIUM','RECLINER') NOT NULL,
    price       DECIMAL(8,2)    NOT NULL,
    PRIMARY KEY (show_id, seat_type),
    CONSTRAINT fk_price_show FOREIGN KEY (show_id) REFERENCES shows (show_id),
    CONSTRAINT chk_price_positive CHECK (price > 0)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Users, bookings, inventory
-- ---------------------------------------------------------------------

CREATE TABLE customer (
    customer_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name        VARCHAR(120)    NOT NULL,
    email       VARCHAR(190)    NOT NULL,
    phone       VARCHAR(15)     NOT NULL,
    created_at  DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (customer_id),
    UNIQUE KEY uq_customer_email (email),
    UNIQUE KEY uq_customer_phone (phone)
) ENGINE=InnoDB;

-- A booking starts life as a timed HOLD (status PENDING_PAYMENT with
-- hold_expires_at) and becomes CONFIRMED when payment succeeds.
CREATE TABLE booking (
    booking_id      BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    customer_id     BIGINT UNSIGNED NOT NULL,
    show_id         BIGINT UNSIGNED NOT NULL,
    status          ENUM('PENDING_PAYMENT','CONFIRMED','EXPIRED','FAILED','CANCELLED')
                    NOT NULL DEFAULT 'PENDING_PAYMENT',
    hold_expires_at DATETIME        NOT NULL,
    total_amount    DECIMAL(10,2)   NOT NULL DEFAULT 0,
    created_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (booking_id),
    KEY idx_booking_customer (customer_id, created_at),
    KEY idx_booking_show (show_id),
    -- used by the hold-expiry sweeper
    KEY idx_booking_status_expiry (status, hold_expires_at),
    -- target of show_seat's composite FK (a seat's owner is a booking for that show)
    UNIQUE KEY uq_booking_id_show (booking_id, show_id),
    CONSTRAINT fk_booking_customer FOREIGN KEY (customer_id) REFERENCES customer (customer_id),
    CONSTRAINT fk_booking_show     FOREIGN KEY (show_id)     REFERENCES shows (show_id)
) ENGINE=InnoDB;

-- THE CONCURRENCY CONTROL POINT.
-- Exactly one row per (show, seat). Every hold/booking is a conditional
-- UPDATE of these rows, so two buyers can never own the same seat:
--   * PRIMARY KEY (show_id, seat_id) => one inventory row per seat per show
--   * booking_id                     => which booking currently owns the seat
--   * version                        => optimistic-locking counter
CREATE TABLE show_seat (
    show_id     BIGINT UNSIGNED NOT NULL,
    seat_id     INT UNSIGNED    NOT NULL,
    status      ENUM('AVAILABLE','HELD','BOOKED') NOT NULL DEFAULT 'AVAILABLE',
    booking_id  BIGINT UNSIGNED NULL,
    version     INT UNSIGNED    NOT NULL DEFAULT 0,
    PRIMARY KEY (show_id, seat_id),
    KEY idx_show_seat_booking (booking_id, show_id),
    KEY idx_show_seat_status (show_id, status),
    CONSTRAINT fk_ss_show    FOREIGN KEY (show_id)    REFERENCES shows (show_id),
    CONSTRAINT fk_ss_seat    FOREIGN KEY (seat_id)    REFERENCES seat (seat_id),
    -- the owning booking must be for this same show (no extra column needed)
    CONSTRAINT fk_ss_booking FOREIGN KEY (booking_id, show_id) REFERENCES booking (booking_id, show_id),
    -- an AVAILABLE seat has no owner; a HELD/BOOKED seat always has one
    CONSTRAINT chk_ss_owner CHECK (
        (status = 'AVAILABLE' AND booking_id IS NULL) OR
        (status <> 'AVAILABLE' AND booking_id IS NOT NULL)
    )
) ENGINE=InnoDB;

-- Immutable record of which seats a booking asked for and the price
-- charged (kept even after a hold expires and the seat is released).
CREATE TABLE booking_item (
    booking_id  BIGINT UNSIGNED NOT NULL,
    seat_id     INT UNSIGNED    NOT NULL,
    price       DECIMAL(8,2)    NOT NULL,
    PRIMARY KEY (booking_id, seat_id),
    CONSTRAINT fk_bi_booking FOREIGN KEY (booking_id) REFERENCES booking (booking_id),
    CONSTRAINT fk_bi_seat    FOREIGN KEY (seat_id)    REFERENCES seat (seat_id)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Payments + idempotent webhook processing
-- ---------------------------------------------------------------------

CREATE TABLE payment (
    payment_id          BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    booking_id          BIGINT UNSIGNED NOT NULL,
    provider            VARCHAR(30)     NOT NULL,          -- 'RAZORPAY', 'STRIPE', ...
    provider_payment_id VARCHAR(100)    NOT NULL,          -- gateway's id
    amount              DECIMAL(10,2)   NOT NULL,
    status              ENUM('INITIATED','SUCCESS','FAILED','REFUND_PENDING','REFUNDED')
                        NOT NULL DEFAULT 'INITIATED',
    created_at          DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at          DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (payment_id),
    -- the same gateway payment can never be recorded twice
    UNIQUE KEY uq_payment_provider_ref (provider, provider_payment_id),
    KEY idx_payment_booking (booking_id),
    CONSTRAINT fk_payment_booking FOREIGN KEY (booking_id) REFERENCES booking (booking_id)
) ENGINE=InnoDB;

-- Every webhook delivery is recorded once, keyed by the gateway's event id.
-- A retried / duplicated delivery hits the UNIQUE key and is ignored.
CREATE TABLE payment_webhook_event (
    webhook_event_id    BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    provider            VARCHAR(30)     NOT NULL,
    provider_event_id   VARCHAR(100)    NOT NULL,          -- idempotency key
    payment_id          BIGINT UNSIGNED NULL,
    event_type          VARCHAR(50)     NOT NULL,          -- 'payment.captured', 'payment.failed'
    payload             JSON            NOT NULL,
    received_at         DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    processed_at        DATETIME        NULL,
    result              VARCHAR(40)     NULL,
    PRIMARY KEY (webhook_event_id),
    UNIQUE KEY uq_webhook_provider_event (provider, provider_event_id),
    CONSTRAINT fk_webhook_payment FOREIGN KEY (payment_id) REFERENCES payment (payment_id)
) ENGINE=InnoDB;
