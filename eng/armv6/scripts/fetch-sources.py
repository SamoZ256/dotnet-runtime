#!/usr/bin/env python3
"""Fetches the Debian source package of every package in a sysroot's dpkg status.

  fetch-sources.py --check ROOT
      reports whether every source is in the archives' Sources indexes
  fetch-sources.py --output DIR ROOT
      downloads the sources to DIR/sources/<archive host>/pool/..., copies each
      package's copyright file to DIR/copyright/<package>, and writes DIR/manifest.tsv

The exact source version of each package must be available; the archives keep only the
newest version of most packages, so a sysroot is published together with its sources.
The indexes are verified with the archive keyrings in ROOT.
"""
import argparse
import hashlib
import os
import shutil
import sys
import urllib.parse
import urllib.request

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import debian_archive as archive  # noqa: E402


def wanted_sources(root):
    """Maps (source, version) to the binary packages of ROOT built from it."""
    sources = {}
    for name, (package, _) in sorted(archive.read_status(root).items()):
        source, _, version = package.get("Source", name).partition(" ")
        version = version.strip("()") or package["Version"]
        sources.setdefault((source, version), []).append(name)
    return sources


def available_sources(keyrings):
    """Maps (source, version) to (archive, directory, [(file, size, sha256)]); the first archive wins."""
    available = {}
    for source in archive.ARCHIVES:
        release = archive.Release(source, keyrings)
        for component in source.components:
            for paragraph in archive.paragraphs(release.index(component, "source/Sources")):
                fields = archive.fields(paragraph)
                files = [line.split() for line in fields.get("Checksums-Sha256", "").split("\n") if line.strip()]
                key = (fields["Package"], fields["Version"])
                if key not in available:
                    available[key] = (source, fields["Directory"], [(n, int(s), h) for h, s, n in files])
    return available


def fetch(url, path, size, sha256):
    if os.path.isfile(path) and os.path.getsize(path) == size:
        with open(path, "rb") as f:
            if hashlib.file_digest(f, "sha256").hexdigest() == sha256:
                return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    digest = hashlib.sha256()
    try:
        with urllib.request.urlopen(url, timeout=120) as response, open(path + ".part", "wb") as f:
            while chunk := response.read(1 << 20):
                digest.update(chunk)
                f.write(chunk)
    except OSError as e:
        archive.fail(f"Cannot download {url}: {e}")
    if os.path.getsize(path + ".part") != size or digest.hexdigest() != sha256:
        archive.fail(f"{url} does not match its Sources index")
    os.replace(path + ".part", path)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="only check that every source is in the indexes")
    mode.add_argument("--output", metavar="DIR", help="where to write the sources")
    parser.add_argument("root")
    args = parser.parse_args()

    wanted = wanted_sources(args.root)
    available = available_sources(os.path.join(args.root, "usr/share/keyrings"))
    missing = sorted(key for key in wanted if key not in available)
    for source, version in missing:
        print(f"Missing source {source} {version} of {' '.join(wanted[(source, version)])}", file=sys.stderr)
    files = {}
    for key in wanted:
        if key in available:
            origin, directory, entries = available[key]
            for name, size, sha256 in entries:
                files[(origin.url, f"{directory}/{name}")] = (size, sha256, key)
    total = sum(size for size, _, _ in files.values())
    print(f"{len(wanted) - len(missing)} of {len(wanted)} sources available, {len(files)} files, "
          f"{total / (1 << 20):.1f} MiB")
    if missing:
        return 1
    if args.check:
        return 0

    rows = [("source", "version", "archive", "file", "size", "sha256", "packages")]
    for (url, path), (size, sha256, key) in sorted(files.items()):
        host = urllib.parse.urlsplit(url).hostname
        fetch(f"{url}/{path}", os.path.join(args.output, "sources", host, path), size, sha256)
        rows.append((*key, url, path, str(size), sha256, " ".join(wanted[key])))
    for packages in wanted.values():
        for package in packages:
            copyright_file = os.path.join(args.root, "usr/share/doc", package, "copyright")
            destination = os.path.join(args.output, "copyright", package)
            os.makedirs(os.path.dirname(destination), exist_ok=True)
            shutil.copyfile(copyright_file, destination)
    with open(os.path.join(args.output, "manifest.tsv"), "w", encoding="utf-8") as f:
        f.writelines("\t".join(row) + "\n" for row in rows)
    return 0


if __name__ == "__main__":
    sys.exit(main())
