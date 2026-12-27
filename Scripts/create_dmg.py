#!/usr/bin/env python3
"""Package a signed Shiori.app with an Applications shortcut."""
import argparse
import hashlib
from pathlib import Path
import plistlib
import subprocess
import tempfile


def run(arguments):
    subprocess.run(arguments, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--with-update', action='store_true',
                        help='also create the Shiori 2.x update ZIP and SHA256SUMS')
    args = parser.parse_args()
    app = args.app.resolve()
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if app.name != 'Shiori.app' or info.get('CFBundleIdentifier') != 'local.sai.Shiori':
        raise RuntimeError('Expected Shiori.app')
    version = info['CFBundleShortVersionString']
    output = (args.output or Path(__file__).resolve().parents[1] / 'Releases' /
              f'Shiori-{version}-macOS-arm64.dmg').resolve()
    stem = f'Shiori-{version}-macOS-arm64'
    archive = output.with_name(stem + '-v2.zip')
    sums = output.with_name('SHA256SUMS')
    # 1.x will try to install a file with the old name using its unsafe
    # updater. Never mix that archive with a new release in the same folder.
    for path in ([output, archive, sums, output.with_name(stem + '.zip')] if args.with_update else [output]):
        if path.exists():
            raise FileExistsError(path)
    if args.with_update and output.suffix != '.dmg':
        parser.error('--output must name a .dmg file')
    output.parent.mkdir(parents=True, exist_ok=True)
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)])
    with tempfile.TemporaryDirectory(prefix='shiori-dmg-') as temporary:
        stage = Path(temporary) / 'contents'
        stage.mkdir()
        run(['/usr/bin/ditto', str(app), str(stage / 'Shiori.app')])
        (stage / 'Applications').symlink_to('/Applications')
        run(['/usr/bin/hdiutil', 'create', '-srcfolder', str(stage), '-volname', f'Shiori {version}',
             '-fs', 'HFS+', '-format', 'UDZO', '-nospotlight', '-quiet', str(output)])
        run(['/usr/bin/hdiutil', 'verify', '-quiet', str(output)])
        if args.with_update:
            (stage / 'Applications').unlink()
            package = stage.rename(stage.with_name(f'Shiori-{version}'))
            run(['/usr/bin/ditto', '-c', '-k', '--norsrc', '--keepParent', str(package), str(archive)])
            run(['/usr/bin/unzip', '-tq', str(archive)])
            with sums.open('x', encoding='utf-8') as manifest:
                for path in (output, archive):
                    manifest.write(f'{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n')
            print(archive)
            print(sums)
    print(output)


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        raise SystemExit(error.stderr.decode(errors='replace').strip()) from error
