SET ROLE proxy_whitelist_owner;

-- Ensure an account exists in the local accounts table.
-- Called during processing as authors are encountered.
-- Returns the local proxy_whitelist_app.accounts.id.
-- _block is the block that introduces the account to this app; an account
-- that already exists keeps the block it was first seen at.
DROP FUNCTION IF EXISTS proxy_whitelist_app.ensure_account(INT, VARCHAR);
CREATE OR REPLACE FUNCTION proxy_whitelist_app.ensure_account(
    _hive_id INT,
    _name VARCHAR(16),
    _block INT
)
RETURNS INT
LANGUAGE sql
AS $$
    INSERT INTO proxy_whitelist_app.accounts (hive_id, name, first_block)
    VALUES (_hive_id, _name, _block)
    ON CONFLICT (hive_id) DO UPDATE SET name = EXCLUDED.name
    RETURNING id;
$$;

-- Whitelist a batch of URLs for an author.
-- Replaces the old redis_whitelist_urls() plpython3u function.
-- Takes a local account ID (from ensure_account) instead of author name.
-- Set-based INSERTs instead of row-by-row Redis pipeline.
-- _block is the block of the post/account update the URLs come from; rows
-- that already exist keep the block they were first seen at.
DROP FUNCTION IF EXISTS proxy_whitelist_app.whitelist_urls(TEXT[], INT);
CREATE OR REPLACE FUNCTION proxy_whitelist_app.whitelist_urls(
    _urls TEXT[],
    _author_id INT,
    _block INT
)
RETURNS INT
LANGUAGE plpgsql
AS $$
DECLARE
    __count INT;
BEGIN
    -- Skip blacklisted accounts
    IF EXISTS (SELECT 1 FROM proxy_whitelist_app.blacklisted_accounts WHERE account_id = _author_id) THEN
        RETURN 0;
    END IF;

    -- Batch insert URLs (text stored once, md5 expression index for uniqueness)
    INSERT INTO proxy_whitelist_app.urls (url, serialized_url, first_block)
    SELECT u, proxy_whitelist_app.serialize_url(u), _block
    FROM (SELECT DISTINCT u FROM unnest(_urls) AS u WHERE u IS NOT NULL) AS d
    ON CONFLICT ((md5(url))) DO NOTHING;

    -- Batch insert author associations (integer IDs only)
    -- Join via md5 to use the expression index on urls(md5(url))
    INSERT INTO proxy_whitelist_app.url_authors (url_id, author_id, first_block)
    SELECT u.id, _author_id, _block
    FROM unnest(_urls) AS input_url
    JOIN proxy_whitelist_app.urls u ON md5(u.url) = md5(input_url) AND u.url = input_url
    ON CONFLICT DO NOTHING;

    GET DIAGNOSTICS __count = ROW_COUNT;
    RETURN __count;
END;
$$;

-- One-time fill of urls.serialized_url for the rows that predate it, then
-- its md5 index (built after the fill rather than updated by it). Does
-- nothing but ensure the index once app_status.urls_serialized is set, so
-- install_app.sh can call it on every install. Returns the rows updated.
CREATE OR REPLACE FUNCTION proxy_whitelist_app.backfill_serialized_urls()
RETURNS BIGINT
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    __count BIGINT := 0;
BEGIN
    IF NOT (SELECT urls_serialized FROM proxy_whitelist_app.app_status) THEN
        UPDATE proxy_whitelist_app.urls
           SET serialized_url = proxy_whitelist_app.serialize_url(url)
         WHERE serialized_url IS NULL;
        GET DIAGNOSTICS __count = ROW_COUNT;
        UPDATE proxy_whitelist_app.app_status SET urls_serialized = TRUE;
        RAISE NOTICE 'urls: computed serialized_url of % rows', __count;
    END IF;
    CREATE INDEX IF NOT EXISTS urls_serialized_url_md5_idx
        ON proxy_whitelist_app.urls (md5(serialized_url));
    RETURN __count;
END;
$$;

-- One-time companion rows for urls captured with markup around them (the
-- extraction before clean_extracted_url()): for every row whose text that
-- function changes, the cleaned text is whitelisted for each author of the
-- raw row, through whitelist_urls() (so a blacklisted account gains nothing).
-- The raw rows are kept. Labelled stream_head_block + 1, as backfill_accounts()
-- labels its rows, so replicas receive them. Does nothing once
-- app_status.urls_cleaned is set. Returns the author associations written.
CREATE OR REPLACE FUNCTION proxy_whitelist_app.backfill_cleaned_urls()
RETURNS BIGINT
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    __block INT;
    __rec RECORD;
    __count BIGINT := 0;
BEGIN
    IF (SELECT urls_cleaned FROM proxy_whitelist_app.app_status) THEN
        RETURN 0;
    END IF;
    SELECT stream_head_block + 1 INTO STRICT __block FROM proxy_whitelist_app.app_status;
    IF __block IS NULL THEN
        RAISE EXCEPTION 'backfill_cleaned_urls: app_status.stream_head_block is not recorded (check_stream_rewind() runs first)';
    END IF;

    FOR __rec IN
        SELECT ua.author_id, array_agg(DISTINCT c.cleaned) AS urls
        FROM (
            SELECT u.id, u.url, proxy_whitelist_app.clean_extracted_url(u.url) AS cleaned
            FROM proxy_whitelist_app.urls u
        ) AS c
        JOIN proxy_whitelist_app.url_authors ua ON ua.url_id = c.id
        WHERE c.cleaned != c.url
        GROUP BY ua.author_id
    LOOP
        __count := __count + proxy_whitelist_app.whitelist_urls(__rec.urls, __rec.author_id, __block);
    END LOOP;

    UPDATE proxy_whitelist_app.app_status SET urls_cleaned = TRUE;
    RAISE NOTICE 'urls: cleaned companions written for % author associations at block %', __count, __block;
    RETURN __count;
END;
$$;

-- Record an account's current avatar/cover as of _block. A change is written
-- only when the values differ from the stored ones, so updated_block moves
-- only when the profile images do. An account that never had either image
-- gets no row (nor an accounts row); one that drops both keeps a row of NULLs
-- so the removal reaches the profile stream.
CREATE OR REPLACE FUNCTION proxy_whitelist_app.set_account_profile(
    _hive_id INT,
    _name VARCHAR(16),
    _avatar_url TEXT,
    _cover_url TEXT,
    _block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    IF _avatar_url IS NULL AND _cover_url IS NULL THEN
        UPDATE proxy_whitelist_app.account_profiles p
           SET avatar_url = NULL, cover_url = NULL, updated_block = _block
          FROM proxy_whitelist_app.accounts a
         WHERE a.hive_id = _hive_id
           AND p.account_id = a.id
           AND (p.avatar_url IS NOT NULL OR p.cover_url IS NOT NULL);
        RETURN;
    END IF;

    INSERT INTO proxy_whitelist_app.account_profiles (account_id, avatar_url, cover_url, updated_block)
    VALUES (proxy_whitelist_app.ensure_account(_hive_id, _name, _block), _avatar_url, _cover_url, _block)
    ON CONFLICT (account_id) DO UPDATE
        SET avatar_url = EXCLUDED.avatar_url,
            cover_url = EXCLUDED.cover_url,
            updated_block = EXCLUDED.updated_block
        WHERE (account_profiles.avatar_url, account_profiles.cover_url)
              IS DISTINCT FROM (EXCLUDED.avatar_url, EXCLUDED.cover_url);
END;
$$;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.ensure_account(INT, VARCHAR, INT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.ensure_account(INT, VARCHAR, INT)
    TO proxy_whitelist_user;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.whitelist_urls(TEXT[], INT, INT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.whitelist_urls(TEXT[], INT, INT)
    TO proxy_whitelist_user;

RESET ROLE;
