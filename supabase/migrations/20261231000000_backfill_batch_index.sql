-- backfill_batch looks up other active venues that share a website for every row it returns.
-- Without this index that took ~6.4 s for 200 rows, close to the API's 8 s limit, and the
-- Dec 7 nightly run got a 500 from it. With it: ~20 ms.
create index if not exists venues_website_norm_idx on venues (lower(rtrim(website, '/'))) where status = 'active';
