#!/usr/bin/env python3
"""Copy your own Path of Exile 2 application (macOS) into the Tolkara app's Documents.

Only the application bundle is copied, unchanged, with the libraries it ships
in Contents/Frameworks. On the iPad the game runs as its standalone client:
it downloads its own data (about 150 GB) into Documents/Path of Exile 2 on
its first start and keeps itself patched. Settings and sign-in are not copied.

The bundle comes from Steam (PathOfExileClient.app in the game's folder) or
from the standalone client's own install; both hold the same executable. On
the iPad it is named "Path of Exile 2.app", the name and place the game gives
its own install, so that it takes itself for installed and current.
"""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'tools'))
import localenv
from localenv import given_path
BUNDLE_ID=localenv.bundle_id()
FOLDER='Path of Exile 2'
APP='Path of Exile 2.app'
EXECUTABLE=Path('Contents/MacOS/Path of Exile 2')
SOURCES=[Path.home()/'Library/Application Support/Steam/steamapps/common'/FOLDER/'PathOfExileClient.app',
         Path.home()/'Library/Application Support'/FOLDER/APP,
         Path('/Applications')/APP]


def sha256(path):
    digest=hashlib.sha256()
    with path.open('rb') as file:
        for chunk in iter(lambda:file.read(1024*1024),b''): digest.update(chunk)
    return digest.hexdigest()


def code(bundle):
    """The executable and every library the bundle ships: original code, verified around the copy."""
    return [EXECUTABLE,*sorted(path.relative_to(bundle) for path in (bundle/'Contents/Frameworks').glob('*.dylib'))]


def main():
    parser=argparse.ArgumentParser(description=__doc__,formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--device',default=localenv.load().get('DEVICE'),help='iPad UDID (default: DEVICE in local.env)')
    parser.add_argument('--source',type=given_path,help='the application bundle (default: Steam\'s, then the standalone client\'s)')
    args=parser.parse_args()
    if not args.device: parser.error('set DEVICE in local.env or pass --device')
    os.chdir(localenv.ROOT)
    os.environ.setdefault('DEVELOPER_DIR','/Applications/Xcode.app/Contents/Developer')
    source=args.source.resolve() if args.source else next((path for path in SOURCES if (path/EXECUTABLE).is_file()),None)
    if not source or not (source/EXECUTABLE).is_file(): parser.error('the Path of Exile 2 application was not found; pass --source')
    before={path:sha256(source/path) for path in code(source)}
    # Staged under the name it has on the iPad. Steam's bundle carries one stray
    # file beside its signature that the standalone client's does not.
    stage=Path('build/game-data')/FOLDER/APP
    if stage.exists(): shutil.rmtree(stage)
    stage.parent.mkdir(parents=True,exist_ok=True)
    shutil.copytree(source,stage,symlinks=True)
    if {path:sha256(stage/path) for path in code(stage)}!=before: raise RuntimeError('the staged copy differs from the original')
    subprocess.run(['xcrun','devicectl','device','copy','to','--device',args.device,
        '--domain-type','appDataContainer','--domain-identifier',BUNDLE_ID,
        '--source',str(stage),'--destination',f'Documents/{FOLDER}/{APP}'],check=True)
    if {path:sha256(source/path) for path in code(source)}!=before:
        raise RuntimeError('original code changed while copying (was the game updated?); run again')
    for path,digest in before.items(): print(f'{path}: SHA-256 {digest}')
    print('Copied the application bundle into the iPad app container.')

if __name__=='__main__': main()
