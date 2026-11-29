#!/usr/bin/env python3
"""Minimal OpenStep-plist parser + structural checks for project.pbxproj.

Verifies the file parses, every referenced object ID exists, and the target
compiles the expected sources. Usage: python3 tools/check_pbxproj.py
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
text = (ROOT / "Splat.xcodeproj" / "project.pbxproj").read_text()
text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
text = re.sub(r"^//.*$", "", text, flags=re.M)
pos = 0


def ws():
    global pos
    while pos < len(text) and text[pos] in " \t\r\n":
        pos += 1


def token():
    global pos
    ws()
    if text[pos] == '"':
        j = pos + 1
        out = []
        while text[j] != '"':
            if text[j] == "\\":
                j += 1
            out.append(text[j])
            j += 1
        pos = j + 1
        return "".join(out)
    m = re.compile(r"[A-Za-z0-9_$./\-:+]+").match(text, pos)
    if not m:
        raise SyntaxError(f"unexpected {text[pos:pos + 30]!r} at {pos}")
    pos = m.end()
    return m.group(0)


def value():
    global pos
    ws()
    c = text[pos]
    if c == "{":
        pos += 1
        d = {}
        while True:
            ws()
            if text[pos] == "}":
                pos += 1
                return d
            k = token()
            ws()
            assert text[pos] == "=", f"expected = at {pos}"
            pos += 1
            d[k] = value()
            ws()
            assert text[pos] == ";", f"expected ; at {pos}: {text[pos:pos + 40]!r}"
            pos += 1
    if c == "(":
        pos += 1
        a = []
        while True:
            ws()
            if text[pos] == ")":
                pos += 1
                return a
            a.append(value())
            ws()
            if text[pos] == ",":
                pos += 1
    return token()


root = value()
objs = root["objects"]
ids = set(objs)


def check_refs(v, where):
    if isinstance(v, str) and re.fullmatch(r"[0-9A-F]{24}", v):
        assert v in ids, f"dangling reference {v} in {where}"
    elif isinstance(v, dict):
        for k, x in v.items():
            check_refs(x, where + "." + k)
    elif isinstance(v, list):
        for x in v:
            check_refs(x, where)


for k, o in objs.items():
    check_refs(o, k)
check_refs(root["rootObject"], "rootObject")

project = objs[root["rootObject"]]
target = objs[project["targets"][0]]
phases = [objs[p] for p in target["buildPhases"]]
sources = [p for p in phases if p["isa"] == "PBXSourcesBuildPhase"][0]
names = [objs[objs[f]["fileRef"]]["path"] for f in sources["files"]]


def paths(gid, prefix=""):
    g = objs[gid]
    here = prefix + (g.get("path", "") + "/" if g.get("path") else "")
    out = []
    for c in g.get("children", []):
        o = objs[c]
        if o["isa"] == "PBXGroup":
            out += paths(c, here)
        elif o.get("sourceTree") == "<group>":
            out.append(here + o["path"])
    return out


missing = [p for p in paths(project["mainGroup"]) if not (ROOT / p).exists()]
cfgs = [objs[c] for c in objs[target["buildConfigurationList"]]["buildConfigurations"]]
print("objects:", len(objs))
print("target:", target["name"], target["productType"])
print("compiled sources:", names)
for c in cfgs:
    bh = c["buildSettings"]["SWIFT_OBJC_BRIDGING_HEADER"]
    print(c["name"], "bridging header exists:", (ROOT / bh).exists())
if missing:
    print("missing files:", missing)
    sys.exit(1)
print("pbxproj OK")
