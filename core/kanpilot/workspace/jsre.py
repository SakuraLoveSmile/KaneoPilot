"""JavaScript regular expressions, evaluated with Python ``re`` (protocol §5.35.1).

The flow-board rules are written as JavaScript regex literals. ``translate``
rewrites one so Python matches exactly what V8 matches (non-unicode mode):

* compiled with ``re.ASCII``, so ``\\d \\w \\b`` and case folding are ASCII-only,
  as in JavaScript;
* ``\\s`` / ``\\S`` become the ECMAScript white space set (it includes U+FEFF and
  U+00A0; Python's ASCII ``\\s`` does not);
* ``.`` stops at all four JavaScript line terminators, not just ``\\n``;
* ``$`` without the m flag is the end of input only (Python's ``$`` also matches
  before a trailing newline); with the m flag ``^`` and ``$`` see ``\\r``,
  U+2028 and U+2029 as line ends too;
* a literal ``[`` inside a class is escaped (Python warns about nested sets).

Only the syntax flow-board uses is supported; anything else raises ``ValueError``
so a new pattern cannot be mistranslated silently.
"""

from __future__ import annotations

import functools
import re
from typing import Callable, Iterator, List, Optional, Union

_WS = r"\t\n\x0b\x0c\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"
_LT = r"\n\r\u2028\u2029"
_PASS_ESCAPES = set("dDwWbBnrtvf")


def translate(src: str, flags: str = "") -> str:
    multiline = "m" in flags
    out: List[str] = []
    i = 0
    n = len(src)
    in_class = False
    class_start = False
    while i < n:
        c = src[i]
        if c == "\\":
            if i + 1 >= n:
                raise ValueError(f"trailing backslash in /{src}/")
            d = src[i + 1]
            i += 2
            if d == "s":
                out.append(_WS if in_class else f"[{_WS}]")
            elif d == "S":
                if in_class:
                    raise ValueError(f"\\S inside a class in /{src}/")
                out.append(f"[^{_WS}]")
            elif d == "b" and in_class:
                out.append(r"\x08")
            elif d in "DWB" and in_class:
                raise ValueError(f"\\{d} inside a class in /{src}/")
            elif d in _PASS_ESCAPES:
                out.append("\\" + d)
            elif d == "0" and not (i < n and src[i].isdigit()):
                out.append(r"\x00")
            elif d in "123456789":
                out.append("\\" + d)
            elif d == "x":
                out.append("\\x" + src[i:i + 2])
                i += 2
            elif d == "u":
                out.append("\\u" + src[i:i + 4])
                i += 4
            elif d.isascii() and d.isalnum():
                raise ValueError(f"unsupported escape \\{d} in /{src}/")
            else:
                out.append(re.escape(d))
            class_start = False
            continue
        if in_class:
            if c == "]" and not class_start:
                in_class = False
                out.append("]")
            elif c == "]" and class_start:
                raise ValueError(f"empty class in /{src}/")
            elif c in "[&~|":
                out.append("\\" + c)
            else:
                out.append(c)
            class_start = False
            i += 1
            continue
        if c == "[":
            in_class = True
            out.append("[")
            i += 1
            if i < n and src[i] == "^":
                out.append("^")
                i += 1
            class_start = True
            continue
        if c == ".":
            out.append(f"[^{_LT}]")
        elif c == "^":
            out.append(f"(?<![^{_LT}])" if multiline else "^")
        elif c == "$":
            out.append(f"(?![^{_LT}])" if multiline else r"\Z")
        elif c == "(" and src.startswith("(?<", i) and not src.startswith(("(?<=", "(?<!"), i):
            raise ValueError(f"named group in /{src}/")
        else:
            out.append(c)
        i += 1
    if in_class:
        raise ValueError(f"unterminated class in /{src}/")
    return "".join(out)


@functools.lru_cache(maxsize=1024)
def rx(src: str, flags: str = "") -> "re.Pattern[str]":
    for flag in flags:
        if flag not in "gim":
            raise ValueError(f"unsupported flag {flag}")
    return re.compile(translate(src, flags), re.ASCII | (re.IGNORECASE if "i" in flags else 0))


def test(src: str, text: str, flags: str = "") -> bool:
    """``/src/flags.test(text)``."""
    return rx(src, flags).search(text) is not None


def search(src: str, text: str, flags: str = "") -> Optional["re.Match[str]"]:
    """``text.match(/src/)`` without the g flag: the first match or None."""
    return rx(src, flags).search(text)


def finditer(src: str, text: str, flags: str = "") -> Iterator["re.Match[str]"]:
    """``text.matchAll(/src/g)``."""
    return rx(src, flags).finditer(text)


def split(src: str, text: str, flags: str = "") -> List[str]:
    """``text.split(/src/)`` for patterns without capture groups."""
    return rx(src, flags).split(text)


Repl = Union[str, Callable[["re.Match[str]"], str]]


def replace(src: str, text: str, repl: Repl, flags: str = "") -> str:
    """``text.replace(/src/flags, repl)``: first match only unless the g flag is set.

    ``repl`` is literal text (no ``$`` patterns) or a function of the match.
    """
    func = repl if callable(repl) else (lambda _m, r=repl: r)
    return rx(src, flags).sub(func, text, count=0 if "g" in flags else 1)


def escape_js(text: str) -> str:
    """``text.replace(/[.*+?^${}()|[\\]\\\\]/g, "\\\\$&")``: escape for a dynamic RegExp."""
    return re.sub(r"[.*+?^${}()|\[\]\\]", lambda m: "\\" + m.group(0), text)
