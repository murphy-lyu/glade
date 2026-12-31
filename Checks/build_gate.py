"""Serialize build writers, bound new output, and reuse verified compiler output."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

build = Path('Build')
def digest(paths):
    h = hashlib.sha256()
    for p in sorted(paths):
        h.update(os.fsencode(p) + b'\0')
        h.update(hashlib.sha256(p.read_bytes()).digest())
    return h.hexdigest()

def inputs(qa):
    return [Path('build.sh'),Path('Checks/build_gate.py'),Path('Checks/run-isolated.sh'),
            *Path('Sources').glob('*.swift'),*(Path('Checks').glob('**/*.swift') if qa else []),
            *(p for p in Path('Resources').rglob('*') if p.is_file())]

def run(*args):
    return subprocess.check_output(args, stderr=subprocess.STDOUT if args[0]=='swiftc' else None).decode().strip()

def main():
    mode = sys.argv[1]
    if build.is_symlink():
        sys.exit('Build must be a local directory')
    build.mkdir(exist_ok=True)
    fd = os.open(build, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit('Glade build already running. Retry after it finishes.')
    # A compiler helper may outlive bash. Do not leak the lock to descendants.
    try:
        return locked_build(mode)
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def locked_build(mode):
    for name in ('Quality','Quality/current','HomeSelection','ModuleCache','Universal2','Local','Glade.app','Local/Glade.app'):
        if (build/name).is_symlink():
            sys.exit('Refusing linked build output: '+name)
    free = shutil.disk_usage(build).free
    if free < 5_500_000_000:
        sys.exit('Glade needs 500 MB headroom above the 5 GB reserve')
    if int(run('du','-skx','Build').split()[0])*1024 + 500_000_000 > 3_000_000_000:
        sys.exit('Build plus 500 MB headroom exceeds 3 GB. Review outputs before building again.')
    qa = mode == 'quality'
    root = build/'Quality/current' if qa else build
    root.mkdir(mode=0o700,parents=True,exist_ok=True)
    if qa and any(p.is_symlink() for p in root.iterdir()):
        sys.exit('Refusing linked test output')
    selection = mode == 'selection'
    script = 'Checks/run-isolated.sh' if qa else ('Checks/HomeSelection/run.sh' if selection else 'build.sh')
    driver = ['/bin/bash','-c','source '+script, 'glade-driver']
    if selection or (not qa and sys.argv[2:]):
        # Signed and universal candidates always follow the original verification path.
        return subprocess.call(driver+sys.argv[2:])
    def key():
        return [digest(inputs(qa)),os.getcwd(),os.uname().machine,run('xcrun','--find','swiftc'),
                run('swiftc','--version'),shutil.which('swiftc'),run('xcrun','--sdk','macosx','--show-sdk-path'),
                run('xcrun','--sdk','macosx','--show-sdk-build-version'),
                [os.getenv(k) for k in ('SDKROOT','TOOLCHAINS','DEVELOPER_DIR','SWIFTFLAGS')]]
    stamp = root/('.audit.json' if qa else '.development.json')
    def outputs():
        if qa:
            return [p for p in root.iterdir() if p.is_file() and (not p.suffix or p.suffix=='.dylib')]
        return [p for p in (root/'Glade.app').rglob('*') if p.is_file()]
    before = key()
    try:
        hit = json.loads(stamp.read_text()) == [before,digest(outputs())]
    except (OSError,ValueError):
        hit = False
    if hit and not qa and subprocess.call(['codesign','--verify','--strict','Build/Glade.app'])==0:
        print('Reused verified development app')
        return 0
    env = dict(os.environ, GLADE_REUSE='1' if hit else '0')
    status = subprocess.call(driver,env=env)
    if status:
        return status
    if before != key():
        sys.exit('Inputs changed during build. Retry.')
    if hit and qa:
        return 0
    tmp = stamp.with_suffix('.%s.new' % os.getpid())
    with tmp.open('x') as f:
        json.dump([before,digest(outputs())],f)
    tmp.replace(stamp)
    return 0

if __name__ == '__main__':
    sys.exit(main())
