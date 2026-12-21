#!/usr/bin/env python3
"""Local rollback fixtures, not a release tool. Requires macOS, CryptoKit and staged pi.

python3 scripts/private_catalog.py --kestrel /path/to/standalone/helper

Each run makes a private /tmp directory and an ephemeral key. Fixture versions
intentionally reuse each harness binary. Ctrl-C stops serving; files remain for tests.
"""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VERSIONS = ('1.0.0', '1.0.1')
SIGN = '''
import CryptoKit
import Foundation

let payload = FileHandle.standardInput.readDataToEndOfFile()
let key = Curve25519.Signing.PrivateKey()
let signature = try key.signature(for: payload)
try key.publicKey.rawRepresentation.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
let envelope = ["payload": payload, "signature": signature]
FileHandle.standardOutput.write(try JSONEncoder().encode(envelope))
'''


def stage(scratch, pi, kestrel, versions=VERSIONS):
    if len(set(versions)) != 2 or not all(re.fullmatch(r'(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)', v)
                                          for v in versions):
        raise ValueError('Expected two distinct major.minor.patch fixture versions')
    for helper in (pi / 'Helpers/node', kestrel):
        if not helper.is_file() or not os.access(helper, os.X_OK):
            raise ValueError(f'Expected executable helper: {helper}')
    resources = pi / 'Resources/pi-engine'
    if not (resources / 'package.json').is_file() or any(p.is_symlink() for p in resources.rglob('*')):
        raise ValueError('Expected staged pi resources without symlinks')
    web = scratch / 'web'
    web.mkdir()
    releases = []
    for name, binary in [('pi', pi / 'Helpers/node'), ('kestrel', kestrel)]:
        with tempfile.TemporaryDirectory(dir=scratch) as tmp:
            root = Path(tmp)
            (root / 'Helpers').mkdir()
            shutil.copy(binary, root / 'Helpers' / ('node' if name == 'pi' else 'kestrel'))
            if name == 'pi':
                shutil.copytree(resources, root / 'Resources/pi-engine')
            archive = web / f'{name}-{versions[0]}.zip'
            subprocess.run(['/usr/bin/ditto', '-c', '-k', '--norsrc', '--noextattr', root, archive], check=True)
        digest = hashlib.sha256()
        with archive.open('rb') as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(block)
        for version in versions:
            target = web / f'{name}-{version}.zip'
            if target != archive:
                subprocess.run(['/bin/cp', '-c', archive, target], check=True)
            releases.append(dict(id=name, version=version, api=1, archive=target.name,
                                 sha256=digest.hexdigest(), bytes=target.stat().st_size,
                                 notes=f'Private {name} rollback fixture {version}'))
    payload = json.dumps(dict(format=1, releases=releases)).encode()
    envelope = subprocess.check_output(['/usr/bin/swift', '-e', SIGN, str(scratch / 'public.key')], input=payload)
    (web / 'catalog.json').write_bytes(envelope)
    names = ['catalog.json'] + [r['archive'] for r in releases]
    return {'/' + name: web / name for name in names}


def server(files, port=0):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            path = files.get(self.path)
            if not path or path.is_symlink() or not path.is_file():
                self.send_error(404)
                return
            with path.open('rb') as stream:
                self.send_response(200)
                self.send_header('Content-Type', 'application/json' if path.suffix == '.json' else 'application/zip')
                self.send_header('Content-Length', str(os.fstat(stream.fileno()).st_size))
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                shutil.copyfileobj(stream, self.wfile)

    return ThreadingHTTPServer(('127.0.0.1', port), Handler)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--kestrel', type=Path, required=True)
    parser.add_argument('--versions', nargs=2, default=VERSIONS)
    parser.add_argument('--stage-only', action='store_true')
    parser.add_argument('--port', type=int, default=0)
    args = parser.parse_args()
    scratch = Path(tempfile.mkdtemp(prefix='private-catalog-', dir='/tmp')).resolve()
    files = stage(scratch, ROOT / '.build/pi-engine', args.kestrel, args.versions)
    print(f'Public key: {scratch / "public.key"}\nCatalog: {files["/catalog.json"]}', flush=True)
    if not args.stage_only:
        with server(files, args.port) as http:
            print(f'http://127.0.0.1:{http.server_port}/catalog.json', flush=True)
            try:
                http.serve_forever()
            except KeyboardInterrupt:
                pass


if __name__ == '__main__':
    main()
