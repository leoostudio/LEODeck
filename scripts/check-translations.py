"""Check the English table and direct, single-line studioText literals."""
import argparse
import json
from pathlib import Path
import re

SOURCES = Path(__file__).resolve().parents[1] / "Sources"
PLACEHOLDER = re.compile(r"\{[0-9]+\}")
CALL = re.compile(r'\bstudioText\(\s*"')
TOKEN = re.compile(r'\\.|["()]|[^"()\\]+')


def checked_table(pairs):
    table = {}
    for key, value in pairs:
        if key in table:
            raise SystemExit(f"Duplicate English translation key: {key!r}")
        if not isinstance(value, str) or not value.strip():
            raise SystemExit(f"Empty English translation: {key!r}")
        if sorted(PLACEHOLDER.findall(key)) != sorted(PLACEHOLDER.findall(value)):
            raise SystemExit(f"English placeholder mismatch: {key!r} -> {value!r}")
        table[key] = value
    return table


def literal_key(line, start):
    # Mirror StudioMessage interpolation. Skip quoted arguments inside expressions.
    depth = count = 0
    quoted = False
    parts = []
    for token in TOKEN.finditer(line, start):
        text = token.group()
        if depth:
            if text == '"':
                quoted = not quoted
            elif not quoted:
                depth += (text == "(") - (text == ")")
        elif text == r"\(":
            depth = 1
            count += 1
            parts.append(f"{{{count}}}")
        elif text == '"':
            return "".join(parts)
        else:
            parts.append({r"\n": "\n", r"\r": "\r", r"\t": "\t", r'\"': '"', r"\\": "\\"}.get(text, text))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--report-unused", action="store_true", help="List literal candidates for manual review")
    args = parser.parse_args()
    with (SOURCES / "Resources/StudioEnglish.json").open(encoding="utf-8") as file:
        table = json.load(file, object_pairs_hook=checked_table)

    missing = []
    sources = []
    for path in sorted(SOURCES.rglob("*.swift")):
        source = path.read_text(encoding="utf-8")
        if args.report_unused:
            sources.append(source)
        for number, line in enumerate(source.splitlines(), 1):
            if line.lstrip().startswith("//"):
                continue
            for call in CALL.finditer(line):
                key = literal_key(line, call.end())
                if key and key not in table and re.search(r"[\u3400-\u9fff]", key):
                    missing.append(f"{path}:{number}: missing English translation for {key!r}")
    if missing:
        raise SystemExit("\n".join(missing))
    if args.report_unused:
        source = "\n".join(sources)
        for key in table:
            if "{" not in key and key not in source:
                print(f"Review possibly unused key: {key!r}")


if __name__ == "__main__":
    main()
