"""Verify the homepage links within the combined Pages build."""

import sys
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit


class Homepage(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = set()
        self.urls = []

    def handle_starttag(self, tag, attrs):
        for name, value in attrs:
            if name == "id":
                self.ids.add(value)
            if name in ("href", "src") and value:
                self.urls.append(value)


def main():
    book = Path(sys.argv[1]).resolve()
    homepage = Homepage()
    homepage.feed((book / "index.html").read_text(encoding="utf-8"))

    for required in ("first-notebook.html", "introduction.html", "install.html", "package-api.html", "reference.html", "llms.txt"):
        if required not in homepage.urls:
            raise SystemExit(f"Homepage is missing a link to {required}")

    for url in homepage.urls:
        target = urlsplit(url)
        if target.scheme or target.netloc:
            continue
        path = unquote(target.path)
        if path.startswith("/"):
            raise SystemExit(f"Use a relative homepage link for project Pages: {url}")
        if path:
            file = (book / path).resolve()
            if not file.is_relative_to(book) or not file.is_file():
                raise SystemExit(f"Broken homepage link: {url}")
        elif target.fragment and unquote(target.fragment) not in homepage.ids:
            raise SystemExit(f"Unknown homepage anchor: {url}")

    print("Homepage, tutorial, and language reference links passed.")


if __name__ == "__main__":
    main()
