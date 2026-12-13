#!/bin/bash
# Race test for 20270106000000_checkin_locks.sql. Run against a scratch DB with all migrations
# applied (auth.uid() stubbed to read the test.uid setting), e.g. PSQL="psql -d scratch".
# Fires 8 auto_check_in and 4 record_departure calls at once for a visit that started 16 minutes
# ago, then 6 record_arrival calls at once. Expect exactly 1 confirmed check-in and 1 open arrival.
PSQL="${PSQL:-psql}"
P="$PSQL -qAt"
U=11111111-1111-1111-1111-111111111111
$P >/dev/null <<SQL
insert into markets (id, name, center, tz) values ('orlando','Orlando', st_setsrid(st_makepoint(-81.38,28.54),4326)::geography, 'America/New_York') on conflict do nothing;
insert into venues (id, market_id, name, location) values ('race','orlando','Race Brewing', st_setsrid(st_makepoint(-81.3769,28.5108),4326)::geography) on conflict do nothing;
insert into auth.users values ('$U','race@x') on conflict do nothing;
delete from checkins where venue_id = 'race'; delete from arrivals where venue_id = 'race';
insert into arrivals (user_id, venue_id, arrived_at) values ('$U','race', now() - interval '16 minutes');
SQL
for i in $(seq 8); do $P -c "select set_config('test.uid','$U',false); select auto_check_in('race', 28.5108, -81.3769)" >/dev/null 2>&1 & done
for i in $(seq 4); do $P -c "select set_config('test.uid','$U',false); select record_departure('race')" >/dev/null 2>&1 & done
wait
$P -c "delete from arrivals where venue_id = 'race';"
for i in $(seq 6); do $P -c "select set_config('test.uid','$U',false); select record_arrival('race', 28.5108, -81.3769)" >/dev/null 2>&1 & done
wait
c=$($P -c "select count(*) from checkins where venue_id = 'race' and status = 'confirmed'")
a=$($P -c "select count(*) from arrivals where venue_id = 'race' and left_at is null")
echo "confirmed check-ins: $c (want 1)   open arrivals: $a (want 1)"
[ "$c" = 1 ] && [ "$a" = 1 ]
