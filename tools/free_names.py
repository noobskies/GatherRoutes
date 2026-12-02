"""List identifiers each Lua file reads without declaring them (locals, params, loop vars).
What's left should be Lua/WoW globals or our own deliberate globals. A leftover like a
renamed/removed local ('arrive') shows up here, which check_lua.py can't catch.
Run from the addon folder: python -I tools/free_names.py
"""
import glob, re

KEYWORDS = set("and break do else elseif end false for function goto if in local nil not or repeat return then true until while self".split())
STR = re.compile(r'"(?:\\.|[^"\\])*"' + "|" + r"'(?:\\.|[^'\\])*'")

for path in sorted(glob.glob("*.lua")):
    src = open(path, encoding="utf-8").read()
    src = re.sub(r"--\[(=*)\[.*?\]\1\]", "", src, flags=re.S)
    lines = [re.sub(r"--.*", "", STR.sub('""', l)) for l in src.split("\n")]
    code = "\n".join(lines)
    declared = set()
    for m in re.finditer(r"\blocal\s+function\s+(\w+)", code):
        declared.add(m.group(1))
    for m in re.finditer(r"\blocal\s+([\w\s,]+?)(?:=|\n|$)", code):
        declared.update(n.strip() for n in m.group(1).split(",") if n.strip())
    for m in re.finditer(r"\bfunction\b[^(]*\(([^)]*)\)", code):
        declared.update(n.strip() for n in m.group(1).split(",") if n.strip() and n.strip() != "...")
    for m in re.finditer(r"\bfor\s+([\w\s,]+?)\s+(?:in|=)", code):
        declared.update(n.strip() for n in m.group(1).split(","))
    free = {}
    for n, line in enumerate(lines, 1):
        for m in re.finditer(r"(?<![\w.:])([A-Za-z_]\w*)", line):
            name = m.group(1)
            rest = line[m.end():]
            if name in KEYWORDS or name in declared:
                continue
            if re.match(r"\s*=[^=]", rest) and re.search(r"[{,]\s*$", line[:m.start()]):
                continue  # table constructor key: { name = ... }
            if re.match(r"\s*=[^=]", rest) and line[:m.start()].strip() == "":
                pass      # global assignment: still report (deliberate globals are expected)
            free.setdefault(name, n)
    print(f"== {path}: " + ", ".join(f"{k}" for k in sorted(free)))
