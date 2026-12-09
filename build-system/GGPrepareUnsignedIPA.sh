#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=build-system/ghostgram-configuration.json
CODESIGN=build-system/ghostgram-codesigning
IPA=build-output/ipa/Ghostgram.ipa

if [ -e "$CONFIG" ] || [ -e "$CODESIGN" ]; then
    echo "Refusing to overwrite existing Ghostgram configuration or signing files." >&2
    exit 1
fi

# Use the public API credentials and team identifier already used by the repository CI.
python3 - <<'PY'
import json

with open('build-system/ghostgram-configuration.example.json') as f:
    config = json.load(f)
with open('build-system/appstore-configuration.json') as f:
    public = json.load(f)

config.update({
    'bundle_id': 'org.ghostgram.app',
    'api_id': public['api_id'],
    'api_hash': public['api_hash'],
    'team_id': public['team_id'],
})
with open('build-system/ghostgram-configuration.json', 'w') as f:
    json.dump(config, f, indent=2)
PY

mkdir -p "$CODESIGN"
cp -R build-system/fake-codesigning/certs "$CODESIGN/certs"
cp -R build-system/fake-codesigning/profiles "$CODESIGN/profiles"
python3 build-system/Make/ImportCertificates.py --path "$CODESIGN/certs"

# Reissue the repository's test profiles for Ghostgram's bundle ID using its test certificate.
python3 - <<'PY'
import json
import pathlib
import plistlib
import re
import subprocess
import tempfile

with open('build-system/ghostgram-configuration.json') as f:
    config = json.load(f)
bundle_id = config['bundle_id']
team_id = config['team_id']
profiles = pathlib.Path('build-system/ghostgram-codesigning/profiles')
old_bundle_id = 'ph.telegra.Telegraph'

identities = subprocess.check_output(
    ['security', 'find-identity', '-v', '-p', 'codesigning', 'temp.keychain'], text=True
)
matches = re.findall(r'\d+\) [0-9A-F]+ "([^"]+)"', identities)
if not matches:
    raise SystemExit('No test signing identity found in temp.keychain')
identity = matches[0]

def rewrite(value):
    if isinstance(value, dict):
        return {key: rewrite(item) for key, item in value.items()}
    if isinstance(value, list):
        return [rewrite(item) for item in value]
    if isinstance(value, str):
        return value.replace(old_bundle_id, bundle_id)
    return value

for profile in profiles.glob('*.mobileprovision'):
    decoded = subprocess.check_output(['security', 'cms', '-D', '-i', str(profile)])
    data = rewrite(plistlib.loads(decoded))
    if team_id not in data.get('TeamIdentifier', []):
        raise SystemExit(f'{profile} does not belong to configured team {team_id}')
    if 'DER-Encoded-Profile' in data:
        del data['DER-Encoded-Profile']
    with tempfile.NamedTemporaryFile(suffix='.plist') as unsigned:
        unsigned.write(plistlib.dumps(data, fmt=plistlib.FMT_XML))
        unsigned.flush()
        subprocess.run([
            'security', 'cms', '-S', '-k', 'temp.keychain', '-N', identity,
            '-i', unsigned.name, '-o', str(profile)
        ], check=True)

PY

build_number="${CM_BUILD_NUMBER:-$(date +%s)}"
build-system/GGBuildRelease.sh "$build_number"

# Keep the device IPA layout and bundle IDs, but remove the temporary test signatures and profiles.
unsigned_dir="$(mktemp -d)"
trap 'rm -rf "$unsigned_dir"' EXIT
ditto -x -k "$IPA" "$unsigned_dir"
find "$unsigned_dir/Payload" -type d \( -name '*.app' -o -name '*.appex' -o -name '*.framework' -o -name '*.xpc' \) -print0 |
    while IFS= read -r -d '' bundle; do
        codesign --remove-signature "$bundle" 2>/dev/null || true
    done
find "$unsigned_dir/Payload" -type f -name '*.dylib' -print0 |
    while IFS= read -r -d '' file; do
        codesign --remove-signature "$file" 2>/dev/null || true
    done
find "$unsigned_dir/Payload" -type d -name _CodeSignature -prune -exec rm -rf {} +
find "$unsigned_dir/Payload" -type f -name embedded.mobileprovision -delete
ditto -c -k --sequesterRsrc --keepParent "$unsigned_dir/Payload" "$unsigned_dir/Ghostgram-unsigned.ipa"
mv -f "$unsigned_dir/Ghostgram-unsigned.ipa" "$IPA"

echo "Unsigned Ghostgram IPA: $IPA (bundle ID: org.ghostgram.app)"
