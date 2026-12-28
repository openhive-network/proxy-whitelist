-- clean_extracted_url(): what extract_image_urls stores for markup around a
-- URL, and the install's backfill of cleaned companions for the urls rows
-- captured before it. Run against an installed app by .aidev/run-checks.sh's
-- install step; any failed case raises. Everything it writes is rolled back.
BEGIN;
SET ROLE proxy_whitelist_owner;

DO $$
DECLARE
    -- Below the stream head, which labels the backfill's rows head + 1.
    __block CONSTANT INT := (SELECT stream_head_block FROM proxy_whitelist_app.app_status) - 1;
    __quoted CONSTANT TEXT := 'https://clean-test.invalid/a.jpg?x=1''';
    __escaped CONSTANT TEXT := 'https://clean-test.invalid/dir/DSC\_5158.jpg';
    __doubled CONSTANT TEXT := 'https://https://clean-test.invalid/8-2.jpg';
    __tagged CONSTANT TEXT := 'https://clean-test.invalid/x.png</center>';
    __braced CONSTANT TEXT := 'https://clean-test.invalid/y.png}';
    __junk CONSTANT TEXT := 'https://clean-test![IMG.jpg';
    __by_blacklisted CONSTANT TEXT := 'https://clean-test.invalid/z.png''';
    __alice INT;
    __mallory INT;
    __got TEXT[];
    __count BIGINT;
BEGIN
    IF NOT (SELECT urls_cleaned FROM proxy_whitelist_app.app_status) THEN
        RAISE EXCEPTION 'install: backfill_cleaned_urls did not run';
    END IF;

    __got := ARRAY(SELECT t.u FROM unnest(proxy_whitelist_app.extract_image_urls(
        '<img src=''https://clean-test.invalid/a.jpg?x=1''> https://clean-test.invalid/dir/DSC\_5158.jpg '
        || 'https://clean-test![IMG.jpg](https://clean-test.invalid/DQmX/IMG.jpg) https://https://clean-test.invalid/8-2.jpg '
        || 'https://clean-test.invalid/x.png</center> {https://clean-test.invalid/y.png} '
        || '![f](http://latex.clean-test.invalid/gif.latex?f''(x)&space;=1)',
        '{"image": ["https://clean-test.invalid/m.png</center>"]}')) AS t(u) ORDER BY t.u COLLATE "C");
    IF __got IS DISTINCT FROM ARRAY[
        'http://latex.clean-test.invalid/gif.latex?f''(x)&space;=1',
        'https://clean-test.invalid/8-2.jpg',
        'https://clean-test.invalid/DQmX/IMG.jpg',
        'https://clean-test.invalid/a.jpg?x=1',
        'https://clean-test.invalid/dir/DSC_5158.jpg',
        'https://clean-test.invalid/m.png',
        'https://clean-test.invalid/x.png',
        'https://clean-test.invalid/y.png'
    ] THEN
        RAISE EXCEPTION 'extract_image_urls: extracted %', __got;
    END IF;

    -- Rows as the extraction before clean_extracted_url() stored them.
    __alice := proxy_whitelist_app.ensure_account(2147000501, 'clean-alice', __block);
    __mallory := proxy_whitelist_app.ensure_account(2147000502, 'clean-mallory', __block);
    PERFORM proxy_whitelist_app.whitelist_urls(
        ARRAY[__quoted, __escaped, __doubled, __tagged, __braced, __junk], __alice, __block);
    PERFORM proxy_whitelist_app.whitelist_urls(ARRAY[__by_blacklisted], __mallory, __block);
    INSERT INTO proxy_whitelist_app.blacklisted_accounts (account_id) VALUES (__mallory);

    UPDATE proxy_whitelist_app.app_status SET urls_cleaned = FALSE;
    __count := proxy_whitelist_app.backfill_cleaned_urls();
    IF __count < 5 OR NOT (SELECT urls_cleaned FROM proxy_whitelist_app.app_status) THEN
        RAISE EXCEPTION 'backfill_cleaned_urls: wrote % associations', __count;
    END IF;

    __got := ARRAY(
        SELECT u.url || ' @' || CASE u.first_block WHEN s.stream_head_block + 1 THEN 'head+1' WHEN __block THEN 'raw' END
               || ' ' || string_agg(a.name, ',')
        FROM proxy_whitelist_app.urls u
        CROSS JOIN proxy_whitelist_app.app_status s
        JOIN proxy_whitelist_app.url_authors ua ON ua.url_id = u.id
        JOIN proxy_whitelist_app.accounts a ON a.id = ua.author_id
        WHERE u.url LIKE 'https://clean-test.invalid/%' AND u.url NOT IN (__quoted, __escaped, __doubled, __tagged, __braced)
        GROUP BY u.url, u.first_block, s.stream_head_block
        ORDER BY u.url COLLATE "C"
    );
    IF __got IS DISTINCT FROM ARRAY[
        'https://clean-test.invalid/8-2.jpg @head+1 clean-alice',
        'https://clean-test.invalid/a.jpg?x=1 @head+1 clean-alice',
        'https://clean-test.invalid/dir/DSC_5158.jpg @head+1 clean-alice',
        'https://clean-test.invalid/x.png @head+1 clean-alice',
        'https://clean-test.invalid/y.png @head+1 clean-alice',
        'https://clean-test.invalid/z.png'' @raw clean-mallory'
    ] THEN
        RAISE EXCEPTION 'backfill_cleaned_urls: companions %', __got;
    END IF;

    IF proxy_whitelist_endpoints.check_url('https://clean-test.invalid/a.jpg?x=1') != 'whitelisted'
       OR proxy_whitelist_endpoints.check_url('https://clean-test.invalid/dir/DSC_5158.jpg') != 'whitelisted'
       OR proxy_whitelist_endpoints.check_url('https://clean-test.invalid/8-2.jpg') != 'whitelisted'
       OR proxy_whitelist_endpoints.check_url('https://clean-test.invalid/x.png') != 'whitelisted'
       OR proxy_whitelist_endpoints.check_url('https://clean-test.invalid/y.png') != 'whitelisted' THEN
        RAISE EXCEPTION 'check_url: a cleaned companion is not whitelisted';
    END IF;
    IF proxy_whitelist_endpoints.check_url('https://clean-test.invalid/z.png') != 'unknown' THEN
        RAISE EXCEPTION 'backfill_cleaned_urls: whitelisted for a blacklisted account';
    END IF;
    IF (SELECT count(*) FROM proxy_whitelist_app.urls
        WHERE url IN (__quoted, __escaped, __doubled, __tagged, __braced, __junk)) != 6 THEN
        RAISE EXCEPTION 'backfill_cleaned_urls: a raw row is gone';
    END IF;

    IF proxy_whitelist_app.backfill_cleaned_urls() != 0 THEN
        RAISE EXCEPTION 'backfill_cleaned_urls: ran again once done';
    END IF;
END
$$;

ROLLBACK;
