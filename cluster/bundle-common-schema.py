"""Inline the bjw-s common library JSON schemas into the parent chart schema.

Helm 4 refuses to resolve external $refs (including file://), so the whole
common schema tree is embedded under $defs/common of the parent values schema
and every $ref is rewritten into a local JSON pointer.
"""
import json
import posixpath
import re
import sys

chart_dir, remote_base = sys.argv[1], sys.argv[2].rstrip("/") + "/"
common = f"{chart_dir}/charts/common"
parent_path = f"{chart_dir}/values.schema.json"
BASE = "#/$defs/common"

import glob
import os

files = {"values.schema.json": json.load(open(f"{common}/values.schema.json"))}
for p in sorted(glob.glob(f"{common}/schemas/*.json")):
    files["schemas/" + os.path.basename(p)] = json.load(open(p))


def key(rel):
    return re.sub(r"[^A-Za-z0-9]", "_", rel)


def rewrite_ref(ref, current):
    uri, _, frag = ref.partition("#")
    frag = ("/" + frag.lstrip("/")) if frag else ""
    if uri.startswith(remote_base):
        target = uri[len(remote_base):]
    elif re.match(r"^[a-z]+://", uri):
        # Remote refs to a different version tag of the same repo.
        m = re.search(r"/charts/library/common/(.+)$", uri)
        if not m:
            raise SystemExit(f"unsupported $ref {ref} in {current}")
        target = m.group(1)
    elif uri:
        target = posixpath.normpath(posixpath.join(posixpath.dirname(current), uri))
    else:
        target = current
    if target not in files:
        raise SystemExit(f"$ref {ref} in {current} points to unknown file {target}")
    if target == "values.schema.json":
        return BASE + frag
    return f"{BASE}/$defs/__files/{key(target)}{frag}"


def walk(node, current):
    if isinstance(node, dict):
        node.pop("$id", None)
        node.pop("$schema", None)
        for k, v in list(node.items()):
            if k == "$ref" and isinstance(v, str):
                node[k] = rewrite_ref(v, current)
            else:
                walk(v, current)
    elif isinstance(node, list):
        for v in node:
            walk(v, current)


for rel, doc in files.items():
    walk(doc, rel)

root = files["values.schema.json"]
root.setdefault("$defs", {})["__files"] = {
    key(rel): doc for rel, doc in files.items() if rel != "values.schema.json"
}

parent = json.load(open(parent_path))
parent["$defs"]["common"] = root
json.dump(parent, open(parent_path, "w"), indent=2)
