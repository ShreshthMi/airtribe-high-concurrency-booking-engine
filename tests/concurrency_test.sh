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

echo "== Invariant: no seat is owned by two bookings, no HELD/BOOKED seat without owner"
$DB -e "SELECT COUNT(*) FROM show_seat WHERE status<>'AVAILABLE' AND booking_id IS NULL" | grep -qx 0
echo "   PASS"
rm -rf "$tmp"
echo "ALL TESTS PASSED"
