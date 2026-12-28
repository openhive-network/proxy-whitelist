-- urls.serialized_url: the URL Standard form whitelist_urls stores beside the
-- extracted spelling, the endpoints that match it (check_url, is_whitelisted,
-- is_url_blacklisted, url_accounts) and the install's backfill of rows that
-- predate it. Run against an installed app by .aidev/run-checks.sh's install
-- step; any failed case raises. Everything it writes is rolled back.
BEGIN;
SET ROLE proxy_whitelist_owner;

DO $$
DECLARE
    __block CONSTANT INT := (SELECT stream_sentinel_block FROM proxy_whitelist_app.app_status) + 10;
    __respelled CONSTANT TEXT := 'https://Serialized-Test.INVALID:443/a b.jpg';
    __respelled_form CONSTANT TEXT := 'https://serialized-test.invalid/a%20b.jpg';
    __unicode CONSTANT TEXT := 'https://usermedia.serialized-test.ʜɢɢ/x.png';
    __unicode_form CONSTANT TEXT := 'https://usermedia.serialized-test.xn--1naa6o/x.png';
    __plain CONSTANT TEXT := 'https://serialized-test.invalid/plain.png';
    __junk CONSTANT TEXT := 'https://serialized-test.invalid![x.jpg';
    -- Two spellings of one form, the first by alice, the second by bob.
    __black CONSTANT TEXT := 'HTTPS://serialized-test.invalid/black.png';
    __black_twin CONSTANT TEXT := 'https://serialized-test.invalid:443/black.png';
    __black_form CONSTANT TEXT := 'https://serialized-test.invalid/black.png';
    __alice INT;
    __bob INT;
    __got TEXT[];
    __count BIGINT;
BEGIN
    IF NOT (SELECT urls_serialized FROM proxy_whitelist_app.app_status)
       OR to_regclass('proxy_whitelist_app.urls_serialized_url_md5_idx') IS NULL THEN
        RAISE EXCEPTION 'install: serialized_url is not backfilled and indexed';
    END IF;

    __alice := proxy_whitelist_app.ensure_account(2147000401, 'ser-alice', __block);
    __bob := proxy_whitelist_app.ensure_account(2147000402, 'ser-bob', __block);
    PERFORM proxy_whitelist_app.whitelist_urls(
        ARRAY[__respelled, __unicode, __plain, __junk, __black], __alice, __block);
    PERFORM proxy_whitelist_app.whitelist_urls(ARRAY[__black_twin], __bob, __block);

    __got := ARRAY(
        SELECT u.url || ' -> ' || coalesce(u.serialized_url, 'NULL')
        FROM proxy_whitelist_app.urls u
        WHERE u.url IN (__respelled, __unicode, __plain, __junk)
        ORDER BY u.url COLLATE "C"
    );
    IF __got IS DISTINCT FROM ARRAY[
        __respelled || ' -> ' || __respelled_form,
        __junk || ' -> NULL',
        __plain || ' -> ' || __plain,
        __unicode || ' -> ' || __unicode_form
    ] THEN
        RAISE EXCEPTION 'whitelist_urls: stored %', __got;
    END IF;

    IF proxy_whitelist_endpoints.check_url(__respelled_form) != 'whitelisted'
       OR NOT proxy_whitelist_endpoints.is_whitelisted(__respelled_form) THEN
        RAISE EXCEPTION 'check_url: % is not whitelisted under %', __respelled_form, __respelled;
    END IF;
    IF proxy_whitelist_endpoints.check_url(__unicode_form) != 'whitelisted' THEN
        RAISE EXCEPTION 'check_url: % is not whitelisted under %', __unicode_form, __unicode;
    END IF;
    IF proxy_whitelist_endpoints.check_url(__plain) != 'whitelisted'
       OR proxy_whitelist_endpoints.check_url(__plain || '?other') != 'unknown' THEN
        RAISE EXCEPTION 'check_url: a url that serializes unchanged is not matched as before';
    END IF;
    IF proxy_whitelist_endpoints.check_url(__respelled_form, ARRAY['ser-alice']) != 'unknown' THEN
        RAISE EXCEPTION 'check_url: the caller''s blacklist of the only author is ignored';
    END IF;
    -- Only the serialized form matches: the raw spelling and junk that does
    -- not parse are never found.
    IF proxy_whitelist_endpoints.check_url(__respelled) != 'unknown'
       OR proxy_whitelist_endpoints.check_url(__junk) != 'unknown' THEN
        RAISE EXCEPTION 'check_url: matched a spelling other than the serialized form';
    END IF;

    __got := ARRAY(SELECT account FROM proxy_whitelist_endpoints.url_accounts(__black_form) ORDER BY 1);
    IF __got IS DISTINCT FROM ARRAY['ser-alice', 'ser-bob'] THEN
        RAISE EXCEPTION 'url_accounts: % for the authors of both spellings', __got;
    END IF;

    -- Blacklisting one spelling blacklists the form, whichever other
    -- spelling is whitelisted.
    INSERT INTO proxy_whitelist_app.blacklisted_urls (url_id)
    SELECT id FROM proxy_whitelist_app.urls WHERE url = __black;
    IF proxy_whitelist_endpoints.check_url(__black_form) != 'blacklisted'
       OR NOT proxy_whitelist_endpoints.is_url_blacklisted(__black_form) THEN
        RAISE EXCEPTION 'check_url: % is not blacklisted through %', __black_form, __black;
    END IF;

    -- The backfill fills the rows that predate the column once, keeping url.
    UPDATE proxy_whitelist_app.urls SET serialized_url = NULL
    WHERE url IN (__respelled, __unicode, __plain, __junk);
    UPDATE proxy_whitelist_app.app_status SET urls_serialized = FALSE;
    __count := proxy_whitelist_app.backfill_serialized_urls();
    IF __count < 4 OR NOT (SELECT urls_serialized FROM proxy_whitelist_app.app_status) THEN
        RAISE EXCEPTION 'backfill_serialized_urls: updated % rows', __count;
    END IF;
    __got := ARRAY(
        SELECT u.url || ' -> ' || coalesce(u.serialized_url, 'NULL')
        FROM proxy_whitelist_app.urls u
        WHERE u.url IN (__respelled, __unicode, __plain, __junk)
        ORDER BY u.url COLLATE "C"
    );
    IF __got IS DISTINCT FROM ARRAY[
        __respelled || ' -> ' || __respelled_form,
        __junk || ' -> NULL',
        __plain || ' -> ' || __plain,
        __unicode || ' -> ' || __unicode_form
    ] THEN
        RAISE EXCEPTION 'backfill_serialized_urls: left %', __got;
    END IF;
    UPDATE proxy_whitelist_app.urls SET serialized_url = NULL WHERE url = __plain;
    __count := proxy_whitelist_app.backfill_serialized_urls();
    IF __count != 0
       OR (SELECT serialized_url FROM proxy_whitelist_app.urls WHERE url = __plain) IS NOT NULL THEN
        RAISE EXCEPTION 'backfill_serialized_urls: ran again once done';
    END IF;
END
$$;

ROLLBACK;
