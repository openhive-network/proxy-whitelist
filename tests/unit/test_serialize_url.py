"""proxy_whitelist_app.serialize_url (db/url_extraction.sql): the plpython body as
installed, run here as a plain function. Expected values are what Node's
`new URL(raw).toString()` (the imagehoster's serializer) returns. No database."""
import pathlib
import re
from typing import Any, Callable

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]


def _load_serializer() -> Callable[[str], str | None]:
    sql = (ROOT / "db" / "url_extraction.sql").read_text()
    match = re.search(
        r"FUNCTION proxy_whitelist_app\.serialize_url\(url TEXT\)\n.*?AS \$BODY\$\n(.*?)\$BODY\$", sql, re.S)
    assert match, "serialize_url is not defined in db/url_extraction.sql"
    namespace: dict[str, Any] = {}
    exec("def serialize_url(url, GD):\n" + match.group(1), namespace)
    gd: dict[str, Any] = {}
    return lambda url: namespace["serialize_url"](url, gd)


serialize = _load_serializer()


@pytest.mark.parametrize(("raw", "want"), [
    # The spellings the imagehoster could not find (proxy-whitelist#16).
    ("https://Example.COM:443/a b.jpg", "https://example.com/a%20b.jpg"),
    ("https://x.com/2018-01-14-16-53-신혜원_231_resize.jpg",
     "https://x.com/2018-01-14-16-53-%EC%8B%A0%ED%98%9C%EC%9B%90_231_resize.jpg"),
    ("https://usermedia.actifit.ʜɢɢ/a.png", "https://usermedia.actifit.xn--1naa6o/a.png"),
    ("https://мойдомен.рф/x.png", "https://xn--d1acklchcc.xn--p1ai/x.png"),
    ("https://x.com/22d28ce1-Image 2019-06-04 at 12.23.15 pm.png",
     "https://x.com/22d28ce1-Image%202019-06-04%20at%2012.23.15%20pm.png"),
    ("Https://img.Esteem.ws/zelgjjw0jt.jpg", "https://img.esteem.ws/zelgjjw0jt.jpg"),
    ("https://record.webp", "https://record.webp/"),
    ("http://api.ning.com:80/files/a.jpg", "http://api.ning.com/files/a.jpg"),
    ("https://images.hive.blog/0x0/./crpyto-quant00_png/06.png",
     "https://images.hive.blog/0x0/crpyto-quant00_png/06.png"),
    ("https://a.com/a/b/../c.png", "https://a.com/a/c.png"),
    # Capture artefacts are re-encoded, not repaired.
    ("https://a.com/x.jpg?1728721447'", "https://a.com/x.jpg?1728721447%27"),
    ("https://a.com/x\\_y.png", "https://a.com/x/_y.png"),
    ("https://a.com/a|b\"c.png", "https://a.com/a|b%22c.png"),
    ("https://a.com/x#frag ment", "https://a.com/x#frag%20ment"),
    # Already serialized: unchanged.
    ("https://images.hive.blog/p/2bP4pJr4wVmqqhGD.png", "https://images.hive.blog/p/2bP4pJr4wVmqqhGD.png"),
    ("https://a.com/x.jpg?a=1&amp;b=2", "https://a.com/x.jpg?a=1&amp;b=2"),
    ("https://a.com/%7e%2F/x.png", "https://a.com/%7e%2F/x.png"),
    # Hosts: IP literals, and "xn--" labels passed through in an all-ASCII host.
    ("http://[2001:DB8::0:1]:80/x.png", "http://[2001:db8::1]/x.png"),
    ("http://0x7f.1/x.png", "http://127.0.0.1/x.png"),
    ("https://XN--ABC.com/", "https://xn--abc.com/"),
    ("https://\u05d01.com/x.png", "https://xn--1-zhc.com/x.png"),
    ("https://user:pass@a.com:8080/x", "https://user:pass@a.com:8080/x"),
])
def test_serializes_like_the_url_standard(raw: str, want: str) -> None:
    assert serialize(raw) == want


@pytest.mark.parametrize("raw", [
    "https://steemitimages.com![x.jpg",
    "ftp://a.com/x.png",
    "javascript:alert(1)",
    "https://a.com:99999/x.png",
    "http://1.2.3.4.5/",
    "http://[::1/",
    "https://",
    # Non-ASCII hosts: a label that is not valid punycode, a bidi rule
    # violation, a leading combining mark.
    "https://é.xn--abc/",
    "https://a\u05d0.com/x.png",
    "https://\u0301a.com/",
    "http://ab\u200d.com/",
])
def test_is_null_where_the_url_standard_fails(raw: str) -> None:
    assert serialize(raw) is None


def test_a_serialized_form_serializes_to_itself() -> None:
    for raw in ("https://Example.COM:443/a b.jpg", "https://usermedia.actifit.ʜɢɢ/a.png",
                "https://a.com/x.jpg?1728721447'"):
        once = serialize(raw)
        assert once is not None and serialize(once) == once
