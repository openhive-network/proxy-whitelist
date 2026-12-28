# img2

## Debris urls rows and their cleaned companions (proxy-whitelist#17)

Rows captured with markup around the URL (a trailing `'`, `\_` escapes,
`</center>`, `https://https://`, a host run into `![`) get a cleaned companion
row from `backfill_cleaned_urls()`, which `install_app.sh` runs once
(`app_status.urls_cleaned`) and labels `stream_head_block + 1` so replicas
receive the rows on their next sync. The raw rows are kept.

Rows the cleaner changes, and how many of them still lack a companion (0 after
the backfill, on the primary and, after a sync, on a replica). A full pass over
`urls` (about 67 M rows in December 2026):

```sql
SELECT count(*) AS changed,
       count(*) FILTER (WHERE NOT EXISTS (
           SELECT 1 FROM proxy_whitelist_app.urls c
           WHERE md5(c.url) = md5(d.cleaned) AND c.url = d.cleaned)) AS without_companion
FROM (
    SELECT u.url, proxy_whitelist_app.clean_extracted_url(u.url) AS cleaned
    FROM proxy_whitelist_app.urls u
) AS d
WHERE d.cleaned != d.url;
```

A row with no plausible host anywhere in it (`https://ste![IMG.jpg`) cleans
to NULL and is not counted. A row whose only authors are blacklisted accounts
(or that has no url_authors row) gets no companion, since `whitelist_urls()`
skips those accounts, and stays in `without_companion`.
A replica has no `clean_extracted_url()`: compare its `urls` count with the
primary's instead.

Accepted loss: `{`, `}`, `|`, `^` and `\` end a URL in the path and query too,
so formula-image URLs such as `latex.codecogs.com/gif.latex?x^2` are stored up
to the first of them.
