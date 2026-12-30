"""Check the published website and, optionally, its running container."""

import json
import os
from html.parser import HTMLParser
from pathlib import Path
import re
import unittest
from urllib.error import HTTPError
from urllib.parse import unquote, urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener, urlopen


SITE = Path(__file__).resolve().parents[2] / "marketing/site/dist"
PAGES = ("/", "/en/", "/download/", "/en/download/", "/guide/", "/privacy/", "/faq/", "/press/")
BASE_URL = os.environ.get("SAYKUKU_SITE_URL", "").rstrip("/")
REVISION = os.environ.get("SAYKUKU_SITE_REVISION", "")


class References(HTMLParser):
    def __init__(self):
        super().__init__()
        self.urls = []
        self.installers = []

    def handle_starttag(self, tag, attrs):
        self.urls.extend(value for name, value in attrs if name in ("src", "href") and value)
        attrs = dict(attrs)
        if tag == "a" and "data-installer-version" in attrs:
            self.installers.append(attrs)


class NoRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class SiteTests(unittest.TestCase):
    def test_required_pages_exist(self):
        for route in PAGES:
            with self.subTest(route=route):
                self.assertTrue((SITE / route.lstrip("/") / "index.html").is_file())

    def test_setup_and_privacy_describe_the_same_voice_defaults(self):
        for route in ("guide", "privacy"):
            page = (SITE / route / "index.html").read_text()
            with self.subTest(route=route):
                self.assertIn("业务空间 ID", page)
                self.assertIn("默认「优先速度」", page)
                self.assertIn("「优先质量」", page)
                self.assertNotIn("默认二次整理", page)
                self.assertNotIn("超过 2 秒", page)
        privacy = (SITE / "privacy/index.html").read_text()
        self.assertIn("Sparkle", privacy)
        self.assertIn("设置 → 关于", privacy)

    def test_site_does_not_promise_unreleased_voice_protections(self):
        feed = json.loads((SITE / "ver.json").read_text())
        if feed["version"] == "1.0.12":
            privacy = (SITE / "privacy/index.html").read_text()
            guide = (SITE / "guide/index.html").read_text()
            self.assertIn("处理结束后再更改", privacy)
            self.assertIn("可见区域以外", privacy)
            self.assertNotIn("API Key 会取消进行中的语音请求", privacy)
            self.assertNotIn("选区未完整发送时会先询问", guide)
            self.assertNotIn("未复制的结果会保留到", guide)

    def test_internal_links_and_assets_exist(self):
        missing = []
        for page in SITE.rglob("*.html"):
            references = References()
            references.feed(page.read_text())
            route = "/" + page.relative_to(SITE).as_posix()
            for url in references.urls:
                if url.startswith("#"):
                    continue
                target = urlsplit(urljoin("https://say.anikuku.com" + route, url))
                if target.scheme != "https" or target.hostname != "say.anikuku.com":
                    continue
                path = SITE / unquote(target.path).lstrip("/")
                if not path.is_file() and not (path / "index.html").is_file():
                    missing.append(f"{page.relative_to(SITE)}: {url}")
        self.assertEqual(missing, [])

    def test_download_pages_match_the_legacy_feed(self):
        feed = json.loads((SITE / "ver.json").read_text())
        self.assertRegex(feed["version"], r"^\d+(?:\.\d+)+$")
        self.assertGreater(feed["build"], 0)
        self.assertEqual(feed["url"], "https://say.anikuku.com/download/")
        hashes = []
        for page, language in (("download/index.html", "zh"), ("en/download/index.html", "en")):
            text = (SITE / page).read_text()
            with self.subTest(page=page):
                references = References()
                references.feed(text)
                self.assertEqual(len(references.installers), 1)
                installer = references.installers[0]
                self.assertEqual(installer.get("href"), f'https://saykuku.ullrai.com/SayKuku-{feed["version"]}.dmg')
                self.assertEqual(installer["data-installer-version"], feed["version"])
                self.assertEqual(installer.get("data-installer-language"), language)
                self.assertIn("download", installer)
                self.assertNotIn("data-umami-event", installer)
                self.assertIn("/assets/installer-download.js", references.urls)
                checksums = re.findall(r"<code>([a-f0-9]{64})</code>", text)
                self.assertEqual(len(checksums), 1)
                hashes.append(checksums)
        self.assertEqual(hashes[0], hashes[1])


@unittest.skipUnless(BASE_URL, "Set SAYKUKU_SITE_URL to test a running deployment")
class DeployedSiteTests(unittest.TestCase):
    def fetch(self, route, *, follow_redirects=True):
        request = Request(BASE_URL + route, headers={"Cache-Control": "no-cache", "User-Agent": "SayKuku-SiteCheck/1.0"})
        open_url = urlopen if follow_redirects else build_opener(NoRedirects()).open
        return open_url(request, timeout=15)

    def test_health(self):
        with self.fetch("/healthz") as response:
            self.assertEqual(response.status, 200)
            self.assertEqual(response.read().strip(), b"ok")

    def test_pages_and_release_match_the_checkout(self):
        for route in PAGES:
            with self.subTest(route=route), self.fetch(route) as response:
                self.assertEqual(response.status, 200)
                self.assertIn(b"SayKuku", response.read())
        with self.fetch("/ver.json") as response:
            self.assertEqual(json.load(response), json.loads((SITE / "ver.json").read_text()))
            self.assertIn("no-store", response.headers.get("Cache-Control", ""))

    def test_directory_redirects_keep_origin_and_query(self):
        query = "?utm_source=site-check&utm_medium=test"
        for route in ("/download", "/en", "/en/download"):
            with self.subTest(route=route):
                source = route + query
                destination = route + "/" + query
                with self.assertRaises(HTTPError) as result:
                    with self.fetch(source, follow_redirects=False):
                        pass
                with result.exception as redirect:
                    self.assertEqual(redirect.code, 301)
                    self.assertEqual(urljoin(BASE_URL + source, redirect.headers["Location"]), BASE_URL + destination)
                with self.fetch(destination, follow_redirects=False) as response:
                    self.assertEqual(response.status, 200)

    def test_assets_are_served_with_their_content_types(self):
        for path, mime in (
            ("/assets/site.css", "text/css"),
            ("/assets/site.js", "application/javascript"),
            ("/assets/installer-download.js", "application/javascript"),
            ("/assets/favicon.svg", "image/svg+xml"),
        ):
            with self.subTest(path=path), self.fetch(path) as response:
                self.assertEqual(response.headers.get_content_type(), mime)
                self.assertEqual(response.read(), (SITE / path.lstrip("/")).read_bytes())

    @unittest.skipUnless(REVISION, "Set SAYKUKU_SITE_REVISION to verify the deployed commit")
    def test_deployed_commit_matches_the_workflow(self):
        with self.fetch("/revision.txt") as response:
            self.assertEqual(response.read().decode().strip(), REVISION)
            self.assertIn("no-store", response.headers.get("Cache-Control", ""))

    def test_unknown_page_is_not_a_successful_homepage(self):
        with self.assertRaises(HTTPError) as failure:
            self.fetch("/this-page-does-not-exist")
        self.assertEqual(failure.exception.code, 404)
        failure.exception.close()


if __name__ == "__main__":
    unittest.main()
