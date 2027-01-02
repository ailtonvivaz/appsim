"""Release metadata and integrity checks shared by the signing and tap jobs."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tarfile
import tomllib


ROOT = Path(__file__).resolve().parents[1]


def version_for(tag):
    version = tomllib.loads((ROOT / 'Cargo.toml').read_text())['package']['version']
    if tag != 'v' + version or not re.fullmatch(r'v(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){2}', tag):
        raise ValueError("tag must match the X.Y.Z package version")
    return version


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def manifest(root, paths):
    return ''.join(f'{digest(p)}  {p.relative_to(root)}\n' for p in sorted(paths))


def refresh_signed_package(package, version):
    inventory = package / 'inventory.json'
    metadata = json.loads(inventory.read_bytes())
    if metadata['version'] != version or metadata['platform'] != 'aarch64-apple-darwin':
        raise ValueError("unexpected package")
    for binary in ('appsim', 'appsim-viewer'):
        path = package / 'bin' / binary
        subprocess.run(['codesign', '--verify', '--strict', '-R=anchor apple generic and '
                        'certificate leaf[field.1.2.840.113635.100.6.1.13] exists', path], check=True)
        metadata['artifacts'][binary]['sha256'] = digest(path)
    metadata['qualification'] = 'Developer ID signed'
    inventory.write_text(json.dumps(metadata, sort_keys=True, indent=2) + '\n')
    hashes = package / 'SHA256SUMS'
    hashes.write_text(manifest(package, [p for p in package.rglob('*') if p.is_file() and p != hashes]))


def package_archive(package, version, folder):
    """Archive the signed package under one versioned folder, for tools that install appsim."""
    name = f'appsim-{version}-macos-arm64'
    def entry(info):
        if not (info.isfile() or info.isdir()):
            raise ValueError(f'unexpected entry type: {info.name}')
        info.uid = info.gid = 0
        info.uname = info.gname = ''
        return info
    folder.mkdir(exist_ok=True)
    archive = folder / f'{name}.tar.gz'
    with tarfile.open(archive, 'x:gz') as tar:
        tar.add(package, arcname=name, filter=entry)
    return archive


def release_files(version, folder):
    folder.mkdir(exist_ok=True)
    archive = folder / f'appsim-{version}-source.zip'
    subprocess.run(['git', 'archive', '--format=zip', f'--prefix=appsim-{version}/',
                    '-o', archive.resolve(), 'HEAD'], cwd=ROOT, check=True)
    payload = [archive, folder / f'appsim-{version}-arm64.dmg',
               folder / f'appsim-{version}-macos-arm64.tar.gz']
    (folder / 'SHA256SUMS').write_text(manifest(folder, payload))


def cask(version, folder):
    dmg = folder / f'appsim-{version}-arm64.dmg'
    checksum = digest(dmg)
    if f'{checksum}  {dmg.name}' not in (folder / 'SHA256SUMS').read_text().splitlines():
        raise ValueError('downloaded DMG does not match the published checksum')
    return f'''cask "appsim" do
  version "{version}"
  sha256 "{checksum}"

  url "https://github.com/ailtonvivaz/appsim/releases/download/v#{{version}}/appsim-#{{version}}-arm64.dmg"
  name "appsim"
  desc "Run and test iOS Simulator apps on Apple silicon"
  homepage "https://github.com/ailtonvivaz/appsim"

  depends_on arch: :arm64

  binary "appsim/bin/appsim"
  binary "appsim/bin/appsim-viewer"
end'''


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['version', 'refresh', 'archive', 'assets', 'cask'])
    parser.add_argument('tag')
    parser.add_argument('folder', nargs='?', type=Path, default=Path('dist'))
    parser.add_argument('output', nargs='?', type=Path, default=Path('dist'))
    args = parser.parse_args()
    version = version_for(args.tag)
    if args.action == 'refresh':
        refresh_signed_package(args.folder, version)
    elif args.action == 'archive':
        print(package_archive(args.folder, version, args.output))
    elif args.action == 'assets':
        release_files(version, args.folder)
    elif args.action == 'cask':
        print(cask(version, args.folder))
    else:
        print(version)
