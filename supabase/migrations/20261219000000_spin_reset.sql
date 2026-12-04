-- Spin Day demo reset: staff can clear their own spin at a brewery for today, so they can spin again.
create or replace function reset_my_spin(p_venue text)
returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not is_admin() then raise exception 'not allowed'; end if;
  delete from spin_results
   where user_id = auth.uid() and venue_id = p_venue
     and local_date = venue_local_date(p_venue, now());
  return found;
end $$;
revoke all on function reset_my_spin(text) from public, anon;
grant execute on function reset_my_spin(text) to authenticated;
