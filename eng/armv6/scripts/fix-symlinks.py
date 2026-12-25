#!/usr/bin/env python3
"""Makes the symlinks of a sysroot relative, so that they resolve inside it, not on the host.

  fix-symlinks.py ROOT [PREFIX]

PREFIX is the directory the tree was taken from (for example crossrootfs/arm); links to
/PREFIX/... are treated as links into ROOT. Fails if a link escapes ROOT.
"""
import os
import sys


def main():
    if len(sys.argv) not in (2, 3):
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    root = sys.argv[1]
    prefix = sys.argv[2] if len(sys.argv) == 3 else ""
    escaping, dangling = [], 0
    for folder, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(folder, name)
            if not os.path.islink(path):
                continue
            link = os.readlink(path)
            if prefix and (link == "/" + prefix or link.startswith("/" + prefix + "/")):
                link = link[len(prefix) + 1:] or "/"
            if link.startswith("/"):
                link = os.path.relpath(os.path.join(root, link.lstrip("/")), folder)
                os.unlink(path)
                os.symlink(link, path)
            target = os.path.normpath(os.path.join(os.path.relpath(folder, root), link))
            if target == ".." or target.startswith("../"):
                escaping.append(f"{os.path.relpath(path, root)} -> {link}")
            elif not os.path.exists(path):
                dangling += 1
    if escaping:
        sys.exit("Symlinks escaping the sysroot:\n" + "\n".join(escaping))
    print(f"Dangling symlinks: {dangling}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
