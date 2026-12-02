#!/usr/bin/env python3
"""Fail when a staged plugin tree uses a text domain other than its slug.

WordPress.org counts each gettext call whose domain is not the plugin slug.
This checker is the gate for the submission zip: a tree left on the old
sokin-pay domain, or built from the v1.1.6 tag, cannot be packaged.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

PLUGIN_SLUG = "sokin-checkout"
DOMAIN_PATH = "/languages"

# Longest names first so esc_html__ is not also parsed as __.
TRANSLATION_FUNCTIONS = (
    "esc_html__",
    "esc_html_e",
    "esc_attr__",
    "esc_attr_e",
    "esc_html_x",
    "esc_attr_x",
    "_n_noop",
    "_nx_noop",
    "wp_set_script_translations",
    "load_plugin_textdomain",
    "load_textdomain",
    "__",
    "_e",
    "_x",
    "_ex",
    "_n",
    "_nx",
    "translate",
)

# Domain argument position among string literals in the call.
# None means the last string literal is the domain.
DOMAIN_STRING_INDEX = {
    "wp_set_script_translations": 1,
    "load_plugin_textdomain": 0,
    "load_textdomain": 0,
}

MIN_STRINGS = {
    "__": 2,
    "_e": 2,
    "esc_html__": 2,
    "esc_html_e": 2,
    "esc_attr__": 2,
    "esc_attr_e": 2,
    "_n_noop": 3,
    "translate": 2,
    "_x": 3,
    "_ex": 3,
    "esc_html_x": 3,
    "esc_attr_x": 3,
    "_nx_noop": 4,
    "_n": 3,
    "_nx": 4,
    "wp_set_script_translations": 2,
    "load_plugin_textdomain": 1,
    "load_textdomain": 1,
}

CALL_PATTERN = re.compile(
    r"(?<![\w$])(?P<fn>" + "|".join(TRANSLATION_FUNCTIONS) + r")\s*\("
)
HEADER_TEXT_DOMAIN = re.compile(r"^[ \t]*\*[ \t]*Text Domain:[ \t]*(\S+)[ \t]*$", re.M)
HEADER_DOMAIN_PATH = re.compile(r"^[ \t]*\*[ \t]*Domain Path:[ \t]*(\S+)[ \t]*$", re.M)
HEADER_TESTED_UP_TO = re.compile(r"^[ \t]*\*[ \t]*Tested up to\s*:", re.I | re.M)
POT_DOMAIN = re.compile(r'^"X-Domain:[ \t]*([^"\\]+)[ \t]*\\n"', re.M)
TRANSLATION_FILENAME = re.compile(
    r"^" + re.escape(PLUGIN_SLUG) + r"(?:-[A-Za-z0-9_]+)?\.(?:pot|po|mo)$"
)
SCAN_SUFFIXES = {".php", ".js", ".jsx", ".ts", ".tsx"}


def fail(messages: list[str]) -> None:
    for message in messages:
        print(message, file=sys.stderr)
    sys.exit(1)


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def extract_args(text: str, open_paren: int) -> tuple[str | None, int | None]:
    """Return the argument source for a call whose '(' is at open_paren."""
    depth = 0
    in_string: str | None = None
    escaped = False
    for index in range(open_paren, len(text)):
        char = text[index]
        if in_string:
            if escaped:
                escaped = False
                continue
            if char == "\\":
                escaped = True
                continue
            if char == in_string:
                in_string = None
            continue
        if char in ("'", '"'):
            in_string = char
            continue
        if char == "(":
            depth += 1
            continue
        if char == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren + 1 : index], index
    return None, None


def string_literals(args: str) -> list[str]:
    literals: list[str] = []
    in_string: str | None = None
    escaped = False
    current: list[str] = []
    for char in args:
        if in_string:
            if escaped:
                current.append(char)
                escaped = False
                continue
            if char == "\\":
                escaped = True
                continue
            if char == in_string:
                literals.append("".join(current))
                current = []
                in_string = None
                continue
            current.append(char)
            continue
        if char in ("'", '"'):
            in_string = char
    return literals


def line_number(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


def is_function_definition(text: str, name_start: int) -> bool:
    before = text[max(0, name_start - 40) : name_start]
    return re.search(r"\bfunction\s+$", before) is not None


def is_non_gettext_name(text: str, name_start: int) -> bool:
    """Skip method and static calls, but keep wp.i18n dotted calls."""
    if name_start <= 0:
        return False
    if text[name_start - 1] == "$":
        return True
    if text[max(0, name_start - 2) : name_start] in {"->", "::"}:
        return True
    if text[name_start - 1] == ".":
        return not text[max(0, name_start - 5) : name_start].endswith("i18n.")
    return False


def string_spans(text: str) -> list[tuple[int, int]]:
    spans: list[tuple[int, int]] = []
    in_string: str | None = None
    start = 0
    index = 0
    while index < len(text):
        char = text[index]
        if in_string:
            if char == "\\":
                index += 2
                continue
            if char == in_string:
                spans.append((start, index + 1))
                in_string = None
            index += 1
            continue
        if char in {"'", '"'}:
            in_string = char
            start = index
        index += 1
    return spans


def inside_span(spans: list[tuple[int, int]], position: int) -> bool:
    return any(start <= position < end for start, end in spans)


def check_calls(path: Path, text: str, errors: list[str]) -> int:
    matched = 0
    spans = string_spans(text)
    for match in CALL_PATTERN.finditer(text):
        name_start = match.start("fn")
        if inside_span(spans, name_start) or is_non_gettext_name(text, name_start):
            continue
        if is_function_definition(text, name_start):
            continue
        function_name = match.group("fn")
        args, _end = extract_args(text, match.end("fn"))
        location = f"{path}:{line_number(text, match.start('fn'))}"
        if args is None:
            errors.append(f"{location}: unclosed {function_name}() call")
            continue
        literals = string_literals(args)
        minimum = MIN_STRINGS[function_name]
        if len(literals) < minimum:
            errors.append(
                f"{location}: {function_name}() is missing a '{PLUGIN_SLUG}' text domain"
            )
            continue
        index = DOMAIN_STRING_INDEX.get(function_name)
        domain = literals[index] if index is not None else literals[-1]
        matched += 1
        if domain != PLUGIN_SLUG:
            errors.append(
                f"{location}: {function_name}() uses text domain '{domain}', expected '{PLUGIN_SLUG}'"
            )
    return matched


def check_headers(root: Path, errors: list[str]) -> None:
    main_file = root / f"{PLUGIN_SLUG}.php"
    if not main_file.is_file():
        errors.append(f"Missing main plugin file {PLUGIN_SLUG}.php")
        return
    header = read_text(main_file)
    header_comment = header.split("*/", 1)[0]
    if HEADER_TESTED_UP_TO.search(header_comment):
        errors.append(
            f"{main_file}: remove Tested up to from the PHP plugin header; keep it only in readme.txt"
        )
    text_domain = HEADER_TEXT_DOMAIN.search(header)
    domain_path = HEADER_DOMAIN_PATH.search(header)
    if text_domain is None:
        errors.append(f"{main_file}: missing Text Domain header")
    elif text_domain.group(1) != PLUGIN_SLUG:
        errors.append(
            f"{main_file}: Text Domain is '{text_domain.group(1)}', expected '{PLUGIN_SLUG}'"
        )
    if domain_path is None:
        errors.append(f"{main_file}: missing Domain Path header")
    elif domain_path.group(1) != DOMAIN_PATH:
        errors.append(
            f"{main_file}: Domain Path is '{domain_path.group(1)}', expected '{DOMAIN_PATH}'"
        )
    if not (root / DOMAIN_PATH.lstrip("/")).is_dir():
        errors.append(f"Domain Path {DOMAIN_PATH} does not exist in the plugin tree")

    for path in root.rglob("*.php"):
        if path == main_file:
            continue
        foreign = HEADER_TEXT_DOMAIN.search(read_text(path))
        if foreign and foreign.group(1) != PLUGIN_SLUG:
            errors.append(
                f"{path}: Text Domain is '{foreign.group(1)}', expected '{PLUGIN_SLUG}'"
            )


def check_translations(root: Path, errors: list[str]) -> None:
    languages = root / DOMAIN_PATH.lstrip("/")
    if not languages.is_dir():
        return
    for path in languages.iterdir():
        if not path.is_file():
            continue
        if path.suffix not in {".pot", ".po", ".mo"}:
            continue
        if not TRANSLATION_FILENAME.match(path.name):
            errors.append(
                f"{path}: translation file name must start with '{PLUGIN_SLUG}'"
            )
            continue
        if path.suffix == ".mo":
            continue
        contents = read_text(path)
        declared = POT_DOMAIN.search(contents)
        if declared and declared.group(1) != PLUGIN_SLUG:
            errors.append(
                f"{path}: X-Domain is '{declared.group(1)}', expected '{PLUGIN_SLUG}'"
            )


def check_json_textdomain(path: Path, errors: list[str]) -> None:
    try:
        data = json.loads(read_text(path))
    except json.JSONDecodeError:
        return
    if not isinstance(data, dict) or "textdomain" not in data:
        return
    domain = data["textdomain"]
    if domain != PLUGIN_SLUG:
        errors.append(f"{path}: textdomain is '{domain}', expected '{PLUGIN_SLUG}'")


def check_tree(root: Path) -> int:
    errors: list[str] = []
    if not root.is_dir():
        fail([f"Plugin directory does not exist: {root}"])

    check_headers(root, errors)
    check_translations(root, errors)

    calls = 0
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        if path.name in {"block.json", "package.json"} or (
            path.suffix == ".json" and "textdomain" in read_text(path)
        ):
            check_json_textdomain(path, errors)
        if path.suffix.lower() not in SCAN_SUFFIXES:
            continue
        calls += check_calls(path, read_text(path), errors)

    if errors:
        fail(errors)

    print(
        f"text-domain check: {calls} gettext call(s) use '{PLUGIN_SLUG}'; 0 other domain(s)"
    )
    return calls


def main() -> None:
    if len(sys.argv) != 2:
        fail(["Usage: check-text-domain.py <plugin-directory>"])
    check_tree(Path(sys.argv[1]).resolve())


if __name__ == "__main__":
    main()
