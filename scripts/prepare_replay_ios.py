#!/usr/bin/env python3
"""Opt in on a disposable copy of apps/studio/ios before building a private arm64 iPad app."""
import argparse
import hashlib
from pathlib import Path
import shutil
import tarfile
import tempfile
import urllib.request
import zipfile
import plistlib

PACKAGES = {
    'python-ios.tar.gz': ('https://github.com/beeware/Python-Apple-support/releases/download/3.14-b16/Python-3.14-iOS-support.b16.tar.gz',
                          '6325ff19b7ec06d0d90b882903d24000ff6935f1e8936674a100c6115cca26f2'),
    'yt-dlp': ('https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp',
               '64dc23fcd1838b1c085d20b4e60c63add7d8847f93348f58f28dc91ddf9a07cf'),
    'certifi.whl': ('https://files.pythonhosted.org/packages/6d/39/5eec3296860b94ac20bb8ed807725b88f6adfab3f343df592afd975f5f86/certifi-2026.11.20-py3-none-any.whl',
                    '7422df25243767b9877031a2248cb14d09ddac9beee846f4cef3d5c9191d488f'),
}

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ios-copy',type=Path,required=True)
    parser.add_argument('--cache',type=Path,required=True)
    args = parser.parse_args()
    root = args.ios_copy.resolve(strict=True)
    project = root/'Runner.xcodeproj/project.pbxproj'
    data = project.read_text()
    anchor='3B06AD1E1E4923F5004D2608 /* Thin Binary */,'
    section='/* Begin PBXShellScriptBuildPhase section */'
    if data.count(anchor)!=1 or data.count(section)!=1 or (root/'StudioReplay').exists():
        raise SystemExit('Choose a clean copy of the Studio iOS project.')
    args.cache.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        folder=Path(tmp)/'StudioReplay'
        shutil.copytree(Path(__file__).parent/'replay_ios',folder)
        for name,(url,digest) in PACKAGES.items():
            target=args.cache/name
            if not target.exists():
                urllib.request.urlretrieve(url,target)
            if hashlib.sha256(target.read_bytes()).hexdigest()!=digest:
                raise SystemExit(f'Unexpected package contents in {name}')
            if name=='python-ios.tar.gz':
                with tarfile.open(target) as tar:
                    tar.extractall(folder, members=[m for m in tar if m.name.startswith('Python.xcframework/')],filter='data')
            elif name=='yt-dlp':
                shutil.copyfile(target,folder/'yt-dlp.zip')
            else:
                with zipfile.ZipFile(target) as z:
                    z.extractall(folder/'packages')
        (folder/'Info.plist').write_bytes(plistlib.dumps(dict(
            CFBundleExecutable='StudioReplay', CFBundleName='StudioReplay',
            CFBundleIdentifier='org.mediaworkspace.StudioReplay',CFBundlePackageType='FMWK',
            CFBundleShortVersionString='1.0',CFBundleVersion='1',MinimumOSVersion='17.0')))
        folder.rename(root/'StudioReplay')
    phase='EE66CCAADD4400FFAA551188 /* Studio replay */'
    data=data.replace(anchor,anchor+'\n\t\t\t\t'+phase+',')
    data=data.replace(section,section+'\n\t\t'+phase+''' = {
            isa = PBXShellScriptBuildPhase;
            alwaysOutOfDate = 1;
            buildActionMask = 2147483647;
            files = ();
            inputPaths = ();
            name = "Studio replay";
            outputPaths = ();
            runOnlyForDeploymentPostprocessing = 0;
            shellPath = /bin/bash;
            shellScript = "/bin/bash StudioReplay/embed.sh";
        };''')
    project.write_text(data)
    print('Private iPad replay bridge prepared. Keep the generated project outside source control.')

if __name__ == '__main__':
    main()
