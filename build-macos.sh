#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Darwin ]]; then
  printf 'This build requires macOS (Xcode, aea, hdiutil, diskutil).\n' >&2
  exit 1
fi

workspace=${1:?Usage: bash build-macos.sh BUILD_WORKSPACE}
ram_sku=${SHENG_RAM_SKU:-12gb}

if [[ ! ${UNIXNU_UNIQUE_CHIP_ID:-} =~ ^[0-9a-fA-F]{8}$ ]]; then
  printf 'UNIXNU_UNIQUE_CHIP_ID must be 8 hex digits for UniXNU-sheng v1.1.2\n' >&2
  exit 1
fi
if [[ -z ${UNIXNU_LAB_PASSWORD:-} ]]; then
  printf 'UNIXNU_LAB_PASSWORD must be set\n' >&2
  exit 1
fi

workspace=$(cd "$workspace" && pwd)
export UNIXNU_UNIQUE_CHIP_ID
export UNIXNU_LAB_PASSWORD
export UNIXNU_ROOT="$workspace/UniXNU"

# Match official UniXNU-sheng v1.1.2 macos-lab.yml sequence so OS/SystemOS/App
# .vroot hash tables and the matching owner anchor are generated and packaged together.
cd "$workspace/UniXNU"
./unixnu defconfig sheng_macos_defconfig -D "$workspace/UniXNU-sheng" --os macos-27
./unixnu fetch --os macos-27
python3 "$workspace/UniXNU-sheng/scripts/prepare-macos-install.py"

# One-time first-boot image: bake the macOS "Initialize macOS Data and boot"
# confirmation arguments into the default Boot entry so no keyboard selection
# is required. Use this image only for the first boot after flashing userdata;
# data-reset=1 discards the Data overlay on every boot of this image.
python3 - "$workspace/UniXNU-sheng/board.toml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
old = '"aks-data-identity=1", "aks-keybag=1"'
new = '"aks-data-identity=2", "data-reset=1", "aks-keybag=1"'
if text.count(old) != 1:
    raise SystemExit(f'expected exactly one macOS aks identity entry, found {text.count(old)}')
path.write_text(text.replace(old, new))
print('patched macOS kernel args for one-time Data initialization')
PY

# Build boot-<ram_sku>.img, payload.img, kernel.macho, package.manifest.json
cd "$workspace/UniXNU-sheng"
scripts/package.sh \
  --os macos-27 \
  --page-size 16k \
  --ram "$ram_sku" \
  --gpu-backend native \
  --unixnu "$workspace/UniXNU" \
  --uefi "$workspace/uefi-sheng"

target="$workspace/UniXNU/out/sheng/macos-27.3-26C5035r/sheng_macos"
boot_img="$target/boot/boot-${ram_sku}.img"
if [[ ! -f "$boot_img" ]]; then
  boot_img="$target/boot/boot.img"
fi

python3 - "$boot_img" <<'PY'
import sys
from pathlib import Path

boot_img = Path(sys.argv[1])
size = boot_img.stat().st_size
if not (0 < size <= 201326592):
    raise SystemExit(f'Boot image size {size} exceeds 192 MiB (201326592 bytes)')
print(f'Verified boot_img={boot_img.name} ({size} bytes)')
PY

# Build userdata-root.img + userdata-root.json with ALL verified-root .vroot hash objects
cd "$workspace/UniXNU"
python3 - <<'PY'
import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, 'scripts')
from unixnu.cli import parser
from unixnu.config import Context

device = os.path.join(os.environ['UNIXNU_ROOT'], '..', 'UniXNU-sheng')
ctx = Context(parser().parse_args(['build', 'userdata', '-D', device, '--os', 'macos-27']))
objects = []
for window in ctx.board['userdata']['windows']:
    name = window['name']
    hashes = Path(ctx.tree) / f'build/verified-root-{name}/hashes.bin'
    if not hashes.is_file():
        raise SystemExit(f'Missing required vroot hash table: {hashes}')
    print(f'Adding object {name}.vroot from {hashes} ({hashes.stat().st_size} bytes)')
    objects += ['--object', f'{name}.vroot={hashes}']
subprocess.run(['./unixnu', 'build', 'userdata', '-D', device, '--os', 'macos-27', *objects], check=True)
PY

printf 'Boot image: %s\n' "$boot_img"
printf 'Root image: %s/userdata/userdata-root.img\n' "$target"
