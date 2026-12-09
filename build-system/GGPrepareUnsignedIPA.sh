#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

OUTPUT_DIR=build-output/ipa
BUILD_NUMBER_OFFSET="$(cat build_number_offset)"
BUILD_NUMBER="$(( $(git rev-list --count HEAD) + BUILD_NUMBER_OFFSET ))"
mkdir -p "$OUTPUT_DIR"

# Use the same configuration, fake profiles, certificate import and Make.py path as the
# repository's existing GitHub Actions release build. This avoids custom profile rewriting.
python3 build-system/Make/ImportCertificates.py --path build-system/fake-codesigning/certs
python3 -u build-system/Make/Make.py --overrideXcodeVersion \
    --cacheDir "$HOME/telegram-bazel-cache" \
    build \
    --configurationPath build-system/appstore-configuration.json \
    --codesigningInformationPath build-system/fake-codesigning \
    --configuration=release_arm64 \
    --buildNumber="$BUILD_NUMBER" \
    --outputBuildArtifactsPath "$OUTPUT_DIR"

python3 - <<'PY'
import os
import pathlib
import plistlib
import shutil
import subprocess
import tempfile

ipa = pathlib.Path('build-output/ipa/Telegram.ipa')
if not ipa.is_file():
    raise SystemExit(f'Build completed but IPA is missing: {ipa}')

old = 'ph.telegra.Telegraph'
new = 'org.ghostgram.app'
temporary = pathlib.Path(tempfile.mkdtemp(prefix='ghostgram-unsigned-'))
try:
    subprocess.run(['ditto', '-x', '-k', str(ipa.resolve()), str(temporary)], check=True)
    payload = temporary / 'Payload'
    if not payload.is_dir():
        raise SystemExit('Built IPA has no Payload directory')

    for plist_path in payload.rglob('*.plist'):
        try:
            with plist_path.open('rb') as source:
                data = plistlib.load(source)
        except (plistlib.InvalidFileException, OSError):
            continue

        def replace(value):
            if isinstance(value, dict):
                return {key: replace(item) for key, item in value.items()}
            if isinstance(value, list):
                return [replace(item) for item in value]
            if isinstance(value, str):
                return value.replace(old, new)
            return value

        with plist_path.open('wb') as destination:
            plistlib.dump(replace(data), destination, fmt=plistlib.FMT_XML, sort_keys=False)

    # The IPA is deliberately unsigned. Remove profile payloads and all bundle signature data.
    for profile in payload.rglob('embedded.mobileprovision'):
        profile.unlink()
    for signature in list(payload.rglob('_CodeSignature')):
        if signature.is_dir():
            shutil.rmtree(signature)
    for bundle in payload.rglob('*'):
        if bundle.is_dir() and bundle.suffix in {'.app', '.appex', '.framework', '.xpc'}:
            subprocess.run(['codesign', '--remove-signature', str(bundle)], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    result = temporary / 'Ghostgram.ipa'
    subprocess.run(['ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(payload), str(result)], check=True)
    destination = pathlib.Path('build-output/ipa/Ghostgram.ipa')
    os.replace(result, destination)
    ipa.unlink()
    print(f'Created unsigned IPA with bundle ID {new}: {destination}')
finally:
    shutil.rmtree(temporary, ignore_errors=True)
PY
