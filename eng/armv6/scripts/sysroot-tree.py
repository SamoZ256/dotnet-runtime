#!/usr/bin/env python3
"""Assembles the ARMv6 build sysroot from a Raspberry Pi OS root and unpacked packages.

  sysroot-tree.py keep IMAGE_ROOT PACKAGES DEST
      Copies the files that the dpkg file lists of IMAGE_ROOT name for the packages in
      PACKAGES into DEST, and writes DEST's dpkg status with their entries.
  sysroot-tree.py overlay ROOT TREE CONTROL
      Merges a package unpacked with 'dpkg-deb -x' into ROOT and adds its control
      paragraph to ROOT's dpkg status.

The image has merged /usr: lib, bin and sbin are symlinks into usr, while the file lists
still name /lib/... paths. Paths are therefore resolved through the root's own symlinks,
as if it were /. Only /usr, /etc and the merged-/usr symlinks belong in a sysroot; the
other top-level directories that base-files lists are left out.
"""
import os
import shutil
import stat
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import debian_archive as archive  # noqa: E402

TOP_LEVEL = ("usr", "etc")


def resolve(root, path, follow_last=False):
    """Resolves PATH inside ROOT as if ROOT were /; returns it and the symlinks crossed."""
    pending = [p for p in path.split("/") if p not in ("", ".")]
    done, crossed = [], []
    while pending:
        name = pending.pop(0)
        if name == "..":
            done = done[:-1]
            continue
        current = done + [name]
        full = os.path.join(root, *current)
        if os.path.islink(full) and (pending or follow_last):
            if len(crossed) > 40:
                archive.fail(f"Too many levels of symbolic links: {path}")
            crossed.append("/".join(current))
            target = os.readlink(full)
            if target.startswith("/"):
                done = []
            pending = [p for p in target.split("/") if p not in ("", ".")] + pending
        else:
            done = current
    return "/".join(done), crossed


def make_dirs(source_root, dest_root, path):
    """Creates the directories of PATH in DEST_ROOT with the modes they have in SOURCE_ROOT."""
    parts = [p for p in path.split("/") if p]
    for i in range(1, len(parts) + 1):
        dest = os.path.join(dest_root, *parts[:i])
        if not os.path.isdir(dest):
            os.mkdir(dest)
            os.chmod(dest, stat.S_IMODE(os.lstat(os.path.join(source_root, *parts[:i])).st_mode))


def copy_entry(source_root, dest_root, path):
    source, dest = os.path.join(source_root, path), os.path.join(dest_root, path)
    info = os.lstat(source)
    if stat.S_ISDIR(info.st_mode):
        make_dirs(source_root, dest_root, path)
        return
    if os.path.lexists(dest):
        return
    make_dirs(source_root, dest_root, os.path.dirname(path))
    if stat.S_ISLNK(info.st_mode):
        os.symlink(os.readlink(source), dest)
    elif stat.S_ISREG(info.st_mode):
        shutil.copyfile(source, dest)
        os.chmod(dest, stat.S_IMODE(info.st_mode))
    else:
        archive.fail(f"Unsupported file type: {source}")


def file_list(root, package):
    for name in (f"{package}:armhf.list", f"{package}.list"):
        path = os.path.join(root, "var/lib/dpkg/info", name)
        if os.path.isfile(path):
            with open(path, encoding="utf-8") as f:
                return [line.rstrip("\n") for line in f if line.strip() not in ("", "/.")]
    archive.fail(f"No file list for {package} in {root}")


def has_copyright(root, package):
    return os.path.isfile(os.path.join(root, resolve(root, f"usr/share/doc/{package}/copyright", True)[0]))


def write_status(root, entries):
    os.makedirs(os.path.join(root, "var/lib/dpkg"), exist_ok=True)
    with open(os.path.join(root, "var/lib/dpkg/status"), "w", encoding="utf-8") as f:
        f.writelines(entries[name] + "\n\n" for name in sorted(entries))


def read_packages(path):
    with open(path, encoding="utf-8") as f:
        return [line.strip() for line in f if line.strip() and not line.startswith("#")]


def keep(image_root, packages_file, dest):
    status = archive.read_status(image_root)
    packages = read_packages(packages_file)
    missing = [p for p in packages if p not in status]
    if missing:
        archive.fail(f"Not installed in {image_root}: {' '.join(missing)}")
    os.makedirs(dest, exist_ok=True)
    entries = set()
    for package in packages:
        for path in file_list(image_root, package):
            resolved, crossed = resolve(image_root, path)
            top_level_link = "/" not in resolved and os.path.islink(os.path.join(image_root, resolved))
            if resolved.split("/")[0] not in TOP_LEVEL and not top_level_link:
                continue
            if not os.path.lexists(os.path.join(image_root, resolved)):
                archive.fail(f"{package}: {path} is missing from {image_root}")
            entries.update(crossed)
            entries.add(resolved)
    for path in sorted(entries):
        copy_entry(image_root, dest, path)
    no_copyright = [p for p in packages if not has_copyright(dest, p)]
    if no_copyright:
        archive.fail(f"No copyright file for {' '.join(no_copyright)}")
    write_status(dest, {p: status[p][1] for p in packages})
    print(f"Kept {len(packages)} packages, {len(entries)} paths")


def overlay(root, tree, control):
    for folder, dirs, files in os.walk(tree):
        dirs.sort()
        relative = os.path.relpath(folder, tree)
        for name in dirs + sorted(files):
            path = os.path.normpath(os.path.join(relative, name))
            source = os.path.join(tree, path)
            info = os.lstat(source)
            if stat.S_ISDIR(info.st_mode):
                target = os.path.join(root, resolve(root, path, True)[0])
                if not os.path.isdir(target):
                    if os.path.lexists(target):
                        archive.fail(f"{path} is a directory in {tree} but not in {root}")
                    os.mkdir(target)
                    os.chmod(target, stat.S_IMODE(info.st_mode))
                continue
            parent = resolve(root, os.path.dirname(path), True)[0]
            target = os.path.join(root, parent, name)
            if os.path.lexists(target):
                archive.fail(f"{path} from {tree} already exists in {root}")
            if stat.S_ISLNK(info.st_mode):
                os.symlink(os.readlink(source), target)
            elif stat.S_ISREG(info.st_mode):
                shutil.copyfile(source, target)
                os.chmod(target, stat.S_IMODE(info.st_mode))
            else:
                archive.fail(f"Unsupported file type: {source}")

    with open(control, encoding="utf-8") as f:
        paragraph = f.read().strip("\n")
    name = archive.fields(paragraph)["Package"]
    if not has_copyright(root, name):
        archive.fail(f"No copyright file for {name}")
    entries = {n: p for n, (_, p) in archive.read_status(root).items()}
    if name in entries:
        archive.fail(f"{name} is already installed in {root}")
    lines = paragraph.split("\n")
    lines.insert(next(i for i, line in enumerate(lines) if line.startswith("Package:")) + 1,
                 "Status: install ok installed")
    entries[name] = "\n".join(lines)
    write_status(root, entries)


def main():
    commands = {"keep": keep, "overlay": overlay}
    if len(sys.argv) != 5 or sys.argv[1] not in commands:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    commands[sys.argv[1]](*sys.argv[2:])
    return 0


if __name__ == "__main__":
    sys.exit(main())
