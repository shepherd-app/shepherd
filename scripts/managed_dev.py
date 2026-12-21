#!/usr/bin/env python3
"""Build only Shepherd (Dev), with the computer driver but without bundled engines.

Requires a staged .build/pi-engine and populated SwiftPM .build in this checkout.
Run python3 scripts/managed_dev.py. All outputs go to a new private /tmp directory.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROJECT = 'Shepherd.xcodeproj'


def driver_only(project):
    # Keep the existing phase's pin check, sandbox, driver assembly and signing.
    # Fail closed on project drift rather than silently building a different app.
    resource = '\t\t\t\t5E000000000000000000B004 /* pi-engine in Resources */,\n'
    manifest = '\t\t\t\t"$(SRCROOT)/.build/pi-engine/Resources/pi-engine/package.json",\n'
    for line in (resource, manifest):
        if project.count(line) != 1:
            raise ValueError('Unexpected engine inputs in Xcode project')
        project = project.replace(line, '')
    match, = re.finditer(r'shellScript = ("# Checks the staged pin, .*?");$', project, re.M)
    script = json.loads(match[1])
    prefix = script[:script.index('manifest=')]
    driver = script[script.index('# The computer-use app is put together'):]
    driver = driver[:driver.index('  TMPDIR=')] + driver[driver.index('  # The computer-use app needs'):]
    script = prefix + 'contents="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}"\n' + driver
    if 'Helpers/node' in script or '/usr/bin/codesign' not in script:
        raise ValueError('Unexpected engine phase')
    return project[:match.start(1)] + json.dumps(script) + project[match.end(1):]


def prepare(scratch):
    source = scratch / 'source'
    source.mkdir()
    for name in (PROJECT, 'App', 'Sources', 'Tests', 'Packages', 'Vendor', 'Extensions',
                 'scripts', 'Package.swift', 'Package.resolved'):
        subprocess.run(['/bin/cp', '-cR', ROOT / name, source], check=True)
    project = source / PROJECT / 'project.pbxproj'
    project.write_text(driver_only(project.read_text()))
    engine = Path('.build/pi-engine')
    staged = source / engine
    (staged / 'Helpers').mkdir(parents=True)
    subprocess.run(['/bin/cp', '-cR', ROOT / engine / 'Helpers/ShepherdComputerUse.app',
                    staged / 'Helpers'], check=True)
    (staged / 'pin.json').write_bytes((ROOT / engine / 'pin.json').read_bytes())
    for name in ('inputs.xcfilelist', 'outputs.xcfilelist'):
        lines = (ROOT / engine / name).read_text().splitlines(keepends=True)
        (staged / name).write_text(''.join(line for line in lines if '/Helpers/node' not in line))

    # Never point Xcode at a live checkout's writable package cache.
    packages = source / '.build'
    for name in ('artifacts', 'checkouts', 'repositories'):
        subprocess.run(['/bin/cp', '-cR', ROOT / '.build' / name, packages], check=True)
    state = (ROOT / '.build/workspace-state.json').read_text()
    state = state.replace(str(ROOT), str(source))
    cache = json.loads(state)['object']
    pins = json.loads((source / PROJECT / 'project.xcworkspace/xcshareddata/swiftpm/Package.resolved').read_text())
    revisions = {d['packageRef']['identity']: d['state']['checkoutState']['revision']
                 for d in cache['dependencies'] if d['state']['name'] == 'sourceControlCheckout'
                 and (packages / 'checkouts' / d['subpath']).is_dir()}
    if any(revisions.get(p['identity']) != p['state']['revision'] for p in pins['pins']) or not all(
        Path(a['path']).is_dir() for a in cache['artifacts']
    ):
        raise RuntimeError('Missing pinned offline dependencies')
    (packages / 'workspace-state.json').write_text(state)
    for alt in packages.glob('checkouts/*/.git/objects/info/alternates'):
        data = alt.read_text().replace(str(ROOT), str(source))
        alt.chmod(0o600)
        alt.write_text(data)
    return source


def check_linkage(derived):
    # Confirm SwiftPM actually applied the managed-engine manifest condition.
    lists = list(derived.glob('Build/Intermediates.noindex/Shepherd.build/Debug/'
                              'Shepherd.build/Objects-normal/*/Shepherd.LinkFileList'))
    if not lists or any('KestrelRPC.o' in path.read_text() for path in lists):
        raise RuntimeError('Cannot confirm Dev is free of linked KestrelRPC')


def main():
    scratch = Path(tempfile.mkdtemp(prefix='managed-dev-', dir='/tmp')).resolve()
    print(f'Build directory: {scratch}', flush=True)
    source = prepare(scratch)
    derived = scratch / 'DerivedData'
    home = scratch / 'home'
    home.mkdir()
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home),
               SHEPHERD_MANAGED_ENGINES='1', GIT_ALLOW_PROTOCOL='file',
               HTTPS_PROXY='http://127.0.0.1:1', HTTP_PROXY='http://127.0.0.1:1')
    subprocess.run([
        '/usr/bin/xcodebuild', '-project', PROJECT, '-scheme', 'Shepherd (Dev)',
        '-destination', 'platform=macOS', '-derivedDataPath', derived,
        '-clonedSourcePackagesDirPath', source / '.build', '-skipPackageUpdates',
        '-onlyUsePackageVersionsFromResolvedFile', 'build',
    ], cwd=source, env=env, check=True)
    app = derived / 'Build/Products/Debug/Shepherd.app'
    contents = app / 'Contents'
    driver = contents / 'Helpers/ShepherdComputerUse.app'
    if not (driver / 'Contents/MacOS/computer-use').is_file() or any(
        os.path.lexists(contents / path) for path in ('Helpers/node', 'Resources/pi-engine', 'Helpers/kestrel')
    ):
        raise RuntimeError('Unexpected Dev bundle contents')
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True)
    check_linkage(derived)
    print(app)


if __name__ == '__main__':
    main()
