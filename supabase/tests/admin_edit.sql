-- Run after community_updates.sql on the scratch DB.
\set ON_ERROR_STOP 1
insert into auth.users values ('99999999-9999-9999-9999-999999999999','aperry@crackem.beer') on conflict do nothing;
insert into admins values ('99999999-9999-9999-9999-999999999999') on conflict do nothing;
\echo 1 non-admin refused
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
do $$ begin perform admin_update_venue('ipb','{"name":"X"}'); raise exception 'should fail'; exception when others then if sqlerrm = 'should fail' then raise; end if; end $$;
select is_admin();
\echo 2 admin edits name, hours, fit; nightly-style reload keeps them
select set_config('test.uid','99999999-9999-9999-9999-999999999999', false);
select is_admin();
select admin_update_venue('ipb', '{"name":"Ivanhoe Park Brewing Co","address":"1300 Alden Rd","hours":{"mon":[["15:00","22:00"]]},"fit":{"food_trucks":"regular","dogs":"patio_only","kids":"until 18:00"}}') - 'group_fit' - 'community_fit' - 'overrides' ->> 'name';
update venues set name = 'Ivanhoe', address = null, group_fit = '{"dogs":{"value":"welcome"},"food_trucks":{"value":"unknown"}}' where id = 'ipb';  -- nightly load
select name, address, hours_source, group_fit->'dogs'->>'value' dogs, group_fit->'food_trucks'->>'value' trucks, group_fit->'kids'->>'until' kids_until from venues where id='ipb';
\echo 3 visitors cannot override staff dogs answer
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
select suggest_update('ipb','dogs','not_allowed')->>'outcome';
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select suggest_update('ipb','dogs','not_allowed')->>'outcome', (select group_fit->'dogs'->>'value' from venues where id='ipb');
\echo 4 clear an answer, close the venue, clear hours
select set_config('test.uid','99999999-9999-9999-9999-999999999999', false);
select admin_update_venue('ipb', '{"fit":{"dogs":"unknown"},"status":"closed","hours":null}') ->> 'status';
select status, hours_source, group_fit->'dogs' dogs from venues where id='ipb';
update venues set status='active' where id='ipb';
select status from venues where id='ipb';

-- Food hall: stored as kitchen yes + types food_hall, so it counts as food on site.
select set_config('test.uid','99999999-9999-9999-9999-999999999999', false);
select admin_update_venue('ipb', '{"fit":{"kitchen":"food_hall"}}') -> 'group_fit' -> 'kitchen';
do $$ begin
  if (select group_fit #>> '{kitchen,value}' from venues where id = 'ipb') <> 'yes'
     or (select group_fit #> '{kitchen,types}' from venues where id = 'ipb') <> '["food_hall"]' then
    raise exception 'food hall not stored';
  end if;
end $$;
