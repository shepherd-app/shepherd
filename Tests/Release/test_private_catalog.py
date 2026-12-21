import hermetic_env  # noqa: F401
import base64
import hashlib
import http.client
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import managed_dev
import private_catalog


class PrivateDevTests(unittest.TestCase):
    def test_driver_only_keeps_signing_and_removes_engine_copy(self):
        original = (ROOT / 'Shepherd.xcodeproj/project.pbxproj').read_text()
        project = managed_dev.driver_only(original)
        self.assertNotIn('/* pi-engine in Resources */,', project)
        self.assertNotIn('Helpers/node', project)
        self.assertIn('/usr/bin/codesign --force --sign', project)
        self.assertIn('ShepherdComputerUse.app', project)
        with self.assertRaises(ValueError):
            managed_dev.driver_only(project)

    def test_linkage_fails_closed(self):
        with tempfile.TemporaryDirectory() as temp:
            derived = Path(temp)
            links = derived / ('Build/Intermediates.noindex/Shepherd.build/Debug/'
                               'Shepherd.build/Objects-normal/arm64/Shepherd.LinkFileList')
            with self.assertRaises(RuntimeError):
                managed_dev.check_linkage(derived)
            links.parent.mkdir(parents=True)
            links.write_text('/Debug/KestrelRPC.o\n')
            with self.assertRaises(RuntimeError):
                managed_dev.check_linkage(derived)
            links.write_text('/Debug/ShepherdApp.o\n')
            managed_dev.check_linkage(derived)

    @unittest.skipUnless(sys.platform == 'darwin', 'requires ditto and CryptoKit')
    def test_private_rollback_catalog(self):
        with tempfile.TemporaryDirectory() as temp:
            scratch = Path(temp)
            pi = scratch / 'pi'
            for helper in ['Helpers/node', 'Helpers/ShepherdComputerUse.app/Contents/MacOS/computer-use', 'other']:
                file = pi / helper
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(helper)
                file.chmod(0o755)
            manifest = pi / 'Resources/pi-engine/package.json'
            manifest.parent.mkdir(parents=True)
            manifest.write_text('{}')
            files = private_catalog.stage(scratch, pi, pi / 'other')
            key = scratch / 'public.key'
            self.assertEqual(key.stat().st_size, 32)
            with private_catalog.server(files) as server:
                self.assertEqual(server.server_address[0], '127.0.0.1')
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    def get(path, expected=200):
                        conn = http.client.HTTPConnection(*server.server_address, timeout=5)
                        self.addCleanup(conn.close)
                        conn.request('GET', path)
                        response = conn.getresponse()
                        self.assertEqual(response.status, expected)
                        return response.read()

                    get('/../public.key', 404)
                    get('/', 404)
                    envelope = get('/catalog.json')
                    subprocess.run(['/usr/bin/swift', '-e', '''
import CryptoKit
import Foundation
let data = FileHandle.standardInput.readDataToEndOfFile()
let envelope = try JSONDecoder().decode([String: Data].self, from: data)
let raw = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let key = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
if !key.isValidSignature(envelope["signature"]!, for: envelope["payload"]!) { exit(1) }
''', str(key)], input=envelope, check=True)
                    payload = json.loads(base64.b64decode(json.loads(envelope)['payload']))
                    self.assertEqual(payload['format'], 1)
                    self.assertCountEqual([(r['id'], r['version']) for r in payload['releases']],
                                          [(h, v) for h in ('pi', 'kestrel') for v in ('1.0.0', '1.0.1')])
                    for release in payload['releases']:
                        path = '/' + release['archive']
                        data = get(path)
                        self.assertEqual(release['api'], 1)
                        self.assertEqual(len(data), release['bytes'])
                        self.assertEqual(hashlib.sha256(data).hexdigest(), release['sha256'])
                        with zipfile.ZipFile(files[path]) as archive:
                            expected = (['Helpers/node', 'Resources/pi-engine/package.json']
                                        if release['id'] == 'pi' else ['Helpers/kestrel'])
                            self.assertCountEqual([i.filename for i in archive.infolist() if not i.is_dir()], expected)
                            self.assertTrue(archive.getinfo(expected[0]).external_attr >> 16 & 0o111)
                finally:
                    server.shutdown()
                    thread.join()
