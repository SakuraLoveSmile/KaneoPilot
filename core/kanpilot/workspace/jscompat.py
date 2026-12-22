"""JavaScript semantics the ported flow-board rules rely on (protocol §5.35.1).

The manual-track collector is a line-by-line port of flow-board's ``rules.mjs``
and ``collect.mjs``. Where Python and JavaScript disagree, these helpers do what
Node does, so the parity tool can demand a zero diff:

* ``readdir`` order: libuv sorts directory entries with ``strcmp`` (bytes).
* ``stat().mtimeMs``: ``sec * 1000 + nsec / 1e6`` in double arithmetic.
* ``null`` counts as 0 in arithmetic and ordering, ``undefined`` as NaN; a sort
  comparator that returns NaN counts as 0.
* ``String.prototype.trim`` strips the ECMAScript white space set (BOM too);
  ``.length`` and ``.slice`` count UTF-16 code units.
* ``Date.parse``: date-only strings are UTC, date-times without an offset are
  local time, and the result is whole milliseconds.
* ``path.join`` / ``basename`` / ``dirname`` / ``relative`` / ``resolve``: Node's
  posix implementation, which keeps trailing slashes and never treats ``//`` as
  special.
"""

from __future__ import annotations

import datetime as _dt
import functools
import json
import math
import os
import re
from typing import Any, Callable, Iterable, List, Optional


class _Undefined:
    """JavaScript ``undefined`` where it must stay distinct from ``null`` (None)."""

    _instance = None

    def __new__(cls):
        if cls._instance is None:
            cls._instance = super().__new__(cls)
        return cls._instance

    def __bool__(self) -> bool:
        return False

    def __repr__(self) -> str:
        return "undefined"


UNDEF = _Undefined()

_JS_SPACE = ("\t\n\x0b\x0c\r \u00a0\u1680\u2028\u2029\u202f\u205f\u3000\ufeff"
             + "".join(chr(c) for c in range(0x2000, 0x200B)))


# ---------- values ----------

def truthy(value: Any) -> bool:
    """JavaScript ``Boolean(value)``: [] and {} are truthy, NaN is not."""
    if value is None or value is UNDEF or value is False:
        return False
    if value is True:
        return True
    if isinstance(value, float):
        return not (math.isnan(value) or value == 0)
    if isinstance(value, int):
        return value != 0
    if isinstance(value, str):
        return value != ""
    return True


def nullish(*values: Any) -> Any:
    """``a ?? b ?? c``: the first value that is neither null nor undefined."""
    for value in values[:-1]:
        if value is not None and value is not UNDEF:
            return value
    return values[-1]


def js_or(*values: Any) -> Any:
    """``a || b || c``: the first truthy value, else the last one."""
    for value in values[:-1]:
        if truthy(value):
            return value
    return values[-1]


def num(value: Any) -> float:
    """ToNumber for arithmetic and ordering: null → 0, undefined → NaN, booleans → 0/1."""
    if value is None or value is False:
        return 0
    if value is UNDEF:
        return math.nan
    if value is True:
        return 1
    return value


def sub(a: Any, b: Any) -> float:
    """``a - b`` with JavaScript coercion."""
    return num(a) - num(b)


def gt(a: Any, b: Any) -> bool:
    """``a > b`` for numbers, null and undefined (NaN compares false)."""
    return num(a) > num(b)


def ge(a: Any, b: Any) -> bool:
    return num(a) >= num(b)


def lt(a: Any, b: Any) -> bool:
    return num(a) < num(b)


def le(a: Any, b: Any) -> bool:
    return num(a) <= num(b)


def to_number(value: Any) -> float:
    """``Number(value)`` for any JSON-shaped value."""
    if isinstance(value, str):
        return number(value)
    if isinstance(value, dict):
        return math.nan
    if isinstance(value, list):
        return number(js_str(value))
    return num(value)


def latest(values: Iterable[Any]) -> Optional[float]:
    """flow-board's ``latest``: ``Math.max(0, ...xs.filter(Boolean)) || null``.

    Any kept value that is not a number makes ``Math.max`` NaN, and ``NaN || null`` is null.
    """
    best: Any = 0
    for value in values:
        if not truthy(value):
            continue
        n = to_number(value)
        if isinstance(n, float) and math.isnan(n):
            return None
        if n > best:
            best = n
    return best if truthy(best) else None


def js_max(values: List[Any]) -> float:
    """``Math.max(...values)``: null → 0, any NaN or undefined → NaN, empty → -Infinity."""
    best = -math.inf
    for value in values:
        n = num(value)
        if isinstance(n, float) and math.isnan(n):
            return math.nan
        if n > best:
            best = n
    return best


def js_index_of(values: List[Any], target: Any) -> int:
    """``Array.prototype.indexOf`` with strict equality (null !== 0, NaN never found)."""
    for index, value in enumerate(values):
        if value is None or value is UNDEF:
            continue
        if isinstance(value, bool) or isinstance(target, bool):
            if value is target:
                return index
            continue
        if value == target:
            return index
    return -1


def number(text: Any) -> float:
    """``Number(x)`` for what git prints: trimmed decimal; "" and null → 0; undefined and junk → NaN."""
    if text is UNDEF:
        return math.nan
    if text is None or text is False:
        return 0
    if text is True:
        return 1
    if isinstance(text, (int, float)):
        return text
    stripped = js_trim(str(text))
    if stripped == "":
        return 0
    if not re.fullmatch(r"[+-]?(?:[0-9]+\.?[0-9]*(?:[eE][+-]?[0-9]+)?|\.[0-9]+(?:[eE][+-]?[0-9]+)?|Infinity)", stripped):
        return math.nan
    value = float(stripped)
    if value.is_integer() and abs(value) < 2 ** 53:
        return int(value)
    return value


def or_zero(value: Any) -> Any:
    """``x || 0``."""
    return value if truthy(value) else 0


def or_null(value: Any) -> Any:
    """``x || null``."""
    return value if truthy(value) else None


def js_number_str(value: float) -> str:
    """How JavaScript prints a number in a template string."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if math.isnan(value):
        return "NaN"
    if math.isinf(value):
        return "Infinity" if value > 0 else "-Infinity"
    if value.is_integer() and abs(value) < 1e21:
        return str(int(value))
    text = repr(value)
    if "e" in text:
        mantissa, exp = text.split("e")
        exp_n = int(exp)
        return f"{mantissa}e{'+' if exp_n > 0 else '-'}{abs(exp_n)}"
    return text


def js_str(value: Any) -> str:
    """``String(value)`` / template-string interpolation."""
    if value is None:
        return "null"
    if value is UNDEF:
        return "undefined"
    if isinstance(value, str):
        return value
    if isinstance(value, (bool, int, float)):
        return js_number_str(value)
    if isinstance(value, list):
        return js_join(value, ",")
    if isinstance(value, dict):
        return "[object Object]"
    return str(value)


def js_join(values: Iterable[Any], sep: str = ",") -> str:
    """``Array.prototype.join``: null and undefined print as empty text."""
    return sep.join("" if v is None or v is UNDEF else js_str(v) for v in values)


# ---------- strings ----------

def js_trim(text: str) -> str:
    return text.strip(_JS_SPACE)


def js_len(text: str) -> int:
    """``string.length``: UTF-16 code units."""
    return len(text.encode("utf-16-le", "surrogatepass")) // 2


def js_slice(text: str, start: int, end: Optional[int] = None) -> str:
    """``string.slice(start, end)`` by UTF-16 code units (non-negative indices)."""
    data = text.encode("utf-16-le", "surrogatepass")
    stop = len(data) if end is None else 2 * end
    return data[2 * start:stop].decode("utf-16-le", "surrogatepass")


def utf16_key(text: str) -> bytes:
    """Sort key matching ``Array.prototype.sort()`` without a comparator (UTF-16 code units)."""
    return text.encode("utf-16-be", "surrogatepass")


def js_default_sort(items: Iterable[str]) -> List[str]:
    return sorted(items, key=utf16_key)


def locale_compare(a: str, b: str) -> int:
    """``a.localeCompare(b)`` for the plain ASCII words the board compares (who: decide / dispatch)."""
    if a == b:
        return 0
    return -1 if a.lower() < b.lower() or (a.lower() == b.lower() and a < b) else 1


def unique(items: Iterable[Any]) -> List[Any]:
    """``[...new Set(items)]``: first occurrence order."""
    seen = {}
    for item in items:
        if item not in seen:
            seen[item] = True
    return list(seen)


# ---------- sorting ----------

def js_sorted(items: Iterable[Any], compare: Callable[[Any, Any], Any]) -> List[Any]:
    """Stable sort with a JavaScript comparator; a NaN result counts as equal."""

    def cmp(a: Any, b: Any) -> int:
        result = compare(a, b)
        if result is None or result is UNDEF:
            return 0
        if isinstance(result, float) and math.isnan(result):
            return 0
        return -1 if result < 0 else (1 if result > 0 else 0)

    return sorted(items, key=functools.cmp_to_key(cmp))


# ---------- objects ----------

def get(obj: Any, key: str) -> Any:
    """``obj.key``: TypeError on null/undefined, undefined (None) for primitives and missing keys."""
    if obj is None or obj is UNDEF:
        raise TypeError(f"Cannot read properties of null (reading '{key}')")
    if isinstance(obj, dict):
        return obj.get(key)
    return None


def opt(obj: Any, key: str) -> Any:
    """``obj?.key``."""
    if obj is None or obj is UNDEF or not isinstance(obj, dict):
        return None
    return obj.get(key)


def json_parse(text: str) -> Any:
    """``JSON.parse``: rejects NaN/Infinity tokens that Python's json accepts."""

    def reject(token: str) -> Any:
        raise ValueError(f"Unexpected token {token}")

    return json.loads(text, parse_constant=reject)


# ---------- files ----------

def readdir(path: str) -> List[os.DirEntry]:
    """``fs.readdir(path, {withFileTypes: true})``: entries in libuv ``strcmp`` order; [] on error."""
    try:
        with os.scandir(path) as it:
            entries = list(it)
    except (OSError, ValueError, TypeError):
        return []
    return sorted(entries, key=lambda e: os.fsencode(e.name))


def list_names(path: Any) -> List[str]:
    """``fs.readdir(path)`` names, [] on error."""
    if not isinstance(path, str):
        return []
    return [e.name for e in readdir(path)]


def is_dir_entry(entry: os.DirEntry) -> bool:
    """``Dirent.isDirectory()``: a symlink is neither a directory nor a file."""
    try:
        return entry.is_dir(follow_symlinks=False)
    except OSError:
        return False


def is_file_entry(entry: os.DirEntry) -> bool:
    try:
        return entry.is_file(follow_symlinks=False)
    except OSError:
        return False


def mtime_ms_of(st: os.stat_result) -> float:
    sec, nsec = divmod(st.st_mtime_ns, 1_000_000_000)
    return sec * 1000 + nsec / 1e6


def mtime(path: Any) -> Optional[float]:
    """``stat(path).mtimeMs`` (follows symlinks); None when it fails."""
    if not isinstance(path, str):
        return None
    try:
        return mtime_ms_of(os.stat(path))
    except (OSError, ValueError):
        return None


def read_text(path: Any) -> Optional[str]:
    """``readFile(p, "utf8")``: invalid bytes become U+FFFD; None on any error."""
    if not isinstance(path, str):
        return None
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except (OSError, ValueError):
        return None
    return data.decode("utf-8", errors="replace")


def read_bytes(path: str) -> Optional[bytes]:
    try:
        with open(path, "rb") as fh:
            return fh.read()
    except (OSError, ValueError):
        return None


# ---------- dates ----------

_DATE_ONLY = re.compile(r"^([+-]\d{6}|\d{4})(?:-(\d{2})(?:-(\d{2}))?)?$", re.ASCII)
_DATE_TIME = re.compile(
    r"^([+-]\d{6}|\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?"
    r"(Z|z|[+-]\d{2}:?\d{2})?$", re.ASCII)
_EPOCH = _dt.datetime(1970, 1, 1, tzinfo=_dt.timezone.utc)


def date_parse(text: Any) -> float:
    """``Date.parse`` for the ISO forms the board meets; NaN when unparseable."""
    if not isinstance(text, str):
        return math.nan
    s = text.strip()
    try:
        m = _DATE_ONLY.match(s)
        if m:
            dt = _dt.datetime(int(m.group(1)), int(m.group(2) or 1), int(m.group(3) or 1), tzinfo=_dt.timezone.utc)
            return (dt - _EPOCH) // _dt.timedelta(milliseconds=1)
        m = _DATE_TIME.match(s)
        if not m:
            return math.nan
        year, month, day, hour, minute = (int(m.group(i)) for i in range(1, 6))
        second = int(m.group(6) or 0)
        frac = (m.group(7) or "")[:3].ljust(3, "0")
        if hour == 24 and minute == 0 and second == 0 and int(frac) == 0:
            base = _dt.datetime(year, month, day) + _dt.timedelta(days=1)
            year, month, day, hour = base.year, base.month, base.day, 0
        dt = _dt.datetime(year, month, day, hour, minute, second, int(frac) * 1000)
        zone = m.group(8)
        if zone in ("Z", "z"):
            dt = dt.replace(tzinfo=_dt.timezone.utc)
        elif zone:
            sign = -1 if zone[0] == "-" else 1
            digits = zone[1:].replace(":", "")
            offset = _dt.timedelta(hours=int(digits[:2]), minutes=int(digits[2:]))
            dt = dt.replace(tzinfo=_dt.timezone(sign * offset))
        else:
            dt = dt.astimezone()  # no offset: local time
        return (dt - _EPOCH) // _dt.timedelta(milliseconds=1)
    except (ValueError, OverflowError):
        return math.nan


def days_between(start: Any, end: float) -> Optional[int]:
    """flow-board's ``daysBetween``: whole local calendar days, None without a start."""
    if not truthy(start):
        return None

    def day(t: float) -> _dt.date:
        return _dt.datetime.fromtimestamp(math.trunc(t) / 1000).date()

    return max(0, (day(end) - day(start)).days)


def json_safe(value: Any) -> Any:
    """``JSON.stringify`` values: NaN/±Infinity → null, undefined dropped from objects."""
    if isinstance(value, float) and (math.isnan(value) or math.isinf(value)):
        return None
    if value is UNDEF:
        return None
    if isinstance(value, dict):
        return {k: json_safe(v) for k, v in value.items() if v is not UNDEF}
    if isinstance(value, (list, tuple)):
        return [json_safe(v) for v in value]
    return value


# ---------- node:path (posix) ----------

def _normalize_string(path: str, allow_above_root: bool) -> str:
    res = ""
    last_segment_length = 0
    last_slash = -1
    dots = 0
    code = ""
    for i in range(len(path) + 1):
        if i < len(path):
            code = path[i]
        elif code == "/":
            break
        else:
            code = "/"
        if code == "/":
            if last_slash == i - 1 or dots == 1:
                pass
            elif dots == 2:
                if len(res) < 2 or last_segment_length != 2 or res[-1] != "." or res[-2] != ".":
                    if len(res) > 2:
                        last_slash_index = res.rfind("/")
                        if last_slash_index == -1:
                            res = ""
                            last_segment_length = 0
                        else:
                            res = res[:last_slash_index]
                            last_segment_length = len(res) - 1 - res.rfind("/")
                        last_slash = i
                        dots = 0
                        continue
                    if len(res) != 0:
                        res = ""
                        last_segment_length = 0
                        last_slash = i
                        dots = 0
                        continue
                if allow_above_root:
                    res = res + "/.." if res else ".."
                    last_segment_length = 2
            else:
                if res:
                    res += "/" + path[last_slash + 1:i]
                else:
                    res = path[last_slash + 1:i]
                last_segment_length = i - last_slash - 1
            last_slash = i
            dots = 0
        elif code == "." and dots != -1:
            dots += 1
        else:
            dots = -1
    return res


def normalize(path: str) -> str:
    if not isinstance(path, str):
        raise TypeError('The "path" argument must be of type string')
    if path == "":
        return "."
    absolute = path.startswith("/")
    trailing = path.endswith("/")
    out = _normalize_string(path, not absolute)
    if out == "":
        if absolute:
            return "/"
        return "./" if trailing else "."
    if trailing:
        out += "/"
    return "/" + out if absolute else out


def join(*parts: str) -> str:
    joined = None
    for part in parts:
        if not isinstance(part, str):
            raise TypeError('The "path" argument must be of type string')
        if part:
            joined = part if joined is None else joined + "/" + part
    return "." if joined is None else normalize(joined)


def resolve(*parts: str) -> str:
    resolved = ""
    absolute = False
    for part in list(reversed(parts)) + [os.getcwd()]:
        if not isinstance(part, str):
            raise TypeError('The "path" argument must be of type string')
        if not part:
            continue
        resolved = part + "/" + resolved
        absolute = part.startswith("/")
        if absolute:
            break
    out = _normalize_string(resolved, not absolute)
    if absolute:
        return "/" + out
    return out or "."


def relative(from_path: str, to_path: str) -> str:
    if from_path == to_path:
        return ""
    from_path = resolve(from_path)
    to_path = resolve(to_path)
    if from_path == to_path:
        return ""
    from_start, from_end = 1, len(from_path)
    from_len = from_end - from_start
    to_start = 1
    to_len = len(to_path) - to_start
    length = from_len if from_len < to_len else to_len
    last_common_sep = -1
    i = 0
    while i < length:
        from_code = from_path[from_start + i]
        if from_code != to_path[to_start + i]:
            break
        if from_code == "/":
            last_common_sep = i
        i += 1
    if i == length:
        if to_len > length:
            if to_path[to_start + i] == "/":
                return to_path[to_start + i + 1:]
            if i == 0:
                return to_path[to_start + i:]
        elif from_len > length:
            if from_path[from_start + i] == "/":
                last_common_sep = i
            elif i == 0:
                last_common_sep = 0
    out = ""
    for j in range(from_start + last_common_sep + 1, from_end + 1):
        if j == from_end or from_path[j] == "/":
            out += ".." if not out else "/.."
    return out + to_path[to_start + last_common_sep:]


def basename(path: str, suffix: Optional[str] = None) -> str:
    if not isinstance(path, str):
        raise TypeError('The "path" argument must be of type string')
    stripped = path.rstrip("/")
    if stripped == "":
        return ""
    base = stripped[stripped.rfind("/") + 1:]
    if suffix and len(suffix) <= len(path):
        if suffix == path:
            return ""
        if base.endswith(suffix) and base != suffix:
            return base[:-len(suffix)]
    return base


def dirname(path: str) -> str:
    if not isinstance(path, str):
        raise TypeError('The "path" argument must be of type string')
    if path == "":
        return "."
    has_root = path.startswith("/")
    end = -1
    matched_slash = True
    for i in range(len(path) - 1, 0, -1):
        if path[i] == "/":
            if not matched_slash:
                end = i
                break
        else:
            matched_slash = False
    if end == -1:
        return "/" if has_root else "."
    if has_root and end == 1:
        return "//"
    return path[:end]
