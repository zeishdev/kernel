#!/usr/bin/env bash
# Direct-boot smoke for a Zeish guest kernel under Firecracker or Cloud
# Hypervisor. Needs /dev/kvm. Touches nothing outside a private temp dir: it
# does not install the kernel under /images and does not talk to machined.
#
#   ./boot-smoke.sh --vmm firecracker --vmm-bin /opt/fc/firecracker \
#       --kernel ./vmlinux-x86_64-v6.18.66-<sha> --initrd /images/init/initrd.cpio
#   ./boot-smoke.sh --vmm cloud-hypervisor --vmm-bin /opt/ch/cloud-hypervisor \
#       --kernel ./cloud-hypervisor-kernel-x86_64-v6.18.66-<sha> --initrd ...
#
# Pass criteria (serial console): kernel banner with the expected release,
# "Run /init as init process" (initramfs unpacked and handed over). Any
# "Kernel panic" / "BUG:" / "Oops" is reported; with --strict it fails the run.
set -euo pipefail

VMM="" VMM_BIN="" KERNEL="" INITRD="" EXPECT_RELEASE="6.18.66" TIMEOUT=30 STRICT=0
SKIP_HOST_CHECK=0 MEM_MIB=256 VCPUS=1

usage() { sed -n '2,13p' "$0"; exit "${1:-0}"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --vmm) VMM="$2"; shift ;;
    --vmm-bin) VMM_BIN="$2"; shift ;;
    --kernel) KERNEL="$2"; shift ;;
    --initrd) INITRD="$2"; shift ;;
    --expect-release) EXPECT_RELEASE="$2"; shift ;;
    --timeout) TIMEOUT="$2"; shift ;;
    --strict) STRICT=1 ;;
    --skip-host-check) SKIP_HOST_CHECK=1 ;;
    -h|--help) usage 0 ;;
    *) echo "unknown flag: $1" >&2; usage 1 ;;
  esac
  shift
done
[[ "${VMM}" == firecracker || "${VMM}" == cloud-hypervisor ]] || { echo "--vmm firecracker|cloud-hypervisor required" >&2; exit 2; }
for f in "${VMM_BIN}" "${KERNEL}" "${INITRD}"; do [[ -f "${f}" ]] || { echo "missing file: '${f}'" >&2; exit 2; }; done
[[ -r /dev/kvm && -w /dev/kvm ]] || { echo "/dev/kvm not usable by $(id -un)" >&2; exit 2; }

host_kernel="$(uname -r)"
echo "host kernel: ${host_kernel}"
if [[ "${VMM}" == cloud-hypervisor && "${SKIP_HOST_CHECK}" == 0 ]]; then
  # Cloud Hypervisor v55 needs a host kernel >= 6.8.
  IFS=. read -r hmaj hmin _ <<<"${host_kernel%%-*}"
  if (( hmaj < 6 || (hmaj == 6 && hmin < 8) )); then
    echo "host kernel ${host_kernel} < 6.8: Cloud Hypervisor v55 is not supported here (use --skip-host-check to try anyway)" >&2
    exit 3
  fi
fi

work="$(mktemp -d /tmp/zeish-kernel-smoke.XXXXXX)"
serial="${work}/serial.log"
pid=""
cleanup() {
  [[ -n "${pid}" ]] && kill "${pid}" 2>/dev/null || true
  [[ -n "${pid}" ]] && wait "${pid}" 2>/dev/null || true
  rm -f "${work}/api.sock"
  echo "serial log kept at ${serial}"
}
trap cleanup EXIT

"${VMM_BIN}" --version | head -n1
echo "kernel sha256: $(sha256sum "${KERNEL}" | awk '{print $1}')"
CMDLINE="console=ttyS0 reboot=k panic=1"

case "${VMM}" in
  firecracker)
    "${VMM_BIN}" --api-sock "${work}/api.sock" >"${serial}" 2>&1 &
    pid=$!
    for _ in $(seq 50); do [[ -S "${work}/api.sock" ]] && break; sleep 0.1; done
    put() { curl -fsS --unix-socket "${work}/api.sock" -X PUT -H 'Content-Type: application/json' -d "$2" "http://localhost$1" >/dev/null; }
    put /machine-config "{\"vcpu_count\":${VCPUS},\"mem_size_mib\":${MEM_MIB}}"
    # Same transport as the production driver: MMIO devices, no PCI.
    put /boot-source "{\"kernel_image_path\":\"${KERNEL}\",\"initrd_path\":\"${INITRD}\",\"boot_args\":\"${CMDLINE} pci=off\"}"
    put /actions '{"action_type":"InstanceStart"}'
    ;;
  cloud-hypervisor)
    "${VMM_BIN}" --kernel "${KERNEL}" --initramfs "${INITRD}" --cmdline "${CMDLINE}" \
      --cpus "boot=${VCPUS}" --memory "size=${MEM_MIB}M" \
      --serial "file=${serial}" --console off >"${work}/vmm.log" 2>&1 &
    pid=$!
    ;;
esac

deadline=$((SECONDS + TIMEOUT))
banner=0 init=0
while (( SECONDS < deadline )); do
  grep -q "Linux version ${EXPECT_RELEASE}" "${serial}" 2>/dev/null && banner=1
  grep -q "Run /init as init process" "${serial}" 2>/dev/null && init=1
  (( banner && init )) && break
  kill -0 "${pid}" 2>/dev/null || break
  sleep 1
done

echo "--- serial excerpt ---"
grep -E "Linux version|Command line|vmgenid|virtio|Run /init|Kernel panic|BUG:|Oops" "${serial}" 2>/dev/null | head -20 || true
echo "----------------------"
bad="$(grep -E -c "Kernel panic|BUG:|Oops:" "${serial}" 2>/dev/null || true)"
echo "result: banner=${banner} init=${init} panic_or_bug_lines=${bad}"
[[ "${VMM}" == cloud-hypervisor ]] && tail -n 5 "${work}/vmm.log" || true
if (( banner == 0 || init == 0 )); then echo "FAIL"; exit 1; fi
if (( STRICT && bad > 0 )); then echo "FAIL (strict)"; exit 1; fi
echo "PASS"
