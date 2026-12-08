-- Splash shows trivia topics instead of the quote (Aubrey, Dec 8): this week's and next week's
-- themes. Sent with their Monday dates so the app picks the right two by its own clock, even from
-- last open's cache. Only for people who can play trivia (flag 'trivia'); others keep the quote.
-- A staff splash message still replaces everything.
create or replace function splash_info()
returns jsonb
language sql stable security definer set search_path = public as $$
  with wk as (select (date_trunc('week', (now() at time zone 'America/New_York') - interval '4 hours'))::date as w)
  select jsonb_build_object(
    'breweries', (select count(*) from venues where status = 'active'),
    'quotes', coalesce((select value::jsonb from app_config where key = 'splash_quotes'), '[]'::jsonb),
    'message', nullif(btrim(coalesce((select value from app_config where key = 'splash_message'), '')), ''),
    'trivia', case when flag_on('trivia') then coalesce((
        select jsonb_agg(jsonb_build_object('week_of', t.week_of, 'theme', t.theme) order by t.week_of)
          from trivia_themes t, wk
         where t.week_of between wk.w - 7 and wk.w + 21 and btrim(t.theme) <> ''), '[]'::jsonb) end);
$$;
grant execute on function splash_info() to anon, authenticated;
