-- Run after plus.sql on the scratch DB.
\set ON_ERROR_STOP 1
\echo 1 only staff can place one
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
do $$ begin perform admin_place_test_venue(40.4, -3.7); raise exception 'should fail'; exception when others then if sqlerrm = 'should fail' then raise; end if; end $$;
select set_config('test.uid','99999999-9999-9999-9999-999999999999', false);
select admin_place_test_venue(40.4168, -3.7038) as vid \gset
select admin_place_test_venue(40.4168, -3.7038) = :'vid' as same_id_when_moved;
\echo 2 the owner sees it nearby; check-in timer starts there
select count(*) as owner_geofence from geofence_venues(40.4168, -3.7038) where venue_id = :'vid';
select count(*) as owner_map from map_venues(40.4168, -3.7038, 5) where venue_id = :'vid';
select count(*) as owner_home from home_places(40.4168, -3.7038) where venue_id = :'vid';
select check_in(:'vid', 40.4168, -3.7038) ->> 'pending' as pending;
\echo 3 nobody else sees it or can add over it
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
select count(*) as other_geofence from geofence_venues(40.4168, -3.7038) where venue_id = :'vid';
select count(*) as other_map from map_venues(40.4168, -3.7038, 5) where venue_id = :'vid';
select count(*) as other_home from home_places(40.4168, -3.7038) where venue_id = :'vid';
select count(*) as other_nearby from nearby_venues(40.4168, -3.7038) where venue_id = :'vid';
select count(*) as other_find from find_venues('Test brewery', 40.4168, -3.7038) where id = :'vid';
select add_venue('Test brewery', 40.4168, -3.7038) ->> 'existing' as matched_test;
