-- Opening splash: brewery count + a rotating Crackem quote, or a message that replaces the quote.
-- Quotes and message live in app_config so staff can change them without an app update.
insert into app_config (key, value) values
  ('splash_quotes', '["Every city has a story. Some are on tap.","Find what''s crackin''.","New town, new taps.","Drink local. Discover more."]'),
  ('splash_message', '')
on conflict (key) do nothing;

create or replace function splash_info()
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'breweries', (select count(*) from venues where status = 'active'),
    'quotes', coalesce((select value::jsonb from app_config where key = 'splash_quotes'), '[]'::jsonb),
    'message', nullif(btrim(coalesce((select value from app_config where key = 'splash_message'), '')), ''));
$$;
grant execute on function splash_info() to anon, authenticated;

-- Staff: edit the quote list and the message (blank message = show quotes).
create or replace function admin_set_splash(p_quotes jsonb, p_message text)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if jsonb_typeof(p_quotes) <> 'array' or jsonb_array_length(p_quotes) = 0 then
    raise exception 'need at least one quote';
  end if;
  insert into app_config (key, value) values ('splash_quotes', p_quotes::text)
    on conflict (key) do update set value = excluded.value;
  insert into app_config (key, value) values ('splash_message', coalesce(btrim(p_message), ''))
    on conflict (key) do update set value = excluded.value;
  return splash_info();
end $$;
revoke all on function admin_set_splash(jsonb, text) from public, anon;
grant execute on function admin_set_splash(jsonb, text) to authenticated;
