#!/usr/bin/env bash
set -euo pipefail

# Build reproducible Firecracker kernel variants without changing the source
# config. Run this on Linux with the builder dependencies installed.

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
version="${VERSION:-v6.1}"
arch="${ARCH:-x86_64}"
base_config="${BASE_CONFIG:?set BASE_CONFIG to the fetched deployed vmlinux.config}"
work_root="${WORK_ROOT:-$repo_dir/.experiment-work}"
dist_root="${DIST_ROOT:-$repo_dir/.experiment-dist}"

if [[ ! -f "$base_config" ]]; then
  echo "base config not found: $base_config" >&2
  exit 1
fi

base_config="$(cd "$(dirname "$base_config")" && pwd -P)/$(basename "$base_config")"
for setting in CONFIG_ACPI CONFIG_VIRTIO_MMIO CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES; do
  if ! grep -qx "${setting}=y" "$base_config"; then
    echo "base config must enable $setting" >&2
    exit 1
  fi
done

mkdir -p "$work_root" "$dist_root"
work_root="$(cd "$work_root" && pwd -P)"
dist_root="$(cd "$dist_root" && pwd -P)"
variant_dir="$(mktemp -d "${TMPDIR:-/tmp}/zeish-kernel-config.XXXXXX")"
variant_config="$variant_dir/firecracker-acpi.config"
cleanup() {
  rm -rf "$variant_dir"
}
trap cleanup EXIT

cp "$base_config" "$variant_config"
sed -i.bak \
  -e 's/^CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y$/# CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES is not set/' \
  "$variant_config"
rm -f "$variant_config.bak"

build_variant() {
  local name="$1" config="$2" cmdline_devices="$3"
  ARCH="$arch" VERSION="$version" KERNEL_CONFIG_PATH="$config" \
    FIRECRACKER_CMDLINE_DEVICES="$cmdline_devices" USE_DOCKER=0 FLAVOR=firecracker \
    WORKDIR="$work_root/$name" \
    DIST_DIR="$dist_root/$name" \
    "$repo_dir/build.sh"
}

build_variant baseline "$base_config" y
build_variant acpi "$variant_config" n

echo "Artifacts and resolved configs are under $dist_root."
echo "Record sha256sum, the source commit, and the compiler before publishing."
