#!/usr/bin/env bash
# Build the Zeish x86_64 guest kernels (Firecracker vmlinux, Cloud Hypervisor
# bzImage) from one pinned upstream stable release. See README.md.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---- pins (bump these together; see README.md "Bumping the kernel") --------
# Both VMMs boot the same LTS line. The tag MUST be a point release (vX.Y.Z):
# `git fetch origin v6.1` silently resolves to 6.1.0, which is how the previous
# build ended up ~190 stable releases behind. KERNEL_COMMIT is the peeled tag
# commit and is verified after checkout so a moved/forged tag fails the build.
: "${KERNEL_VERSION:=v6.18.66}"
: "${KERNEL_COMMIT:=2c7bb1d0212c23234a9f85123eb7a36eecc76776}"
: "${KERNEL_REPO:=https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git}"
# Space-separated, tried in order if KERNEL_REPO fails (git.kernel.org returns
# sporadic 502s; googlesource is Google's mirror of the same tree).
# Same commit ids; the KERNEL_COMMIT check below is what makes the mirror safe.
: "${KERNEL_REPO_FALLBACK:=https://kernel.googlesource.com/pub/scm/linux/kernel/git/stable/linux https://github.com/gregkh/linux.git}"

: "${FLAVOR:=firecracker}"
: "${ARCH:=x86_64}"
: "${USE_DOCKER:=1}"
: "${DOCKER_IMAGE:=ubuntu:24.04}"
: "${JOBS:=}"

normalize_arch() {
  case "$1" in
    x86_64|amd64) echo "x86_64" ;;
    aarch64|arm64) echo "aarch64" ;;
    *) echo "Unsupported ARCH: $1 (want x86_64 or aarch64)" >&2; exit 1 ;;
  esac
}

ARCH="$(normalize_arch "${ARCH}")"

usage() {
  cat <<'USAGE'
Build Zeish guest kernels (x86_64 and aarch64).

Flags:
  --help               Show help
  --print-config-only  Print resolved settings and exit
  --update-configs     Regenerate the checked-in resolved configs
                       (base + ci.config + fragments -> olddefconfig) for
                       both flavors, then exit. Run after changing a fragment,
                       a base config or KERNEL_VERSION; commit the result.

Environment:
  FLAVOR           firecracker | cloud-hypervisor
  ARCH             x86_64 (default) | aarch64
  KERNEL_VERSION   stable point-release tag (default pinned in this script)
  KERNEL_COMMIT    expected peeled commit of that tag (default pinned)
  KERNEL_REPO      kernel git remote (KERNEL_REPO_FALLBACK is tried if it fails)
  USE_DOCKER       1 (default): build inside DOCKER_IMAGE
  DOCKER_IMAGE     default ubuntu:24.04
  JOBS             make -j (default: all CPUs)
USAGE
}

config_path() {
  case "$1" in
    firecracker) echo "${SCRIPT_DIR}/microvm-kernel-ci-${ARCH}-6.18.config" ;;
    cloud-hypervisor) echo "${SCRIPT_DIR}/cloud-hypervisor-${ARCH}-6.18.config" ;;
    *) echo "Unsupported FLAVOR: $1 (want firecracker or cloud-hypervisor)" >&2; exit 1 ;;
  esac
}

PRINT_CONFIG_ONLY=0
UPDATE_CONFIGS=0
ORIG_ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --print-config-only) PRINT_CONFIG_ONLY=1 ;;
    --update-configs) UPDATE_CONFIGS=1 ;;
    *) echo "Unknown flag: $1" >&2; usage >&2; exit 1 ;;
  esac
  shift
done

if ! [[ "${KERNEL_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "KERNEL_VERSION must be a stable point release like v6.18.66, got '${KERNEL_VERSION}'" >&2
  exit 1
fi
if ! [[ "${KERNEL_COMMIT}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "KERNEL_COMMIT must be a full 40-hex commit id" >&2
  exit 1
fi

CONFIG_PATH="$(config_path "${FLAVOR}")"

if [[ "${INSIDE_DOCKER:-0}" == "1" ]]; then
  # Not under /workspace: that is a bind mount, and on macOS hosts the case-
  # insensitive filesystem cannot hold the kernel tree (xt_DSCP.h vs xt_dscp.h).
  : "${WORKDIR:=/work}"
  : "${DIST_DIR:=/workspace/dist}"
else
  : "${WORKDIR:=${SCRIPT_DIR}/.work}"
  : "${DIST_DIR:=${SCRIPT_DIR}/dist}"
fi

if [[ "${PRINT_CONFIG_ONLY}" == "1" ]]; then
  echo "FLAVOR=${FLAVOR}"
  echo "ARCH=${ARCH}"
  echo "KERNEL_VERSION=${KERNEL_VERSION}"
  echo "KERNEL_COMMIT=${KERNEL_COMMIT}"
  echo "KERNEL_REPO=${KERNEL_REPO}"
  echo "CONFIG_PATH=${CONFIG_PATH}"
  echo "USE_DOCKER=${USE_DOCKER}"
  echo "WORKDIR=${WORKDIR}"
  echo "DIST_DIR=${DIST_DIR}"
  exit 0
fi

if [[ "${INSIDE_DOCKER:-0}" != "1" && "${USE_DOCKER}" == "1" ]]; then
  command -v docker >/dev/null 2>&1 || { echo "Docker is required (or USE_DOCKER=0 on Linux)" >&2; exit 1; }
  docker run --rm \
    -e INSIDE_DOCKER=1 \
    -e FLAVOR="${FLAVOR}" \
    -e ARCH="${ARCH}" \
    -e KERNEL_VERSION="${KERNEL_VERSION}" \
    -e KERNEL_COMMIT="${KERNEL_COMMIT}" \
    -e KERNEL_REPO="${KERNEL_REPO}" \
    -e KERNEL_REPO_FALLBACK="${KERNEL_REPO_FALLBACK}" \
    -e JOBS="${JOBS}" \
    -v "${SCRIPT_DIR}:/workspace" \
    -v zeish-kernel-work:/work \
    -w /workspace \
    "${DOCKER_IMAGE}" \
    /workspace/build.sh "${ORIG_ARGS[@]}"
  exit $?
fi

install_deps() {
  local host_arch
  host_arch="$(normalize_arch "$(uname -m)")"
  local pkgs=(ca-certificates curl git build-essential bc flex bison libelf-dev libssl-dev file xz-utils python3)
  if [[ "${ARCH}" == "x86_64" && "${host_arch}" != "x86_64" ]]; then
    pkgs+=(gcc-x86-64-linux-gnu binutils-x86-64-linux-gnu)
  elif [[ "${ARCH}" == "aarch64" && "${host_arch}" != "aarch64" ]]; then
    pkgs+=(gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu)
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends "${pkgs[@]}"
  rm -rf /var/lib/apt/lists/*
}

make_args=()
setup_make_args() {
  local host_arch karch
  host_arch="$(normalize_arch "$(uname -m)")"
  if [[ "${ARCH}" == "aarch64" ]]; then
    karch=arm64
  else
    karch=x86
  fi
  make_args=("ARCH=${karch}")
  if [[ "${ARCH}" == "x86_64" && "${host_arch}" != "x86_64" ]]; then
    make_args+=("CROSS_COMPILE=${CROSS_COMPILE:-x86_64-linux-gnu-}")
  elif [[ "${ARCH}" == "aarch64" && "${host_arch}" != "aarch64" ]]; then
    make_args+=("CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}")
  fi
}

# Our own changes to the source, in order. A patch that no longer applies after
# a version bump fails the build instead of being left out.
apply_patches() {
  local patch
  for patch in "${SCRIPT_DIR}"/patches/*.patch; do
    echo "Applying $(basename "${patch}")"
    git apply "${patch}" || { echo "$(basename "${patch}") does not apply to ${KERNEL_VERSION}" >&2; exit 1; }
  done
}

checkout_kernel() {
  linux_dir="${WORKDIR}/linux"
  mkdir -p "${WORKDIR}" "${DIST_DIR}"
  if [[ ! -d "${linux_dir}/.git" ]]; then
    mkdir -p "${linux_dir}"
    git -C "${linux_dir}" init -q
  fi
  cd "${linux_dir}"
  git reset --hard -q 2>/dev/null || true
  git clean -fdxq
  local repo fetched=0
  # shellcheck disable=SC2086
  for repo in "${KERNEL_REPO}" ${KERNEL_REPO_FALLBACK}; do
    [[ -n "${repo}" ]] || continue
    if git fetch -q --depth=1 "${repo}" "refs/tags/${KERNEL_VERSION}:refs/tags/${KERNEL_VERSION}"; then
      fetched=1; break
    fi
    echo "fetch from ${repo} failed, trying next" >&2
  done
  [[ "${fetched}" == 1 ]] || { echo "could not fetch ${KERNEL_VERSION}" >&2; exit 1; }
  git checkout -q --force --detach "refs/tags/${KERNEL_VERSION}"
  local actual
  actual="$(git rev-parse HEAD)"
  if [[ "${actual}" != "${KERNEL_COMMIT}" ]]; then
    echo "Tag ${KERNEL_VERSION} resolved to ${actual}, expected ${KERNEL_COMMIT}" >&2
    exit 1
  fi
  apply_patches
  # Reproducible image bytes: the sha256 in the artifact name must not depend
  # on who built it or when.
  export KBUILD_BUILD_TIMESTAMP="$(git log -1 --format=%cd --date=format:'%Y-%m-%d %H:%M:%S UTC')"
  export KBUILD_BUILD_USER=zeish
  export KBUILD_BUILD_HOST=kernel-build
}

# Merge a base config with fragments (later wins) and resolve with olddefconfig.
resolve_config() {
  local flavor="$1"
  local inputs=(
    "${SCRIPT_DIR}/bases/firecracker-v1.18.0-microvm-kernel-ci-${ARCH}-6.18.config"
    "${SCRIPT_DIR}/bases/firecracker-v1.18.0-ci.config"
    "${SCRIPT_DIR}/zeish.fragment"
  )
  if [[ -f "${SCRIPT_DIR}/zeish-${ARCH}.fragment" ]]; then
    inputs+=("${SCRIPT_DIR}/zeish-${ARCH}.fragment")
  fi
  if [[ "${flavor}" == "cloud-hypervisor" ]]; then
    inputs+=("${SCRIPT_DIR}/cloud-hypervisor.fragment")
    if [[ -f "${SCRIPT_DIR}/cloud-hypervisor-${ARCH}.fragment" ]]; then
      inputs+=("${SCRIPT_DIR}/cloud-hypervisor-${ARCH}.fragment")
    fi
  fi
  rm -f .config
  ./scripts/kconfig/merge_config.sh -m -r "${inputs[@]}" >/dev/null
  make "${make_args[@]}" olddefconfig
  local frag
  for frag in "${inputs[@]:2}"; do
    check_fragment_honoured .config "${frag}"
  done
}

# olddefconfig silently drops a requested symbol whose dependencies are unmet.
# Every line of the fragment must survive into the resolved config.
check_fragment_honoured() {
  local cfg="$1" frag="$2" line opt val bad=0
  while IFS= read -r line; do
    if [[ "${line}" =~ ^(CONFIG_[A-Z0-9_]+)=(.*)$ ]]; then
      opt="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
      grep -qxF "${opt}=${val}" "${cfg}" || { echo "fragment not honoured: ${opt}=${val} (unmet dependency?)" >&2; bad=1; }
    elif [[ "${line}" =~ ^#\ (CONFIG_[A-Z0-9_]+)\ is\ not\ set$ ]]; then
      opt="${BASH_REMATCH[1]}"
      if grep -qE "^${opt}=[ym]$" "${cfg}"; then echo "fragment not honoured: ${opt} must be off but something selects it" >&2; bad=1; fi
    fi
  done < "${frag}"
  [[ "${bad}" == 0 ]] || exit 1
}

normalize() { grep -v -E '^(#|$)' "$1" | sort; grep -E '^# CONFIG_.* is not set$' "$1" | sort; }

update_configs() {
  checkout_kernel
  local f out
  for f in firecracker cloud-hypervisor; do
    resolve_config "${f}"
    out="$(config_path "${f}")"
    cp .config "${out}"
    echo "Wrote ${out}"
  done
}

require_enabled() { grep -q "^$2=y$" "$1" || { echo "Missing required config: $2=y" >&2; exit 1; }; }
require_disabled() { if grep -q "^$2=[ym]$" "$1"; then echo "Forbidden config enabled: $2" >&2; exit 1; fi; }

build_kernel() {
  checkout_kernel
  cp "${CONFIG_PATH}" .config
  make "${make_args[@]}" olddefconfig
  # The checked-in config must already be a fixed point of olddefconfig for
  # this exact kernel; otherwise someone edited it by hand or changed the pin
  # without --update-configs.
  if ! diff -q <(normalize "${CONFIG_PATH}") <(normalize .config) >/dev/null; then
    echo "Checked-in config is not olddefconfig-stable for ${KERNEL_VERSION}; run ./build.sh --update-configs" >&2
    diff <(normalize "${CONFIG_PATH}") <(normalize .config) | head -40 >&2 || true
    exit 1
  fi
  for opt in CONFIG_EFI_PARTITION CONFIG_VIRTIO_BLK CONFIG_PCI CONFIG_BLK_DEV_INITRD CONFIG_OVERLAY_FS \
             CONFIG_VSOCKETS CONFIG_VIRTIO_VSOCKETS CONFIG_VIRTIO_BALLOON CONFIG_VIRTIO_MEM CONFIG_USERFAULTFD \
             CONFIG_VMGENID CONFIG_IPV6 CONFIG_NF_TABLES CONFIG_STACKPROTECTOR_STRONG CONFIG_RANDOMIZE_BASE \
             CONFIG_STRICT_KERNEL_RWX CONFIG_HARDENED_USERCOPY CONFIG_INIT_ON_ALLOC_DEFAULT_ON \
             CONFIG_SLAB_FREELIST_HARDENED CONFIG_SLAB_FREELIST_RANDOM; do
    require_enabled .config "${opt}"
  done
  require_disabled .config CONFIG_MODULES

  local ktarget kimage name prefix
  if [[ "${ARCH}" == "aarch64" ]]; then
    ktarget=Image
    kimage=arch/arm64/boot/Image
    if [[ "${FLAVOR}" == "firecracker" ]]; then
      prefix=vmlinux
    else
      prefix=cloud-hypervisor-kernel
    fi
  elif [[ "${FLAVOR}" == "firecracker" ]]; then
    ktarget=vmlinux; kimage=vmlinux; prefix=vmlinux
  else
    ktarget=bzImage; kimage=arch/x86/boot/bzImage; prefix=cloud-hypervisor-kernel
  fi
  : "${JOBS:=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)}"
  # Without a repository to look at, the patches do not add "-dirty" to the name
  # that the guest reports.
  GIT_DIR=/dev/null make -j "${JOBS}" "${make_args[@]}" "${ktarget}"
  [[ -f "${kimage}" ]] || { echo "build did not produce ${kimage}" >&2; exit 1; }

  local sha
  sha="$(sha256sum "${kimage}" | awk '{print $1}')"
  name="${prefix}-${ARCH}-${KERNEL_VERSION}-${sha}"
  cp "${kimage}" "${DIST_DIR}/${name}"
  cp .config "${DIST_DIR}/${name}.config"
  tar -C "${DIST_DIR}" -czf "${DIST_DIR}/${name}.tar.gz" "${name}" "${name}.config"
  echo "Built: ${DIST_DIR}/${name}.tar.gz"
}

if [[ "${INSIDE_DOCKER:-0}" == "1" ]]; then
  install_deps
fi
setup_make_args

if [[ "${UPDATE_CONFIGS}" == "1" ]]; then
  update_configs
else
  build_kernel
fi
