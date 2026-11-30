-- Hours can also come from the brewery's own Instagram bio (Aubrey, 2026-11-30).
-- Still never from Google. Order of trust: brewery (set in app) > website > instagram.
alter table venues drop constraint if exists venues_hours_source_check;
alter table venues add constraint venues_hours_source_check
  check (hours_source in ('website', 'instagram', 'brewery'));
