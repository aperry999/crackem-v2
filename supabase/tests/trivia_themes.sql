-- Run after supabase/tests/trivia.sql (needs its venue sp1 and admin 2222…).
\echo themes: load, this week, next four weeks, clear, plain user refused
select set_config('test.uid','22222222-2222-2222-2222-222222222222',false);
select trivia_load_themes('[{"week_of":"2026-11-30","theme":"Holiday movies"},{"week_of":"2026-12-07","theme":"The Office","description":"Dunder Mifflin week"},{"week_of":"2026-12-14","theme":"Seinfeld"},{"week_of":"2027-02-01","theme":"Too far"}]');
select trivia_theme('2026-11-30')->>'theme' as this_week,
       jsonb_array_length(trivia_upcoming('2026-11-30')) as upcoming_2;
select trivia_load_themes('[{"week_of":"2026-12-14","theme":""}]');
select jsonb_array_length(trivia_upcoming('2026-11-30')) as upcoming_1;
select set_config('test.uid','44444444-4444-4444-4444-444444444444',false);
\set ON_ERROR_STOP 0
select trivia_load_themes('[]');
\set ON_ERROR_STOP 1
