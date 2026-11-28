#!/usr/bin/env python3
"""Checks the app's .strings files against the string literals in Sources/UseMacApp.

The app is localized with classic .strings files whose keys are the English text
(Assets/Localization/<language>.lproj/Localizable.strings). SwiftUI looks a literal up by itself when it is a
LocalizedStringKey (Text("..."), Button("..."), .help("..."), ...); other text is wrapped in
String(localized: "...") where it is created. This script finds those literals, forms each one's key the way
Swift does (an interpolation becomes a format specifier such as %@ or %lld) and reports:

  * keys in a .strings file that match no literal (stale or mistyped keys: they would never be used), and
  * literals that have no key in a translation (the English text would show).

Usage:
  scripts/check-localization.py            report problems; exit status 1 if there are any
  scripts/check-localization.py --survey   also list other string literals that look like prose but are not
                                           localized, to review by hand (this list is never an error)

The script cannot see Swift types, so it accepts any of the usual specifiers (%@, %lld, %lf, ...) for an
interpolation. Pick the right one by hand: %@ for a String or any other object, %lld for an Int, %lf for a
Double. A translation must keep the same specifiers in the same order (LocalizationTests checks that).
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = os.path.join(ROOT, "Sources", "UseMacApp")
LOCALIZATION = os.path.join(ROOT, "Assets", "Localization")
# The translation every key is checked against. en.lproj holds only the keys whose English text differs.
TRANSLATIONS = ["pt-BR"]

# Text that UseMacEngine creates and the app shows through `localizedEngineText(_:)`. The engine keeps it in
# English for agents; the app looks the same text up in the .strings files.
ENGINE_TEXT_FILES = [os.path.join(ROOT, "Sources", "UseMacEngine", "ExecutionModeChoices.swift")]

# SwiftUI calls whose first unlabeled string literal is a LocalizedStringKey.
KEY_CALLS = {
    "Text", "Button", "Toggle", "Label", "Picker", "Section", "Menu", "TextField", "SecureField", "Link",
    "LabeledContent", "DisclosureGroup", "Stepper", "GroupBox", "ProgressView", "ContentUnavailableView",
    "help", "navigationTitle", "accessibilityLabel", "accessibilityHint", "accessibilityValue", "alert",
    "confirmationDialog", "LocalizedStringKey", "ControlGroup",
}
# Calls whose labeled argument is localized: (callee, label).
KEY_LABELED_CALLS = {("String", "localized")}

# Literals in a localizing context that are deliberately not translated: product names, symbols and
# keyboard shortcuts. Text without letters (numbers, "·", "%@") is skipped automatically.
NOT_TRANSLATED = {
    "UseMac", "MCP", "Chrome", "CLI", "Claude Code", "Claude Desktop", "Codex", "Cursor", "Antigravity",
    "⌥Space", "⇧⌘⎋", "UseMac Browser Bridge",
    "v%@", "v%@ (%@)",  # version numbers
    "JSON Lines (.jsonl)…", "CSV (.csv)…",  # file formats
    "Skills",  # the glossary keeps "skill"
    "https://example.com/*",  # a placeholder URL pattern
}

SPECIFIER = r"(?:%@|%lld|%ld|%d|%lf|%f|%llu|%lu|%u)"


class Literal:
    def __init__(self, path, line, segments, nested):
        self.path = path
        self.line = line
        # segments: list of ("text", str) or ("expr", str)
        self.segments = segments
        self.nested = nested  # inside another literal's interpolation
        self.context = None  # (callee, label, neighbours)
        self.only_literals = False  # the argument is this literal, or a ternary of literals

    @property
    def has_interpolation(self):
        return any(kind == "expr" for kind, _ in self.segments)

    def display(self):
        out = ""
        for kind, value in self.segments:
            out += value if kind == "text" else "\\(" + value + ")"
        return out

    def key_pattern(self):
        """A regex that matches the key (or keys) Swift could form from this literal."""
        if not self.has_interpolation:
            return re.compile(re.escape(self.segments[0][1] if self.segments else "") + r"\Z")
        out = ""
        for kind, value in self.segments:
            if kind == "text":
                out += re.escape(value.replace("%", "%%"))
            else:
                match = re.search(r'specifier:\s*"([^"]*)"', value)
                out += re.escape(match.group(1)) if match else SPECIFIER
        return re.compile(out + r"\Z")

    def sample_key(self):
        out = ""
        for kind, value in self.segments:
            if kind == "text":
                out += value.replace("%", "%%") if self.has_interpolation else value
            else:
                out += "%@"
        return out

    def text(self):
        return "".join(value for kind, value in self.segments if kind == "text")


ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "0": "\0", "\\": "\\", '"': '"', "'": "'"}


class Lexer:
    """A small Swift lexer: string literals (with interpolations), identifiers and punctuation."""

    def __init__(self, path, source):
        self.path = path
        self.src = source
        self.tokens = []  # (kind, value, literal-or-None)
        self.literals = []

    def line_at(self, index):
        return self.src.count("\n", 0, index) + 1

    def run(self):
        self.lex(0, len(self.src), nested=False)
        return self

    def lex(self, start, end, nested):
        src = self.src
        i = start
        while i < end:
            c = src[i]
            if src.startswith("//", i):
                j = src.find("\n", i)
                i = end if j == -1 else j
            elif src.startswith("/*", i):
                j = src.find("*/", i + 2)
                i = end if j == -1 else j + 2
            elif c == '"' or (c == "#" and re.match(r'#+"', src[i:])):
                i = self.string(i, nested)
            elif c.isalpha() or c == "_":
                j = i
                while j < end and (src[j].isalnum() or src[j] == "_"):
                    j += 1
                self.tokens.append(("ident", src[i:j], None))
                i = j
            elif c.isspace():
                i += 1
            else:
                two = src[i:i + 2]
                if two in ("==", "!=", "??", "->", "&&", "||", "<=", ">="):
                    self.tokens.append(("punct", two, None))
                    i += 2
                else:
                    self.tokens.append(("punct", c, None))
                    i += 1
        return i

    def string(self, i, nested):
        src = self.src
        hashes = 0
        while src[i] == "#":
            hashes += 1
            i += 1
        start_line = self.line_at(i)
        multiline = src.startswith('"""', i)
        quote = '"""' if multiline else '"'
        i += len(quote)
        closing = quote + "#" * hashes
        escape = "\\" + "#" * hashes
        segments = []
        text = ""
        nested_tokens = []
        while i < len(src):
            if src.startswith(closing, i):
                i += len(closing)
                break
            if src.startswith(escape, i):
                k = i + len(escape)
                nxt = src[k]
                if nxt == "(":
                    # interpolation: find the matching parenthesis, skipping nested strings
                    j = self.matching_paren(k)
                    if text:
                        segments.append(("text", text))
                        text = ""
                    expr = src[k + 1:j]
                    segments.append(("expr", expr.strip()))
                    saved = self.tokens
                    self.tokens = nested_tokens
                    self.lex(k + 1, j, nested=True)
                    self.tokens = saved
                    i = j + 1
                    continue
                if nxt == "u" and src[k + 1] == "{":
                    j = src.index("}", k)
                    text += chr(int(src[k + 2:j], 16))
                    i = j + 1
                    continue
                if nxt == "\n" and multiline:
                    j = k + 1
                    i = j
                    continue
                text += ESCAPES.get(nxt, nxt)
                i = k + 1
                continue
            text += src[i]
            i += 1
        if text or not segments:
            segments.append(("text", text))
        if multiline:
            segments = dedent_multiline(segments)
        literal = Literal(self.path, start_line, segments, nested)
        self.literals.append(literal)
        self.tokens.append(("string", None, literal))
        return i

    def matching_paren(self, k):
        src = self.src
        depth = 0
        i = k
        while i < len(src):
            c = src[i]
            if c == '"':
                # skip a nested string literal
                j = i + 1
                while j < len(src) and src[j] != '"':
                    if src[j] == "\\":
                        if src[j + 1] == "(":
                            j = self.matching_paren(j + 1) + 1
                            continue
                        j += 2
                        continue
                    j += 1
                i = j + 1
                continue
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0:
                    return i
            i += 1
        raise ValueError(f"{self.path}: unbalanced interpolation at line {self.line_at(k)}")


def dedent_multiline(segments):
    """Applies Swift's multi-line literal rules: drop the first and last line, strip the closing indent."""
    joined = "".join(v if k == "text" else "\0" for k, v in segments)
    lines = joined.split("\n")
    indent = re.match(r"[ \t]*", lines[-1]).group(0)
    body = [line[len(indent):] if line.startswith(indent) else line for line in lines[1:-1]]
    flat = "\n".join(body)
    exprs = [v for k, v in segments if k == "expr"]
    out = []
    for n, part in enumerate(flat.split("\0")):
        if part:
            out.append(("text", part))
        if n < len(exprs):
            out.append(("expr", exprs[n]))
    return out or [("text", "")]


def annotate(tokens):
    """Sets each string token's context: the enclosing call, the argument label and its neighbours."""
    for index, (kind, _, literal) in enumerate(tokens):
        if kind != "string":
            continue
        before = tokens[index - 1][1] if index > 0 else None
        after = tokens[index + 1][1] if index + 1 < len(tokens) else None
        # walk back to the start of this argument and to the enclosing open parenthesis
        depth = 0
        label = None
        callee = None
        j = index - 1
        arg_start = None
        while j >= 0:
            k, v, _ = tokens[j]
            if k == "punct" and v in ")]}":
                depth += 1
            elif k == "punct" and v in "([{":
                if depth == 0:
                    grouping = v == "(" and (j == 0 or (tokens[j - 1][0] == "punct" and tokens[j - 1][1] not in ")]>"))
                    if grouping:
                        # parentheses around an expression, as in `a ? (b ? "x" : "y") : "z"`: look further out
                        arg_start = None
                        j -= 1
                        continue
                    if arg_start is None:
                        arg_start = j + 1
                    if v == "(" and j > 0 and tokens[j - 1][0] == "ident":
                        callee = tokens[j - 1][1]
                    break
                depth -= 1
            elif k == "punct" and v == "," and depth == 0 and arg_start is None:
                arg_start = j + 1
            j -= 1
        value_start = arg_start
        if arg_start is not None and arg_start + 1 < len(tokens):
            if tokens[arg_start][0] == "ident" and tokens[arg_start + 1][1] == ":" and arg_start + 1 < index:
                label = tokens[arg_start][1]
                value_start = arg_start + 2
        # the argument's value: from its start to the next "," or closing bracket at the same depth
        value = []
        if value_start is not None:
            depth = 0
            j = value_start
            while j < len(tokens):
                k, v, _ = tokens[j]
                if k == "punct" and v in "([{":
                    value.append((tokens[j], depth))
                    depth += 1
                elif k == "punct" and v in ")]}":
                    if depth == 0:
                        break
                    depth -= 1
                    value.append((tokens[j], depth))
                elif k == "punct" and v == "," and depth == 0:
                    break
                else:
                    value.append((tokens[j], depth))
                j += 1
        literal.context = (callee, label, before, after)
        literal.only_literals = only_literal_results(value)


def only_literal_results(value):
    """True when an argument's value is a string literal, or a ternary whose results are all string literals.

    Anything else (a variable, `??`, `+`, a call) makes Swift type the literal as String, which is not looked up.
    """
    return is_literal_expression([token for token, _ in value])


def is_ternary_mark(tokens, n):
    """A `?` that starts a ternary's results, not optional chaining (`a?.b`) or an optional pattern."""
    kind, v, _ = tokens[n]
    return kind == "punct" and v == "?" and n > 0 and not (n + 1 < len(tokens) and tokens[n + 1][1] in (".", "?", ")"))


def is_literal_expression(tokens):
    # drop parentheses around the whole expression
    while len(tokens) >= 2 and tokens[0][1] == "(" and tokens[-1][1] == ")":
        depth = 0
        wraps = True
        for n, (kind, v, _) in enumerate(tokens):
            if kind == "punct" and v in "([{":
                depth += 1
            elif kind == "punct" and v in ")]}":
                depth -= 1
                if depth == 0 and n < len(tokens) - 1:
                    wraps = False
                    break
        if not wraps:
            break
        tokens = tokens[1:-1]
    if len(tokens) == 1:
        return tokens[0][0] == "string"
    depth = 0
    for n, (kind, v, _) in enumerate(tokens):
        if kind == "punct" and v in "([{":
            depth += 1
        elif kind == "punct" and v in ")]}":
            depth -= 1
        elif depth == 0 and is_ternary_mark(tokens, n):
            # find the ":" that ends the true branch, skipping nested ternaries inside it
            pending = 0
            inner = 0
            for m in range(n + 1, len(tokens)):
                kind2, v2, _ = tokens[m]
                if kind2 == "punct" and v2 in "([{":
                    inner += 1
                elif kind2 == "punct" and v2 in ")]}":
                    inner -= 1
                elif inner == 0 and is_ternary_mark(tokens, m):
                    pending += 1
                elif inner == 0 and kind2 == "punct" and v2 == ":":
                    if pending == 0:
                        return is_literal_expression(tokens[n + 1:m]) and is_literal_expression(tokens[m + 1:])
                    pending -= 1
            return False
    return False


def is_localized(literal):
    if literal.nested or literal.context is None:
        return False
    callee, label, before, after = literal.context
    if before in ("==", "!=") or after in ("==", "!="):
        return False
    if (callee, label) in KEY_LABELED_CALLS:
        return True
    return callee in KEY_CALLS and label is None and literal.only_literals


def needs_translation(literal):
    text = literal.text().strip()
    if not re.search(r"[A-Za-z]", text):
        return False
    return literal.sample_key() not in NOT_TRANSLATED


def looks_like_prose(literal):
    text = literal.text().strip()
    if len(text) < 2 or not re.search(r"[A-Za-z]{2}", text):
        return False
    if re.fullmatch(r"[\w.\-/:]+", text):
        # identifiers, symbol names, keys and paths, but not words such as "Done" or "Read-only"
        if re.search(r"[._/:]|[a-z][A-Z]", text) or text.islower() or text.isupper():
            return False
    return True


def parse_strings(path):
    """Parses a .strings file. Returns a list of (key, value, line)."""
    with open(path, encoding="utf-8") as handle:
        src = handle.read()
    entries = []
    i = 0
    tokens = []
    while i < len(src):
        c = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            i = len(src) if j == -1 else j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            if j == -1:
                raise ValueError(f"{path}: unterminated comment")
            i = j + 2
        elif c.isspace():
            i += 1
        elif c == '"':
            line = src.count("\n", 0, i) + 1
            j = i + 1
            value = ""
            while True:
                if j >= len(src):
                    raise ValueError(f"{path}:{line}: unterminated string")
                ch = src[j]
                if ch == '"':
                    break
                if ch == "\\":
                    nxt = src[j + 1]
                    if nxt in "Uu":
                        value += chr(int(src[j + 2:j + 6], 16))
                        j += 6
                        continue
                    value += ESCAPES.get(nxt, nxt)
                    j += 2
                    continue
                value += ch
                j += 1
            tokens.append(("string", value, line))
            i = j + 1
        elif c in "=;":
            tokens.append((c, c, src.count("\n", 0, i) + 1))
            i += 1
        else:
            raise ValueError(f"{path}:{src.count(chr(10), 0, i) + 1}: unexpected character {c!r}")
    n = 0
    while n < len(tokens):
        part = tokens[n:n + 4]
        if [t[0] for t in part] != ["string", "=", "string", ";"]:
            raise ValueError(f"{path}:{tokens[n][2]}: expected \"key\" = \"value\";")
        entries.append((part[0][1], part[2][1], part[0][2]))
        n += 4
    return entries


def collect_literals():
    literals = []
    for name in sorted(os.listdir(SOURCES)):
        if not name.endswith(".swift"):
            continue
        path = os.path.join(SOURCES, name)
        with open(path, encoding="utf-8") as handle:
            lexer = Lexer(os.path.relpath(path, ROOT), handle.read()).run()
        annotate(lexer.tokens)
        literals.extend(lexer.literals)
    return literals


def collect_engine_text():
    """`return "..."` literals in ENGINE_TEXT_FILES, which the app shows through localizedEngineText."""
    out = []
    for path in ENGINE_TEXT_FILES:
        with open(path, encoding="utf-8") as handle:
            lexer = Lexer(os.path.relpath(path, ROOT), handle.read()).run()
        for index, (kind, _, literal) in enumerate(lexer.tokens):
            if kind == "string" and index > 0 and lexer.tokens[index - 1][1] == "return":
                literal.context = ("return", None, "return", None)
                out.append(literal)
    return out


def main():
    survey = "--survey" in sys.argv[1:]
    literals = collect_literals()
    localized = [lit for lit in literals if is_localized(lit)] + collect_engine_text()
    wanted = [lit for lit in localized if needs_translation(lit)]
    problems = 0

    files = {}
    for language in ["en"] + TRANSLATIONS:
        path = os.path.join(LOCALIZATION, f"{language}.lproj", "Localizable.strings")
        if not os.path.exists(path):
            print(f"Missing {os.path.relpath(path, ROOT)}")
            problems += 1
            continue
        try:
            files[language] = parse_strings(path)
        except ValueError as error:
            print(f"Can't parse: {error}")
            problems += 1

    for language, entries in files.items():
        seen = set()
        for key, value, line in entries:
            where = f"{language}.lproj/Localizable.strings:{line}"
            if key in seen:
                print(f"{where}: duplicate key \"{key}\"")
                problems += 1
            seen.add(key)
            if not any(lit.key_pattern().match(key) for lit in localized):
                print(f"{where}: no literal in Sources/UseMacApp matches the key \"{key}\"")
                problems += 1

    for language in TRANSLATIONS:
        if language not in files:
            continue
        keys = [key for key, _, _ in files[language]]
        reported = set()
        for lit in wanted:
            pattern = lit.key_pattern()
            if any(pattern.match(key) for key in keys):
                continue
            if lit.sample_key() in reported:
                continue
            reported.add(lit.sample_key())
            print(f"{lit.path}:{lit.line}: no {language} key for \"{lit.display()}\"")
            problems += 1

    if survey:
        print("\nOther literals that look like prose (review by hand; they are not looked up):")
        for lit in literals:
            if lit in localized or not looks_like_prose(lit):
                continue
            callee, label, _, _ = lit.context or (None, None, None, None)
            where = f"{callee or '-'}({label + ': ' if label else ''}...)"
            print(f"{lit.path}:{lit.line}: {where} \"{lit.display()}\"")

    if problems:
        print(f"\n{problems} problem(s).")
        return 1
    print(f"OK: {len(set(l.sample_key() for l in wanted))} localizable texts, all keys match.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
