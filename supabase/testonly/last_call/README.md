# Last Call: TEST ONLY

Do not apply anything in this folder to the live Supabase project, and do not copy it into
`supabase/migrations/`. Aubrey's rule (Dec 12, 2026): until Apple (Guideline 5.3.1) and the
promotions lawyer have answered and Aubrey confirms launch in the project thread, Last Call runs
only on fake users, fake breweries and fake entries in a separate test database.

- `engine.sql`  schema + drawing engine (self-contained `lastcall` schema, its own fake people table)
- `test.sql`    builds a fake month and checks the rules

Run locally:

    createdb lastcall_test && psql -d lastcall_test -f engine.sql -f test.sql
