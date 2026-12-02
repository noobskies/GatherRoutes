"""Rough structural check for the addon's Lua (no Lua interpreter on this machine).
For each file: block depth (function/if/do/repeat vs end/until) must return to 0 and every
top-level `function` must start at depth 0; parentheses must balance per line.
Strings and comments are stripped first. Not a parser: it catches missing/extra `end`s
and unclosed calls, not typos.
Run from the addon folder: python -I tools/check_lua.py
"""
import glob, re, sys

STR = re.compile(r'"(?:\\.|[^"\\])*"' + "|" + r"'(?:\\.|[^'\\])*'")
bad = 0
for path in sorted(glob.glob("*.lua")):
    src = open(path, encoding="utf-8").read()
    src = re.sub(r"--\[(=*)\[.*?\]\1\]", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    depth, problems = 0, []
    for n, line in enumerate(src.split("\n"), 1):
        s = re.sub(r"--.*", "", STR.sub('""', line))
        w = re.findall(r"\b[A-Za-z_]\w*\b", s)
        if re.match(r"^(local )?function\b", line) and depth != 0:
            problems.append(f"line {n}: top-level function at depth {depth}")
        depth += sum(w.count(k) for k in ("function", "if", "do", "repeat")) - w.count("end") - w.count("until")
    if depth != 0:
        problems.append(f"final block depth {depth}")
    paren = 0
    for n, line in enumerate(src.split("\n"), 1):
        s = re.sub(r"--.*", "", STR.sub('""', line))
        paren += s.count("(") - s.count(")")
    if paren != 0:
        problems.append(f"parentheses off by {paren}")
    print(f"{path:18} {'OK' if not problems else '; '.join(problems)}")
    bad += bool(problems)
sys.exit(1 if bad else 0)
