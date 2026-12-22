"""Keeps only the packages T3 Code's server reaches in a copied pnpm node_modules.

T3 Code's package ships the whole workspace's node_modules: the desktop app's,
the phone app's and the build tools' too (most of its 1.7 GB). pnpm keeps each
package in node_modules/.pnpm/<id>/node_modules/<name>, with its dependencies as
links beside it, so what the server needs is everything reachable by links from
apps/server/node_modules. The rest goes, and links left pointing at nothing
(the hoisted ones) go with it.

    python3 prune-node-modules.py <libexec/t3code>
"""

import os
import shutil
import sys

root = os.path.realpath(sys.argv[1])
pnpm = os.path.join(root, "node_modules", ".pnpm")


def entries(folder):
    """Every package entry of a node_modules folder, scoped ones (@scope/name) included."""
    try:
        names = os.listdir(folder)
    except OSError:
        return
    for name in names:
        if name == ".bin":
            continue
        path = os.path.join(folder, name)
        if name.startswith("@") and os.path.isdir(path) and not os.path.islink(path):
            for sub in os.listdir(path):
                yield os.path.join(path, sub)
        else:
            yield path


def store_id(path):
    """The .pnpm/<id> a path resolves into, or None."""
    real = os.path.realpath(path)
    if not real.startswith(pnpm + os.sep):
        return None
    return real[len(pnpm) + 1:].split(os.sep, 1)[0]


keep = set()
todo = [os.path.join(root, "apps", "server", "node_modules")]
while todo:
    for path in entries(todo.pop()):
        ident = store_id(path)
        if ident and ident not in keep:
            keep.add(ident)
            todo.append(os.path.join(pnpm, ident, "node_modules"))

removed = 0
for ident in os.listdir(pnpm):
    path = os.path.join(pnpm, ident)
    if ident in keep or ident == "node_modules" or not os.path.isdir(path) or os.path.islink(path):
        continue
    shutil.rmtree(path)
    removed += 1

dangling = 0
for folder, dirs, files in os.walk(os.path.join(root, "node_modules")):
    for name in dirs + files:
        path = os.path.join(folder, name)
        if os.path.islink(path) and not os.path.exists(path):
            os.remove(path)
            dangling += 1

print(f"kept {len(keep)} packages, removed {removed}, and {dangling} links left dangling")
