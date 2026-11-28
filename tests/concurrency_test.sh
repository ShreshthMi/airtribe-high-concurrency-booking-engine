#!/usr/bin/env bash
# Concurrency test: N clients race for the same seats; webhooks are replayed.
# Usage: MYSQL="mysql -uroot" ./tests/concurrency_test.sh [N]
set -euo pipefail
cd "$(dirname "$0")/.."
MYSQL=${MYSQL:-"mysql -uroot"}
N=${1:-100}

echo "== Fresh database"
$MYSQL < sql/01_schema.sql
$MYSQL < sql/02_seed.sql
$MYSQL < sql/04_concurrency_procedures.sql
DB="$MYSQL -N -B booking_engine"

# Show 2 (PVR Audi 1, 2:30 PM). Seats C5, C6 (overlapping target for everyone).
SEATS=$($DB -e "SELECT JSON_ARRAYAGG(seat_id) FROM seat WHERE screen_id=1 AND row_label='C' AND seat_number IN (5,6)")
echo "== Test 1: $N concurrent clients try to hold seats $SEATS on show 2"
tmp=$(mktemp -d)
for i in $(seq 1 "$N"); do
  cust=$(( (i % 3) + 1 ))
  ( $DB -e "CALL sp_hold_seats($cust, 2, '$SEATS', 600, @b); SELECT IFNULL(@b,'REJECTED');" \
      > "$tmp/$i" 2>&1 || echo "ERROR" > "$tmp/$i" ) &
done
wait
winners=$(grep -L -e REJECTED -e ERROR "$tmp"/* | wc -l || true)
rejected=$(grep -l REJECTED "$tmp"/* | wc -l || true)
errors=$(grep -l ERROR "$tmp"/* | wc -l || true)
echo "   winners=$winners rejected=$rejected errors(deadlock/timeout, client would retry)=$errors"
$DB -e "SELECT CONCAT('   show_seat: ', status, ' x', COUNT(*), ' owner=', IFNULL(booking_id,'-'))
        FROM show_seat WHERE show_id=2 AND seat_id IN (SELECT seat_id FROM JSON_TABLE('$SEATS','\$[*]' COLUMNS(seat_id INT PATH '\$')) j)
        GROUP BY status, booking_id"
[ "$winners" -eq 1 ] || { echo "FAIL: expected exactly 1 winner"; exit 1; }
BID=$($DB -e "SELECT booking_id FROM booking WHERE show_id=2 AND status='PENDING_PAYMENT'")
AMT=$($DB -e "SELECT total_amount FROM booking WHERE booking_id=$BID")
HELD=$($DB -e "SELECT COUNT(*) FROM show_seat WHERE show_id=2 AND status='HELD' AND booking_id=$BID
        AND seat_id IN (SELECT seat_id FROM JSON_TABLE('$SEATS','\$[*]' COLUMNS(seat_id INT PATH '\$')) j)")
[ "$HELD" -eq 2 ] || { echo "FAIL: the winner does not hold both seats"; exit 1; }
echo "   PASS: exactly one hold (booking $BID, amount $AMT)"

echo "== Test 2: the same payment webhook delivered 20 times concurrently"
for i in $(seq 1 20); do
  ( $DB -e "CALL sp_process_payment_webhook('RAZORPAY','evt_T2','payment.captured','pay_T2',$BID,$AMT,'SUCCESS',JSON_OBJECT('n',$i),@r); SELECT @r;" \
      > "$tmp/w$i" 2>&1 || echo "ERROR" > "$tmp/w$i" ) &
done
wait
cat "$tmp"/w* | sort | uniq -c | sed 's/^/   /'
[ "$(grep -l '^CONFIRMED' "$tmp"/w* | wc -l || true)" -eq 1 ] || { echo "FAIL: expected one CONFIRMED"; exit 1; }
[ "$($DB -e "SELECT COUNT(*) FROM payment WHERE provider_payment_id='pay_T2'")" -eq 1 ] || { echo "FAIL: duplicate payment rows"; exit 1; }
[ "$($DB -e "SELECT COUNT(*) FROM show_seat WHERE booking_id=$BID AND status='BOOKED'")" -eq 2 ] || { echo "FAIL: seats not booked"; exit 1; }
echo "   PASS: processed once, 1 payment row, 2 seats BOOKED"

echo "== Test 3: hold expires -> seats come back, late payment is refunded"
D1=$($DB -e "SELECT JSON_ARRAYAGG(seat_id) FROM seat WHERE screen_id=1 AND row_label='D' AND seat_number IN (1,2)")
B3=$($DB -e "CALL sp_hold_seats(2, 2, '$D1', 1, @b); SELECT @b;")
sleep 2
B4=$($DB -e "CALL sp_hold_seats(3, 2, '$D1', 600, @b); SELECT IFNULL(@b,'REJECTED');")
echo "   first hold=$B3 (1s), second customer after expiry got booking=$B4"
[ "$B4" != "REJECTED" ] || { echo "FAIL: expired hold was not reclaimed"; exit 1; }
R=$($DB -e "CALL sp_process_payment_webhook('RAZORPAY','evt_T3','payment.captured','pay_T3',$B3,1650,'SUCCESS','{}',@r); SELECT @r;")
echo "   late webhook for booking $B3 -> $R"
[ "$R" = "HOLD_LOST_REFUND" ] || { echo "FAIL"; exit 1; }
$DB -e "CALL sp_release_expired_holds(@n); SELECT CONCAT('   sweeper: booking $B3 is now ', status) FROM booking WHERE booking_id=$B3"
echo "   PASS"

echo "== Test 4: payment guards (second charge, reused payment id, refund kept, wrong amount, empty request)"
R=$($DB -e "CALL sp_process_payment_webhook('RAZORPAY','evt_T4a','payment.captured','pay_T4a',$BID,$AMT,'SUCCESS','{}',@r); SELECT @r;")
echo "   second capture on paid booking $BID -> $R"
[ "$R" = "DUPLICATE_PAYMENT_REFUND" ] || { echo "FAIL: second charge not refunded"; exit 1; }
C7=$($DB -e "SELECT JSON_ARRAYAGG(seat_id) FROM seat WHERE screen_id=1 AND row_label='C' AND seat_number IN (7,8)")
B5=$($DB -e "CALL sp_hold_seats(1, 2, '$C7', 600, @b); SELECT @b;")
R=$($DB -e "CALL sp_process_payment_webhook('RAZORPAY','evt_T4b','payment.captured','pay_T2',$B5,$AMT,'SUCCESS','{}',@r); SELECT @r;")
echo "   booking $B5 paid with booking $BID's payment id -> $R"
[ "$R" = "PAYMENT_BOOKING_MISMATCH" ] || { echo "FAIL: one payment confirmed two bookings"; exit 1; }
[ "$($DB -e "SELECT status FROM booking WHERE booking_id=$B5")" = "PENDING_PAYMENT" ] || { echo "FAIL: booking $B5 changed"; exit 1; }
R=$($DB -e "CALL sp_process_payment_webhook('RAZORPAY','evt_T4c','payment.failed','pay_T3',$B3,1650,'FAILED','{}',@r); SELECT @r;")
S=$($DB -e "SELECT status FROM payment WHERE provider_payment_id='pay_T3'")
echo "   late failed event for refunded pay_T3 -> $R, payment stays $S"
[ "$S" = "REFUND_PENDING" ] || { echo "FAIL: refund status went backwards"; exit 1; }
R=$($DB -e "CALL sp_process_payment_webhook('RAZORPAY','evt_T4d','payment.captured','pay_T4d',$B5,1.00,'SUCCESS','{}',@r); SELECT @r;")
S=$($DB -e "SELECT CONCAT(b.status,'/',p.status) FROM booking b JOIN payment p ON p.booking_id=b.booking_id WHERE p.provider_payment_id='pay_T4d'")
echo "   booking $B5 paid 1.00 instead of its total -> $R, booking/payment = $S"
[ "$R" = "AMOUNT_MISMATCH_REFUND" ] && [ "$S" = "PENDING_PAYMENT/REFUND_PENDING" ] || { echo "FAIL: wrong amount was accepted"; exit 1; }
B5AMT=$($DB -e "SELECT total_amount FROM booking WHERE booking_id=$B5")
R=$($DB -e "CALL sp_process_payment_webhook('RAZORPAY','evt_T4e','payment.captured','pay_T4e',$B5,$B5AMT,'SUCCESS','{}',@r); SELECT @r;")
echo "   then paid the right amount $B5AMT -> $R"
[ "$R" = "CONFIRMED" ] || { echo "FAIL: correct amount after a mismatch was not confirmed"; exit 1; }
R=$($DB -e "CALL sp_hold_seats(1, 2, '[]', 600, @b); SELECT IFNULL(@b,'REJECTED');")
[ "$R" = "REJECTED" ] || { echo "FAIL: empty seat list was not rejected"; exit 1; }
echo "   PASS"

echo "== Invariants: every owned seat agrees with its booking; confirmed bookings own all their seats"
BAD=$($DB -e "SELECT COUNT(*) FROM show_seat ss JOIN booking b ON b.booking_id = ss.booking_id
              WHERE ss.show_id <> b.show_id
                 OR (ss.status = 'HELD'   AND b.status <> 'PENDING_PAYMENT')
                 OR (ss.status = 'BOOKED' AND b.status <> 'CONFIRMED')")
[ "$BAD" -eq 0 ] || { echo "FAIL: $BAD seats disagree with their booking"; exit 1; }
MISSING=$($DB -e "SELECT COUNT(*) FROM booking b JOIN booking_item bi ON bi.booking_id = b.booking_id
                  LEFT JOIN show_seat ss ON ss.show_id = b.show_id AND ss.seat_id = bi.seat_id
                                        AND ss.booking_id = b.booking_id AND ss.status = 'BOOKED'
                  WHERE b.status = 'CONFIRMED' AND ss.seat_id IS NULL")
[ "$MISSING" -eq 0 ] || { echo "FAIL: $MISSING seats of confirmed bookings are not BOOKED"; exit 1; }
echo "   PASS"
rm -rf "$tmp"
echo "ALL TESTS PASSED"
