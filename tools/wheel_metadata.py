"""Read wheel metadata headers while checking the entire member."""

from __future__ import annotations

import io
import re
from email.message import Message
from email.parser import HeaderParser, Parser
from itertools import takewhile
from zipfile import ZipFile

# Match the envelope, header names, and continuations consumed by FeedParser.
_HEADER_LINE = re.compile(r"^(From |[!-9;-~]*:|[\t ])")
_READ_CHUNK = 64 * 1024


def read_metadata(archive: ZipFile, member: str) -> Message:
    """Keep the headers and validate the UTF-8 and ZIP CRC of the full member."""
    with (
        archive.open(member) as raw,
        io.TextIOWrapper(raw, encoding="utf-8", newline="") as text,
    ):
        try:
            headers = "".join(takewhile(_HEADER_LINE.match, text))
            while text.read(_READ_CHUNK):
                pass
        except UnicodeDecodeError:
            # Finish the ZIP integrity check before reporting a decoding error.
            while raw.read(_READ_CHUNK):
                pass
            raise

    metadata = HeaderParser().parsestr(headers)
    if metadata.get_content_maintype() in {"message", "multipart"}:
        # Preserve the email parser's handling of structured MIME bodies.
        return Parser().parsestr(archive.read(member).decode("utf-8"))
    return metadata
