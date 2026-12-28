-- plpython3u functions for extracting and resolving image URLs from post content.

-- The URL an author meant from text that holds it: the leftmost http(s) URL
-- whose authority is a plausible host ([A-Za-z0-9.-]+ with an optional port),
-- after markdown backslash escapes and the HTML entities &amp; &lt; &gt;
-- &quot; &#39; are decoded; markup around it (quotes, braces, tags, a scheme
-- doubled in front of it) is left out, as is trailing ', ", }, ), ], . or ,.
-- Whitespace inside the text is kept (a json_metadata image or a stored url
-- is one URL); use extract_image_urls() for a post body. NULL where no such
-- URL is found. Idempotent: a result cleans to itself.
--
-- Called with NULL, it also leaves its helpers in GD['clean_extracted_url']
-- for extract_image_urls(): decode(text), trim(capture), clean(text) and the
-- body-text regex fragments HOST and UNIT (one URL character or a balanced
-- parenthesised run).
CREATE OR REPLACE FUNCTION proxy_whitelist_app.clean_extracted_url(url TEXT)
RETURNS TEXT
LANGUAGE plpython3u
IMMUTABLE
PARALLEL SAFE
AS $BODY$
    cleaner = GD.get('clean_extracted_url')
    if cleaner is None:
        import re
        import types

        ESCAPE_OR_ENTITY = re.compile(r"""\\+([!#$%&'()*+,\-./:;=?@\[\]_~])|&(amp|lt|gt|quot|#39);""")
        ENTITIES = {'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', '#39': "'"}
        TRAILING = '\'",.}])'

        def fragments(whitespace_ends):
            ws = r'\s' if whitespace_ends else ''
            plain = r"""[^%s"<>\[\]()'`{}|^\\]""" % ws
            # An apostrophe followed by another URL character is content
            # (f'(x)); otherwise it is the quote around the URL.
            quote = r"""'(?!/>)(?=[^%s"<>\[\])'`{}|^\\,;])""" % ws
            unit = r'(?:%s|%s|\((?:%s|%s)*\))' % (plain, quote, plain, quote)
            # A host is followed by the path, query or fragment, or ends the
            # URL before a closing quote or bracket (never before markup).
            host = r'[A-Za-z0-9.-]+(?::[0-9]+)?(?=[/?#%s"\')\]}]|$)' % ws
            return host, unit

        def decode(text):
            if '\\' not in text and '&' not in text:
                return text
            while True:
                decoded = ESCAPE_OR_ENTITY.sub(
                    lambda m: m.group(1) if m.group(1) is not None else ENTITIES[m.group(2)], text)
                if decoded == text:
                    return text
                text = decoded

        def trim(capture):
            url = capture
            while url:
                last = url[-1]
                if last in TRAILING and (last != ')' or url.count('(') < url.count(')')):
                    url = url[:-1]
                else:
                    break
            return url if PLAUSIBLE.match(url) else None

        def clean(text):
            m = WHOLE_URL.search(decode(text.strip()))
            return trim(m.group(0).rstrip()) if m else None

        body_host, body_unit = fragments(True)
        whole_host, whole_unit = fragments(False)
        WHOLE_URL = re.compile(r'https?://%s%s*' % (whole_host, whole_unit), re.IGNORECASE)
        PLAUSIBLE = re.compile(r'https?://[A-Za-z0-9.-]+(?::[0-9]+)?(?:[/?#]|$)', re.IGNORECASE)
        cleaner = GD['clean_extracted_url'] = types.SimpleNamespace(
            decode=decode, trim=trim, clean=clean, HOST=body_host, UNIT=body_unit)
    return None if url is None else cleaner.clean(url)
$BODY$;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.clean_extracted_url(TEXT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.clean_extracted_url(TEXT)
    TO proxy_whitelist_user;


-- Image URLs in a post: <img src> and markdown image targets, bare URLs with
-- an image extension in the body, and json_metadata's image array, each
-- cleaned as clean_extracted_url() describes (in the body, whitespace ends a
-- URL).
CREATE OR REPLACE FUNCTION proxy_whitelist_app.extract_image_urls(
    body TEXT,
    json_metadata TEXT
)
RETURNS TEXT[]
LANGUAGE plpython3u
STABLE
AS $BODY$
    import re, json

    cleaner = GD.get('clean_extracted_url')
    if cleaner is None:
        plpy.execute('SELECT proxy_whitelist_app.clean_extracted_url(NULL)')
        cleaner = GD['clean_extracted_url']
    HOST, UNIT = cleaner.HOST, cleaner.UNIT
    # A scheme doubled in front of the URL (https://https://host/...) is skipped.
    URL = r'(?:https?://)*(https?://%s%s*)' % (HOST, UNIT)

    urls = set()
    IMAGE_RE = re.compile(
        r'https?://(?=%s)%s*\.(?:tiff?|jpe?g|gif|png|svg|ico|webp|heic|heif|jfif|bmp|avif|apng)(?:\?%s*)?'
        % (HOST, UNIT, UNIT),
        re.IGNORECASE
    )
    HTTP_RE = re.compile(r'^https?://', re.IGNORECASE)
    IMG_SRC_RE = re.compile(
        r'<img\s[^>]*?src\s*=\s*["\']?' + URL,
        re.IGNORECASE
    )
    # Markdown image: ![alt](url) or ![alt](url "title") or ![alt](<url>).
    # Like <img>, the syntax itself declares an image, so no extension is
    # required (IPFS gateways, CDN paths and proxied /p/ URLs have none).
    MD_IMG_RE = re.compile(
        r'!\[[^\]]*\]\(\s*<?' + URL,
        re.IGNORECASE
    )

    def add(capture):
        url = cleaner.trim(capture)
        if url is not None:
            urls.add(url)

    # Extract from body
    if body:
        text = cleaner.decode(body)
        # URLs in <img> tags are images by definition, regardless of extension
        for m in IMG_SRC_RE.finditer(text):
            add(m.group(1))
        # Same for markdown image syntax
        for m in MD_IMG_RE.finditer(text):
            add(m.group(1))
        # Also scan for bare URLs with known image extensions (markdown, etc.)
        for m in IMAGE_RE.finditer(text):
            add(m.group(0))

    # Extract from json_metadata 'image' array
    # Trust the posting app: any HTTP URL in the image array is an image
    if json_metadata:
        try:
            meta = json.loads(json_metadata)
            if not isinstance(meta, dict):
                return list(urls)
            for img in meta.get('image', []):
                if isinstance(img, str) and HTTP_RE.match(img):
                    url = cleaner.clean(img)
                    if url is not None:
                        urls.add(url)
        except (json.JSONDecodeError, TypeError, AttributeError):
            pass

    return list(urls)
$BODY$;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.extract_image_urls(TEXT, TEXT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.extract_image_urls(TEXT, TEXT)
    TO proxy_whitelist_user;


CREATE OR REPLACE FUNCTION proxy_whitelist_app.resolve_proxy_url(url TEXT)
RETURNS TEXT[]
LANGUAGE plpython3u
STABLE
AS $BODY$
    import re

    # Skip uploads (DQm... hashes) — these are served via upload path, not proxy
    if re.match(r'https?://images\.hive\.blog/DQm', url):
        return None

    result = set()
    result.add(url)  # always include raw URL

    # Proxy-wrapped: images.hive.blog/p/{base58} or steemitimages.com/p/{base58}
    m = re.match(r'https?://(?:images\.hive\.blog|steemitimages\.com)/p/([A-Za-z1-9]+)', url)
    if m:
        try:
            import base58
            decoded = base58.b58decode(m.group(1))
            if len(decoded) > 2:
                raw = decoded.decode('utf-8', errors='replace')
                if raw.startswith('http'):
                    # Plain base58 encoding (no multihash prefix)
                    result.add(raw)
                else:
                    # Multihash-prefixed encoding: strip 2-byte prefix
                    inner = decoded[2:].decode('utf-8', errors='replace')
                    if inner.startswith('http'):
                        result.add(inner)
        except Exception:
            pass
        return list(result)

    # Legacy format: images.hive.blog/{W}x{H}/{url}
    m = re.match(r'https?://(?:images\.hive\.blog|steemitimages\.com)/\d+x\d+/(https?://.+)', url)
    if m:
        nested = m.group(1)
        # steemit.com/ipfs/ -> ipfs.io/ipfs/ rewrite
        nested = re.sub(r'https?://steemit\.com/ipfs/', 'https://ipfs.io/ipfs/', nested)
        result.add(nested)
        return list(result)

    # steemitimages.com/0x0/{url}
    m = re.match(r'https?://steemitimages\.com/0x0/(https?://.+)', url)
    if m:
        result.add(m.group(1))
        return list(result)

    return list(result)
$BODY$;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.resolve_proxy_url(TEXT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.resolve_proxy_url(TEXT)
    TO proxy_whitelist_user;


-- Extract profile_image and cover_image from account metadata JSON fields.
CREATE OR REPLACE FUNCTION proxy_whitelist_app.extract_profile_urls(
    posting_json_metadata TEXT,
    json_metadata TEXT
)
RETURNS TEXT[]
LANGUAGE plpython3u
STABLE
AS $BODY$
    import json

    urls = set()

    for raw in [posting_json_metadata, json_metadata]:
        if not raw:
            continue
        try:
            meta = json.loads(raw)
            if not isinstance(meta, dict):
                continue
            profile = meta.get('profile', meta)
            if isinstance(profile, dict):
                for key in ('profile_image', 'cover_image'):
                    val = profile.get(key)
                    if isinstance(val, str) and val.startswith('http'):
                        urls.add(val)
        except (json.JSONDecodeError, TypeError, AttributeError):
            pass

    return list(urls) if urls else None
$BODY$;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.extract_profile_urls(TEXT, TEXT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.extract_profile_urls(TEXT, TEXT)
    TO proxy_whitelist_user;


-- The account's avatar (profile_image) and cover (cover_image) URLs, with the
-- parse rules of extract_profile_urls(). Where both metadata fields carry a
-- key, posting_json_metadata (where current Hive frontends write the profile)
-- wins over json_metadata.
CREATE OR REPLACE FUNCTION proxy_whitelist_app.extract_profile_images(
    posting_json_metadata TEXT,
    json_metadata TEXT,
    OUT avatar_url TEXT,
    OUT cover_url TEXT
)
LANGUAGE plpython3u
STABLE
AS $BODY$
    import json

    found = {}

    for raw in [posting_json_metadata, json_metadata]:
        if not raw:
            continue
        try:
            meta = json.loads(raw)
            if not isinstance(meta, dict):
                continue
            profile = meta.get('profile', meta)
            if isinstance(profile, dict):
                for key in ('profile_image', 'cover_image'):
                    val = profile.get(key)
                    if key not in found and isinstance(val, str) and val.startswith('http'):
                        found[key] = val
        except (json.JSONDecodeError, TypeError, AttributeError):
            pass

    return found.get('profile_image'), found.get('cover_image')
$BODY$;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.extract_profile_images(TEXT, TEXT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.extract_profile_images(TEXT, TEXT)
    TO proxy_whitelist_user;


-- The URL Standard (WHATWG) serialization of an extracted http(s) URL: the
-- string Node's `new URL(url).toString()` returns, which is what the
-- imagehoster sends to check_url. NULL where that parser would fail or the
-- scheme is not http/https. Python's urllib does not implement the URL
-- Standard; non-ASCII hosts go through the idna package's UTS #46 mapping.
CREATE OR REPLACE FUNCTION proxy_whitelist_app.serialize_url(url TEXT)
RETURNS TEXT
LANGUAGE plpython3u
IMMUTABLE
STRICT
PARALLEL SAFE
AS $BODY$
    serialize = GD.get('serialize_url')
    if serialize is None:
        import re
        import unicodedata

        class Failure(Exception):
            pass

        DEFAULT_PORTS = {'http': 80, 'https': 443}
        SCHEME_RE = re.compile(r'([A-Za-z][A-Za-z0-9+.\-]*):')
        C0 = frozenset(chr(c) for c in range(0x20))
        PERCENT_RE = re.compile(rb'%([0-9A-Fa-f]{2})')

        def encode_set(chars):
            return frozenset(chars), re.compile('[^!-~]|[%s]' % re.escape(chars))

        FRAGMENT_SET = encode_set(' "<>`')
        SPECIAL_QUERY_SET = encode_set(' "#<>\'')
        PATH_SET = encode_set(' "#<>?^`{}')
        USERINFO_SET = encode_set(' "#<>?^`{}/:;=@[\\]|')
        FORBIDDEN_DOMAIN = frozenset('\x00\t\n\r #/:<>?@[\\]^|%\x7f') | C0
        AUTHORITY_END = re.compile(r'[/\\?#]')
        DOUBLE_DOTS = ('..', '.%2e', '%2e.', '%2e%2e')

        def encode(text, which):
            chars, pattern = which
            if pattern.search(text) is None:
                return text
            return ''.join(
                c if ' ' <= c <= '~' and c not in chars
                else ''.join('%%%02X' % b for b in c.encode('utf-8'))
                for c in text
            )

        def percent_decode(text):
            return PERCENT_RE.sub(lambda m: bytes([int(m.group(1), 16)]), text.encode('utf-8'))

        def ipv4_number(part):
            if part == '':
                raise Failure()
            radix = 10
            if len(part) >= 2 and part[:2] in ('0x', '0X'):
                radix, part = 16, part[2:]
            elif len(part) >= 2 and part[0] == '0':
                radix, part = 8, part[1:]
            if part == '':
                return 0
            digits = {10: '0123456789', 16: '0123456789abcdefABCDEF', 8: '01234567'}[radix]
            if not all(c in digits for c in part):
                raise Failure()
            return int(part, radix)

        def ends_in_number(host):
            parts = host.split('.')
            if parts[-1] == '':
                if len(parts) == 1:
                    return False
                parts.pop()
            last = parts[-1]
            if last != '' and all(c in '0123456789' for c in last):
                return True
            try:
                ipv4_number(last)
            except Failure:
                return False
            return True

        def parse_ipv4(host):
            parts = host.split('.')
            if parts[-1] == '' and len(parts) > 1:
                parts.pop()
            if len(parts) > 4:
                raise Failure()
            numbers = [ipv4_number(p) for p in parts]
            if any(n > 255 for n in numbers[:-1]) or numbers[-1] >= 256 ** (5 - len(numbers)):
                raise Failure()
            address = numbers[-1]
            for i, n in enumerate(numbers[:-1]):
                address += n * 256 ** (3 - i)
            return '.'.join(str((address >> shift) & 0xFF) for shift in (24, 16, 8, 0))

        def parse_ipv6(text):
            pieces = [0] * 8
            index, compress, i, n = 0, None, 0, len(text)
            if text[:1] == ':':
                if text[1:2] != ':':
                    raise Failure()
                i, index = 2, 1
                compress = 1
            while i < n:
                if index == 8:
                    raise Failure()
                if text[i] == ':':
                    if compress is not None:
                        raise Failure()
                    i += 1
                    index += 1
                    compress = index
                    continue
                value = length = 0
                while length < 4 and i < n and text[i] in '0123456789abcdefABCDEF':
                    value = value * 16 + int(text[i], 16)
                    i += 1
                    length += 1
                if i < n and text[i] == '.':
                    if length == 0:
                        raise Failure()
                    i -= length
                    if index > 6:
                        raise Failure()
                    seen = 0
                    while i < n:
                        ipv4_piece = None
                        if seen > 0:
                            if text[i] == '.' and seen < 4:
                                i += 1
                            else:
                                raise Failure()
                        if i >= n or text[i] not in '0123456789':
                            raise Failure()
                        while i < n and text[i] in '0123456789':
                            digit = int(text[i])
                            if ipv4_piece is None:
                                ipv4_piece = digit
                            elif ipv4_piece == 0:
                                raise Failure()
                            else:
                                ipv4_piece = ipv4_piece * 10 + digit
                            if ipv4_piece > 255:
                                raise Failure()
                            i += 1
                        pieces[index] = pieces[index] * 0x100 + ipv4_piece
                        seen += 1
                        if seen in (2, 4):
                            index += 1
                    if seen != 4:
                        raise Failure()
                    break
                if i < n and text[i] == ':':
                    i += 1
                    if i >= n:
                        raise Failure()
                elif i < n:
                    raise Failure()
                pieces[index] = value
                index += 1
            if compress is not None:
                swaps = index - compress
                index = 7
                while index != 0 and swaps > 0:
                    pieces[index], pieces[compress + swaps - 1] = pieces[compress + swaps - 1], pieces[index]
                    index -= 1
                    swaps -= 1
            elif index != 8:
                raise Failure()
            best_start, best_len, start = None, 1, None
            for k in range(9):
                if k < 8 and pieces[k] == 0:
                    if start is None:
                        start = k
                elif start is not None:
                    if k - start > best_len:
                        best_start, best_len = start, k - start
                    start = None
            out, k = '', 0
            while k < 8:
                if k == best_start:
                    out += '::' if k == 0 else ':'
                    k += best_len
                    continue
                out += '%x' % pieces[k] + (':' if k < 7 else '')
                k += 1
            return '[' + out + ']'

        # The label checks follow Node's URL (ada) where it is laxer than
        # UTS #46: the joiner rule decides the whole label once a joiner is
        # met, and the bidi rule applies per label, to labels holding an R,
        # AL or AN character only.
        def joining_type_in(c, types):
            import idna.idnadata
            import idna.intranges
            return any(idna.intranges.intranges_contain(ord(c), idna.idnadata.joining_types.get(t, ()))
                       for t in types)

        def joiner_rule(label, i):
            if i > 0 and unicodedata.combining(label[i - 1]) == 9:
                return True
            if label[i] == '\u200d' or i == 0 or i + 1 >= len(label):
                return False
            return (any(joining_type_in(c, 'LD') for c in label[:i])
                    and any(joining_type_in(c, 'RD') for c in label[i + 1:]))

        def validate_label(label):
            if label == '':
                return
            if unicodedata.category(label[0]).startswith('M'):
                raise Failure()
            for i, c in enumerate(label):
                if c in '\u200c\u200d':
                    if not joiner_rule(label, i):
                        raise Failure()
                    return
            if any(unicodedata.bidirectional(c) in ('R', 'AL', 'AN') for c in label):
                import idna
                try:
                    idna.check_bidi(label)
                except idna.IDNAError:
                    raise Failure()

        def remap(text):
            import idna
            try:
                return idna.uts46_remap(text, std3_rules=False, transitional=False)
            except idna.IDNAError:
                raise Failure()

        def check_punycode_label(label):
            try:
                decoded = label[4:].encode('ascii').decode('punycode')
            except UnicodeError:
                raise Failure()
            if decoded.isascii() or remap(decoded) != decoded:
                raise Failure()
            validate_label(decoded)

        def to_ascii_label(label):
            if label[:4] == 'xn--':
                if not label.isascii():
                    raise Failure()
                check_punycode_label(label)
                return label
            if label.isascii():
                return label
            validate_label(label)
            return 'xn--' + label.encode('punycode').decode('ascii')

        # An all-ASCII domain is only lower-cased: Node checks "xn--" labels
        # only once some label has needed the full mapping.
        def domain_to_ascii(domain):
            if domain.isascii():
                return domain.lower()
            result = '.'.join(to_ascii_label(l) for l in remap(domain).split('.'))
            if result == '':
                raise Failure()
            return result

        def parse_host(text):
            if text[:1] == '[':
                if text[-1:] != ']':
                    raise Failure()
                return parse_ipv6(text[1:-1])
            domain = percent_decode(text).decode('utf-8', 'replace')
            ascii_domain = domain_to_ascii(domain)
            if any(c in FORBIDDEN_DOMAIN for c in ascii_domain):
                raise Failure()
            if ends_in_number(ascii_domain):
                return parse_ipv4(ascii_domain)
            return ascii_domain

        def split_host_port(text):
            in_brackets = False
            for i, c in enumerate(text):
                if c == '[':
                    in_brackets = True
                elif c == ']':
                    in_brackets = False
                elif c == ':' and not in_brackets:
                    return text[:i], text[i + 1:]
            return text, None

        def serialize_path(text):
            path = []
            segments = re.split(r'[/\\]', text)
            if text[:1] in ('/', '\\'):
                segments = segments[1:]
            for k, raw in enumerate(segments):
                last = k == len(segments) - 1
                buffer = encode(raw, PATH_SET)
                lowered = buffer.lower()
                if lowered in DOUBLE_DOTS:
                    if path:
                        path.pop()
                    if last:
                        path.append('')
                elif lowered in ('.', '%2e'):
                    if last:
                        path.append('')
                else:
                    path.append(buffer)
            return '/' + '/'.join(path)

        def serialize_or_fail(raw):
            text = raw.strip(''.join(C0) + ' ')
            text = text.replace('\t', '').replace('\n', '').replace('\r', '')
            m = SCHEME_RE.match(text)
            if not m or m.group(1).lower() not in DEFAULT_PORTS:
                return None
            scheme = m.group(1).lower()
            rest = text[m.end():].lstrip('/\\')
            end = AUTHORITY_END.search(rest)
            authority, rest = (rest, '') if end is None else (rest[:end.start()], rest[end.start():])
            userinfo, at, hostport = authority.rpartition('@')
            if at and hostport == '':
                raise Failure()
            host_text, port_text = split_host_port(hostport)
            if host_text == '':
                raise Failure()
            host = parse_host(host_text)
            port = ''
            if port_text:
                if not all(c in '0123456789' for c in port_text) or int(port_text) > 65535:
                    raise Failure()
                if int(port_text) != DEFAULT_PORTS[scheme]:
                    port = ':%d' % int(port_text)
            credentials = ''
            if at:
                username, colon, password = userinfo.partition(':')
                username, password = encode(username, USERINFO_SET), encode(password, USERINFO_SET)
                if username or password:
                    credentials = username + (':' + password if password else '') + '@'
            fragment = None
            if '#' in rest:
                rest, fragment = rest.split('#', 1)
            query = None
            if '?' in rest:
                rest, query = rest.split('?', 1)
            out = scheme + '://' + credentials + host + port + serialize_path(rest)
            if query is not None:
                out += '?' + encode(query, SPECIAL_QUERY_SET)
            if fragment is not None:
                out += '#' + encode(fragment, FRAGMENT_SET)
            return out

        def serialize_or_none(raw):
            try:
                return serialize_or_fail(raw)
            except Failure:
                return None

        serialize = GD['serialize_url'] = serialize_or_none
    return serialize(url)
$BODY$;

GRANT EXECUTE ON FUNCTION proxy_whitelist_app.serialize_url(TEXT)
    TO haf_admin WITH GRANT OPTION;
GRANT EXECUTE ON FUNCTION proxy_whitelist_app.serialize_url(TEXT)
    TO proxy_whitelist_user;
