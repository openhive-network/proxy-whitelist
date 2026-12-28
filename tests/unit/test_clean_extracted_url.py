"""proxy_whitelist_app.clean_extracted_url and extract_image_urls
(db/url_extraction.sql): the plpython bodies as installed, run here as plain
functions sharing one GD. The corpus is the debris measured in the whitelist
(proxy-whitelist#17), one case per class. No database."""
import json
import pathlib
import re
from typing import Any, Callable

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SQL = (ROOT / "db" / "url_extraction.sql").read_text()


def _body(signature: str) -> str:
    match = re.search(re.escape(signature) + r"\n.*?AS \$BODY\$\n(.*?)\$BODY\$", SQL, re.S)
    assert match, f"{signature} is not defined in db/url_extraction.sql"
    return match.group(1)


def _load() -> tuple[Callable[[str | None], str | None], Callable[[str | None, str | None], list[str]]]:
    namespace: dict[str, Any] = {}
    exec("def clean_extracted_url(url, GD):\n" + _body("FUNCTION proxy_whitelist_app.clean_extracted_url(url TEXT)"),
         namespace)
    exec("def extract_image_urls(body, json_metadata, GD, plpy):\n"
         + _body("FUNCTION proxy_whitelist_app.extract_image_urls(\n    body TEXT,\n    json_metadata TEXT\n)"),
         namespace)
    gd: dict[str, Any] = {}

    class Plpy:
        @staticmethod
        def execute(query: str) -> None:
            assert query == "SELECT proxy_whitelist_app.clean_extracted_url(NULL)", query
            namespace["clean_extracted_url"](None, gd)

    return (lambda url: namespace["clean_extracted_url"](url, gd),
            lambda body, meta: sorted(namespace["extract_image_urls"](body, meta, gd, Plpy)))


clean, extract = _load()


@pytest.mark.parametrize(("raw", "want"), [
    # Trailing quote after the query.
    ("https://www.skatehype.com/tempimg/tomydgk-24472-hive.jpg?1728721447'",
     "https://www.skatehype.com/tempimg/tomydgk-24472-hive.jpg?1728721447"),
    # Markdown-escaped underscore, with one backslash or a doubled one.
    ("https://cdn.steemitimages.com/DQmNx9P/DSC\\_5158.jpg", "https://cdn.steemitimages.com/DQmNx9P/DSC_5158.jpg"),
    ("https://cdn.steemitimages.com/DQmNx9P/DSC\\\\_5158.jpg", "https://cdn.steemitimages.com/DQmNx9P/DSC_5158.jpg"),
    # Host run into a markdown image: the image's URL.
    ("https://ste![IMG_20180117_151507.jpg](https://steemitimages.com/DQmA/IMG_2018.jpg)",
     "https://steemitimages.com/DQmA/IMG_2018.jpg"),
    # Junk punctuation inside ends the URL.
    ('https://i.imgur.com/SVK1Sb0.jpg" title="source: imgur.com', "https://i.imgur.com/SVK1Sb0.jpg"),
    ("https://a.com/x.png{width=100}", "https://a.com/x.png"),
    ("https://a.com/x.png|https://b.com/y.png", "https://a.com/x.png"),
    # Doubled scheme.
    ("https://https://vladlib.ru/wp-content/uploads/2021/03/8-2.jpg",
     "https://vladlib.ru/wp-content/uploads/2021/03/8-2.jpg"),
    # Trailing brace, bracket, parenthesis, period, comma.
    ("http://www.miblogdecineytv.com/wp-content/uploads/2012/03/Ghost2-150x150.jpg}",
     "http://www.miblogdecineytv.com/wp-content/uploads/2012/03/Ghost2-150x150.jpg"),
    ("https://a.com/x.png)", "https://a.com/x.png"),
    ("https://a.com/x.png].", "https://a.com/x.png"),
    ("https://a.com/x.png,", "https://a.com/x.png"),
    # Other backslash escapes.
    ("https://cdn.pixabay.com/photo/2015/10/29/12/08/book-1012275_960_720.jpg\\",
     "https://cdn.pixabay.com/photo/2015/10/29/12/08/book-1012275_960_720.jpg"),
    ("https://a.com/x.jpg\\[/img\\]", "https://a.com/x.jpg"),
    ("https://a.com/image\\(1\\).jpg", "https://a.com/image(1).jpg"),
    # Trailing HTML tag.
    ("https://cdn.steemitimages.com/DQmZT4N/24937b4762.jpeg</center>",
     "https://cdn.steemitimages.com/DQmZT4N/24937b4762.jpeg"),
    # An apostrophe followed by more URL is content.
    ("http://latex.codecogs.com/gif.latex?f'(x)&space;=&space;-1/x",
     "http://latex.codecogs.com/gif.latex?f'(x)&space;=&space;-1/x"),
    # HTML entities.
    ("https://i.imgur.com/xPC7p5N.png&lt;\\center", "https://i.imgur.com/xPC7p5N.png"),
    ("https://a.com/x.jpg?a=1&amp;b=2", "https://a.com/x.jpg?a=1&b=2"),
    ("https://a.com/x.jpg&quot;", "https://a.com/x.jpg"),
    # Valid URLs, including the spellings serialize_url normalizes, are kept.
    ("https://x.com/22d28ce1-Image 2019-06-04 at 12.23.15 pm.png",
     "https://x.com/22d28ce1-Image 2019-06-04 at 12.23.15 pm.png"),
    ("https://Example.COM:443/신혜원_231.jpg", "https://Example.COM:443/신혜원_231.jpg"),
    ("https://upload.wikimedia.org/wiki/File:Foo_(bar).jpg", "https://upload.wikimedia.org/wiki/File:Foo_(bar).jpg"),
    ("https://images.hive.blog/0x0/https://a.com/x.png", "https://images.hive.blog/0x0/https://a.com/x.png"),
    ("https://record.webp", "https://record.webp"),
])
def test_cleans_each_class_of_debris(raw: str, want: str) -> None:
    assert clean(raw) == want
    assert clean(want) == want


@pytest.mark.parametrize("raw", [
    "https://steemitimages.com>/DQmWvXR/persona.jpg",
    "https:// steemitimages.com/x.jpg",
    "https:///x.jpg",
    "https://user@a.com/x.jpg",
    "data:image/png;base64,iVBORw0KGgo=",
    "https://ste![IMG.jpg",
])
def test_is_null_without_a_plausible_host(raw: str) -> None:
    assert clean(raw) is None


def test_is_null_for_null() -> None:
    assert clean(None) is None


@pytest.mark.parametrize(("body", "want"), [
    ("<img src='https://h.example/a.jpg?x=1'>", ["https://h.example/a.jpg?x=1"]),
    ('<img src="https://h.example/a.jpg?x=1" />', ["https://h.example/a.jpg?x=1"]),
    ("look https://h.example/dir/DSC\\_5158.jpg here", ["https://h.example/dir/DSC_5158.jpg"]),
    ("https://ste![IMG.jpg](https://h.example/DQmX/IMG.jpg)", ["https://h.example/DQmX/IMG.jpg"]),
    ("https://https://h.example/8-2.jpg", ["https://h.example/8-2.jpg"]),
    ("![](https://https://h.example/8-2)", ["https://h.example/8-2"]),
    ("<center>https://h.example/x.png</center>", ["https://h.example/x.png"]),
    ("{https://h.example/x.png}", ["https://h.example/x.png"]),
    ("x = ['https://h.example/a.png', 'https://h.example/b.png']",
     ["https://h.example/a.png", "https://h.example/b.png"]),
    ("![f](http://latex.codecogs.com/gif.latex?f'(x)&space;=&space;-1/x) and more",
     ["http://latex.codecogs.com/gif.latex?f'(x)&space;=&space;-1/x"]),
    ("See https://h.example/a.jpg.", ["https://h.example/a.jpg"]),
    ("![a](https://h.example/p/abc \"title\")", ["https://h.example/p/abc"]),
    ("&lt;img src=&quot;https://h.example/a.png&quot;&gt;", ["https://h.example/a.png"]),
    ("![x](https://h.example/a_(b).png)", ["https://h.example/a_(b).png"]),
])
def test_extracts_the_url_the_author_meant(body: str, want: list[str]) -> None:
    assert extract(body, None) == want


def test_cleans_json_metadata_images() -> None:
    meta = json.dumps({"image": [
        "https://h.example/a.png</center>",
        "https://h.example/Image 2019 at 12.png",
        "https://https://h.example/b.jpg",
        "https://steemitimages.com>/DQm/persona.jpg",
        "ftp://h.example/c.png",
    ]})
    assert extract(None, meta) == [
        "https://h.example/Image 2019 at 12.png", "https://h.example/a.png", "https://h.example/b.jpg"]


def test_extraction_is_deterministic() -> None:
    body = "<img src='https://h.example/a.jpg?x=1'> https://h.example/dir/DSC\\_1.jpg ![](https://h.example/c)"
    assert extract(body, None) == extract(body, None)
    assert all(clean(url) == url for url in extract(body, None))
