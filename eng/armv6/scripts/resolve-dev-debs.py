#!/usr/bin/env python3
"""Resolves the -dev packages that the ARMv6 build sysroot adds to the Raspberry Pi OS image.

Maintainer tool, run when the image or the root packages change; IMAGE_ROOT is the
output of 'build-sysroot.sh --extract-image'. Packages are resolved against the image's
dpkg status: a package installed in the image is never taken from an archive, so every
version constraint on it must hold and the headers match the image's libraries exactly.
Candidates come from the verified indexes of both archives and the archive is chosen per
package, because the +rpt rebuilds of some libraries exist only on archive.raspberrypi.com.

With --packages, also writes the image packages the build sysroot keeps: the C and C++
toolchain libraries and headers, and every installed package the lock's packages
depend on, without the interpreters and tools that only package scripts use.
"""
import argparse
import fnmatch
import functools
import os
import re
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import debian_archive as archive  # noqa: E402

ROOTS = ("libssl-dev", "libkrb5-dev", "libicu-dev", "liblttng-ust-dev")
IMAGE_ROOTS = ("base-files", "libatomic1", "libc6-dev", "libcrypt-dev", "libgcc-12-dev", "libstdc++-12-dev",
               "linux-libc-dev",
               # fetch-sources.py verifies the archives with these.
               "raspberrypi-archive-keyring", "raspbian-archive-keyring")
EXCLUDE = ("python3*", "libpython3*", "perl*", "libperl*", "debconf", "dpkg", "coreutils", "mawk", "gnupg",
           "libc-dev-bin", "rpcsvc-proto")
KIT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
RELATION = re.compile(r"([a-z0-9][a-z0-9+.-]*)(?::[a-z0-9-]+)?(?:\s*\(\s*(<<|<=|=|>=|>>|<|>)\s*([^\s)]+)\s*\))?")


def order(c):
    if c.isdigit():
        return 0
    if c.isascii() and c.isalpha():
        return ord(c)
    if c == "~":
        return -1
    return ord(c) + 256 if c else 0


def compare_part(a, b):
    """dpkg's verrevcmp."""
    i = j = 0
    while i < len(a) or j < len(b):
        while (i < len(a) and not a[i].isdigit()) or (j < len(b) and not b[j].isdigit()):
            ac, bc = order(a[i:i + 1]), order(b[j:j + 1])
            if ac != bc:
                return ac - bc
            i, j = i + 1, j + 1
        while a[i:i + 1] == "0":
            i += 1
        while b[j:j + 1] == "0":
            j += 1
        first_diff = 0
        while a[i:i + 1].isdigit() and b[j:j + 1].isdigit():
            first_diff = first_diff or ord(a[i]) - ord(b[j])
            i, j = i + 1, j + 1
        if a[i:i + 1].isdigit():
            return 1
        if b[j:j + 1].isdigit():
            return -1
        if first_diff:
            return first_diff
    return 0


def split_version(version):
    epoch, _, rest = version.partition(":") if ":" in version else ("0", "", version)
    upstream, _, revision = rest.rpartition("-") if "-" in rest else (rest, "", "")
    return int(epoch), upstream, revision


def compare(a, b):
    (ea, ua, ra), (eb, ub, rb) = split_version(a), split_version(b)
    return (ea > eb) - (ea < eb) or compare_part(ua, ub) or compare_part(ra, rb)


def satisfies(version, op, wanted):
    if op is None:
        return True
    c = compare(version, wanted)
    return {"<<": c < 0, "<=": c <= 0, "<": c <= 0, "=": c == 0, ">=": c >= 0, ">": c >= 0, ">>": c > 0}[op]


def relations(text):
    """Parses a Depends-style field into groups of (name, operator, version) alternatives."""
    groups = []
    for group in filter(str.strip, text.split(",")):
        alternatives = []
        for alternative in group.split("|"):
            m = RELATION.fullmatch(alternative.strip())
            if not m:
                archive.fail(f"Cannot parse relation '{alternative.strip()}'")
            alternatives.append(m.groups())
        groups.append(alternatives)
    return groups


def depends(package):
    return relations(", ".join(filter(None, (package.get("Pre-Depends"), package.get("Depends")))))


class Installed:
    def __init__(self, status):
        self.packages = {name: package for name, (package, _) in status.items()}
        self.provides = {}
        for name, package in self.packages.items():
            for (virtual, _, version), in relations(package.get("Provides", "")):
                self.provides.setdefault(virtual, []).append((name, version))

    def provider(self, group):
        """The installed package that satisfies one of the alternatives of GROUP, or None."""
        for name, op, version in group:
            package = self.packages.get(name)
            if package and satisfies(package["Version"], op, version):
                return name
            for provider, provided in self.provides.get(name, ()):
                if op is None or (provided and satisfies(provided, op, version)):
                    return provider
        return None

    def describe(self, group):
        """GROUP, with the image's version of each alternative installed there."""
        texts = []
        for name, op, version in group:
            text = f"{name} ({op} {version})" if op else name
            if name in self.packages:
                text += f" [image: {self.packages[name]['Version']}]"
            texts.append(text)
        return " | ".join(texts)


class Resolver:
    def __init__(self, installed, available):
        self.installed = installed
        self.available = available
        self.chosen = {}
        self.rejected = []

    def satisfy(self, group):
        if self.installed.provider(group):
            return True
        if any(n in self.chosen and satisfies(self.chosen[n]["Version"], o, v) for n, o, v in group):
            return True
        # An installed package keeps the image's version even if that does not satisfy GROUP;
        # choose() then moves on to the next candidate of the package that needs GROUP.
        return any(self.choose(n, o, v) for n, o, v in group
                   if n not in self.chosen and n not in self.installed.packages)

    def choose(self, name, op, version):
        """Picks the newest candidate whose dependencies can all be met, if there is one."""
        for candidate in self.available.get(name, ()):
            if not satisfies(candidate["Version"], op, version):
                continue
            saved = dict(self.chosen)
            self.chosen[name] = candidate
            unmet = next((g for g in depends(candidate) if not self.satisfy(g)), None)
            if unmet is None:
                return True
            self.chosen = saved
            self.rejected.append(
                f"{name} {candidate['Version']} ({candidate['archive']}): {self.installed.describe(unmet)}")
        return False

    def resolve(self, roots):
        for root in roots:
            self.rejected.clear()
            if self.installed.provider([(root, None, None)]):
                print(f"{root} is installed in the image", file=sys.stderr)
            elif root not in self.chosen and not self.choose(root, None, None):
                archive.fail(f"Cannot resolve {root} against the image:\n  " + "\n  ".join(self.rejected))
        return self.chosen


def load_available(keyrings):
    available = {}
    for source in archive.ARCHIVES:
        release = archive.Release(source, keyrings)
        for component in source.components:
            for paragraph in archive.paragraphs(release.index(component, "binary-armhf/Packages")):
                package = archive.fields(paragraph)
                package["archive"] = source.url
                available.setdefault(package["Package"], []).append(package)
    # Newest first; for equal versions the earlier archive stays first.
    newest = functools.cmp_to_key(lambda a, b: compare(b["Version"], a["Version"]))
    return {name: sorted(candidates, key=newest) for name, candidates in available.items()}


def image_packages(installed, overlay):
    keep, left_out = set(), set()

    def visit(package):
        for group in depends(package):
            provider = installed.provider(group)
            if provider is None:
                if any(n in overlay and satisfies(overlay[n]["Version"], o, v) for n, o, v in group):
                    continue
                archive.fail(f"{package['Package']}: neither the image nor the lock has "
                             f"{installed.describe(group)}")
            if any(fnmatch.fnmatchcase(provider, pattern) for pattern in EXCLUDE):
                left_out.add(f"{provider} (needed by {package['Package']})")
            elif provider not in keep:
                keep.add(provider)
                visit(installed.packages[provider])

    for name in IMAGE_ROOTS:
        if name not in installed.packages:
            archive.fail(f"{name} is not installed in the image")
        keep.add(name)
        visit(installed.packages[name])
    for package in overlay.values():
        visit(package)
    for line in sorted(left_out):
        print(f"Left out {line}", file=sys.stderr)
    return sorted(keep)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--with-zlib", action="store_true", help="also resolve zlib1g-dev")
    parser.add_argument("--packages", action="store_true", help="also write bookworm.packages")
    parser.add_argument("--output", default=os.path.join(KIT, "sysroot"), metavar="DIR",
                        help="where to write bookworm-dev.lock and bookworm.packages (default: %(default)s)")
    parser.add_argument("image_root")
    args = parser.parse_args()
    lock = os.path.join(args.output, "bookworm-dev.lock")

    installed = Installed(archive.read_status(args.image_root))
    available = load_available(os.path.join(args.image_root, "usr/share/keyrings"))
    roots = ROOTS + (("zlib1g-dev",) if args.with_zlib else ())
    chosen = Resolver(installed, available).resolve(roots)

    rows = [("package", "version", "archive", "filename", "size", "sha256")]
    for name in sorted(chosen):
        c = chosen[name]
        rows.append((name, c["Version"], c["archive"], c["Filename"], c["Size"], c["SHA256"]))
        print(f"{name} {c['Version']} {c['archive']} {int(c['Size']) // 1024} KiB", file=sys.stderr)
    with open(lock, "w", encoding="utf-8") as f:
        f.writelines("\t".join(row) + "\n" for row in rows)
    print(f"Wrote {lock}: {len(chosen)} packages, "
          f"{sum(int(c['Size']) for c in chosen.values()) // 1024} KiB", file=sys.stderr)

    if args.packages:
        keep = image_packages(installed, chosen)
        packages = os.path.join(args.output, "bookworm.packages")
        with open(packages, "w", encoding="utf-8") as f:
            f.write("# Image packages the ARMv6 build sysroot keeps; the packages of bookworm-dev.lock are\n"
                    "# added on top. Generated by resolve-dev-debs.py --packages and reviewed by hand.\n")
            f.writelines(f"{name}\n" for name in keep)
        print(f"Wrote {packages}: {len(keep)} packages", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
