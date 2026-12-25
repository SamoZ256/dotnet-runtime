"""dpkg databases and the package archives of Raspberry Pi OS Bookworm, for the sysroot scripts.

Archive indexes are trusted only after InRelease verifies with a keyring taken from the
signed image and names the expected signing key, and each index matches its SHA-256 in
InRelease.
"""
import gzip
import hashlib
import lzma
import os
import subprocess
import sys
import tempfile
import urllib.request

SUITE = "bookworm"


class Archive:
    def __init__(self, url, components, keyring, fingerprint):
        self.url = url
        self.components = components
        self.keyring = keyring
        self.fingerprint = fingerprint


# The image's apt sources. archive.raspberrypi.com takes precedence where both archives
# carry the same version, and it is the only one served over HTTPS.
ARCHIVES = (
    Archive("https://archive.raspberrypi.com/debian", ("main",),
            "raspberrypi-archive-keyring.gpg", "CF8A1AF502A2AA2D763BAE7E82B129927FA3303E"),
    Archive("http://raspbian.raspberrypi.com/raspbian", ("main", "contrib", "non-free", "rpi"),
            "raspbian-archive-keyring.gpg", "A0DA38D0D76E8B5D638872819165938D90FDDD2E"),
)


def fail(message):
    print(f"ERROR: {message}", file=sys.stderr)
    sys.exit(2)


def paragraphs(text):
    """Splits a deb822 file (dpkg status, Packages, Sources) into raw paragraphs."""
    return [p.strip("\n") for p in text.replace("\r\n", "\n").split("\n\n") if p.strip()]


def fields(paragraph):
    result, name = {}, None
    for line in paragraph.split("\n"):
        if line[:1] in (" ", "\t"):
            if name:
                result[name] += "\n" + line
        elif ":" in line:
            name, value = line.split(":", 1)
            result[name] = value.strip()
    return result


def read_status(root):
    """Maps each installed package of ROOT's dpkg status to (fields, raw paragraph)."""
    path = os.path.join(root, "var/lib/dpkg/status")
    if not os.path.isfile(path):
        fail(f"Missing dpkg status: {path}")
    with open(path, encoding="utf-8") as f:
        text = f.read()
    installed = {}
    for paragraph in paragraphs(text):
        package = fields(paragraph)
        if package.get("Status", "").split()[-1:] == ["installed"]:
            installed[package["Package"]] = (package, paragraph)
    return installed


def download(url):
    try:
        with urllib.request.urlopen(url, timeout=120) as response:
            return response.read()
    except OSError as e:
        fail(f"Cannot download {url}: {e}")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class Release:
    """The verified InRelease of ARCHIVE; KEYRINGS is the directory of the image's keyrings."""

    def __init__(self, archive, keyrings):
        self.archive = archive
        keyring = os.path.abspath(os.path.join(keyrings, archive.keyring))
        if not os.path.isfile(keyring):
            fail(f"Missing keyring {keyring}")
        url = f"{archive.url}/dists/{SUITE}/InRelease"
        with tempfile.TemporaryDirectory() as tmp:
            signed, plain = os.path.join(tmp, "InRelease"), os.path.join(tmp, "Release")
            with open(signed, "wb") as f:
                f.write(download(url))
            result = subprocess.run(["gpgv", "--homedir", tmp, "--status-fd", "1", "--keyring", keyring,
                                     "--output", plain, signed], capture_output=True, text=True)
            # The last field of VALIDSIG is the fingerprint of the primary key.
            signers = [line.split()[-1] for line in result.stdout.splitlines()
                       if line.startswith("[GNUPG:] VALIDSIG ")]
            if result.returncode != 0 or signers != [archive.fingerprint]:
                fail(f"{url} is not signed by {archive.fingerprint}:\n{result.stderr}")
            with open(plain, encoding="utf-8") as f:
                release = fields(f.read())
        if release.get("Codename") != SUITE:
            fail(f"{url} is for {release.get('Codename')}, not {SUITE}")
        self.files = {}
        for line in release.get("SHA256", "").split("\n"):
            parts = line.split()
            if len(parts) == 3:
                self.files[parts[2]] = (parts[0], int(parts[1]))

    def index(self, component, name):
        """Downloads, verifies and decompresses an index such as binary-armhf/Packages."""
        base = f"{component}/{name}"
        for suffix, decompress in ((".xz", lzma.decompress), (".gz", gzip.decompress), ("", bytes)):
            if base + suffix in self.files:
                digest, size = self.files[base + suffix]
                url = f"{self.archive.url}/dists/{SUITE}/{base}{suffix}"
                data = download(url)
                if len(data) != size or sha256(data) != digest:
                    fail(f"{url} does not match InRelease")
                return decompress(data).decode("utf-8")
        fail(f"{self.archive.url} has no {base} for {SUITE}")
