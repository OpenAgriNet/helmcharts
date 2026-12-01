import hashlib
import os
from pathlib import Path
import shutil
import tarfile
import tempfile
import urllib.request


def matches(path, checksum):
    if not checksum:
        return True
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest() == checksum


def fetch(url, path, checksum):
    request = urllib.request.Request(url, headers={"User-Agent": "Photon Helm artifact downloader"})
    with urllib.request.urlopen(request, timeout=60) as response, path.open("wb") as output:
        shutil.copyfileobj(response, output)
    if not matches(path, checksum):
        raise SystemExit("Photon artifact SHA-256 mismatch")


def main():
    jar = Path(os.environ["PHOTON_JAR"])
    jar_sha = os.environ["PHOTON_JAR_SHA256"]
    if not jar.is_file() or not matches(jar, jar_sha):
        print("photon: downloading the jar", flush=True)
        temporary = jar.with_suffix(".jar.part")
        fetch(os.environ["PHOTON_JAR_URL"], temporary, jar_sha)
        temporary.replace(jar)

    url = os.environ["PHOTON_DB_URL"]
    index_sha = os.environ["PHOTON_DB_SHA256"]
    stamp = f"{url} {index_sha}" if index_sha else url
    marker = Path(".index-ready")
    data = Path("photon_data")
    if marker.is_file() and marker.read_text() == stamp and data.is_dir():
        print("photon: using the existing place index", flush=True)
        return

    print("photon: downloading the place index", flush=True)
    with tempfile.TemporaryDirectory(prefix=".photon-index-", dir=".") as path:
        stage = Path(path)
        archive = stage / "index.tar.bz2"
        fetch(url, archive, index_sha)
        with tarfile.open(archive, mode="r:bz2") as bundle:
            bundle.extractall(stage, filter="data")
        if not (stage / data).is_dir():
            raise SystemExit("Photon archive is missing its photon_data directory")
        marker.unlink(missing_ok=True)
        if data.exists():
            shutil.rmtree(data)
        (stage / data).replace(data)
    marker.write_text(stamp)
    print("photon: the place index is ready", flush=True)


if __name__ == "__main__":
    main()
