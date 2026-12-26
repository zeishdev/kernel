# Zeish Kernel Builder

This repo is the canonical builder and publisher of Zeish's x86_64 and aarch64 guest kernels. It mirrors
`infrastructure/kernel` in the compute repo (compute PR 187 holds the CVE report, `CVES.md`);
keep the two in sync.

Builds the guest kernel for both VMMs and both architectures (`ARCH=x86_64|aarch64`) from **one pinned upstream
stable release** (`KERNEL_VERSION` / `KERNEL_COMMIT` in `build.sh`, currently
`v6.18.66`, the newest 6.18 LTS point release when this was written).

| Flavor | Booted by | Artifact | Installed at |
| --- | --- | --- | --- |
| `firecracker` | Firecracker (direct boot) | `vmlinux-<arch>-<ver>-<sha256>.tar.gz` (`vmlinux` on x86_64, arm64 `Image` on aarch64) | `/images/kernel/vmlinux` |
| `cloud-hypervisor` | Cloud Hypervisor | `cloud-hypervisor-kernel-<arch>-<ver>-<sha256>.tar.gz` (`bzImage` on x86_64, arm64 `Image` on aarch64) | `/images/cloud-hypervisor/kernel` |

Nodes fetch the artifacts with `scripts/install_node_artifacts.sh`
(`KERNEL_RELEASE_TAG`, published per arch as `kernel-<arch>.tar.gz` and
`cloud-hypervisor-kernel-<arch>.tar.gz`). These are host-build inputs, not
runtime node configuration.

## Files

| File | Purpose |
| --- | --- |
| `build.sh` | Pinned, reproducible build (Docker by default) and config regeneration |
| `microvm-kernel-ci-<arch>-6.18.config` | Resolved Firecracker config (checked in, `olddefconfig`-stable) |
| `cloud-hypervisor-<arch>-6.18.config` | Resolved Cloud Hypervisor config (Firecracker config + CH device model) |
| `zeish.fragment` | Our deltas over the upstream base, shared by both arches: device contract, networking, EROFS, hardening |
| `zeish-x86_64.fragment` | x86-only deltas |
| `cloud-hypervisor.fragment` | CH-only additions shared by both arches (fw_cfg, virtio-iommu, pvpanic) |
| `cloud-hypervisor-x86_64.fragment` | CH x86 additions (ACPI memory and PCI hotplug) |
| `cloud-hypervisor-aarch64.fragment` | CH arm64 additions: PL011 console (`ttyAMA0`), ACPI, PCIe host, PL061 GPIO power button, PL031 RTC |
| `bases/` | Verbatim Firecracker v1.18.0 inputs |
| `patches/` | Our changes to the kernel source, applied in order by `build.sh` |
| `CVES.md`, `cve-fixed-*.txt` | CVE delta of the move, from kernel.org CNA data |
| `test_config.py` | Static checks on the resolved configs and the pin (`python3 test_config.py`) |

`bases/` holds Firecracker v1.18.0 `resources/guest_configs/` (the 6.18 microvm
config plus `ci.config`). Resolved config = base, then `ci.config`, then
`zeish.fragment` (then `cloud-hypervisor.fragment` for CH; later wins), then
`make olddefconfig`. `cloud-hypervisor.fragment` was derived from
`ch_defconfig` of `cloud-hypervisor/linux` `ch-6.16.9`; `ch_defconfig` itself is
not the base because it lacks much of the guest ABI (nftables/NAT, bridge,
IA32 emulation, XFS, policy routing, ...).

## Source patches

Our workers are virtual machines themselves, so each exit of a guest to its VMM is
slow, and a Cloud Hypervisor guest made thousands of them before `init` ran. The
patches in `patches/` take away exits that serve no purpose:

| Patch | Exits saved at each start |
| --- | --- |
| `0001` | 256: no search for Xen in a kernel without Xen support |
| `0002` | 255: the console queue is announced once, not once per buffer |
| `0003` | about 90 per virtio device: its PCI capabilities are read once |

They change nothing for a guest that already runs. When a version bump makes one fail
to apply, move it to the new source or delete it if upstream has the same change.

## Build

```bash
cd infrastructure/kernel
FLAVOR=firecracker       ./build.sh   # -> dist/vmlinux-x86_64-v6.18.66-<sha>.tar.gz
FLAVOR=cloud-hypervisor  ./build.sh   # -> dist/cloud-hypervisor-kernel-x86_64-v6.18.66-<sha>.tar.gz
ARCH=aarch64 FLAVOR=firecracker      ./build.sh
ARCH=aarch64 FLAVOR=cloud-hypervisor ./build.sh
```

The build fetches the tag, **fails if the tag does not resolve to
`KERNEL_COMMIT`**, fails if the checked-in config is not a fixed point of
`olddefconfig` for that tree, asserts the required options, then builds.
`KBUILD_BUILD_*` are pinned so the same inputs give the same bytes. On an
Apple-silicon Mac an x86_64 build cross-compiles inside an arm64 container, and an
aarch64 build is native. The resolved configs record the compiler version string, so
regenerate each arch natively (`DOCKER_DEFAULT_PLATFORM=linux/amd64` for x86_64, with
`ARCH=x86_64 ./build.sh --update-configs`); CI builds each arch on a native runner and
fails on a config that is not a fixed point there.

Nothing is uploaded; publishing a release is a separate, reviewed step.

## Bumping the kernel

1. Pick a stable **point release** (`vX.Y.Z`) of an LTS line both VMMs support
   as a guest. Bare `v6.1` resolves to 6.1.0 and is rejected by `build.sh`.
2. Update `KERNEL_VERSION` and `KERNEL_COMMIT` (`git ls-remote <repo> 'refs/tags/vX.Y.Z^{}'`).
3. `./build.sh --update-configs`, review the diff, `python3 test_config.py`.
4. Build both flavors and boot-test on a KVM host (below).
5. Bump `RELEASE_REV` only to republish the same kernel with a config change; a push to
   `trunk` publishes `kernel-<version>-r<RELEASE_REV>` exactly once (the workflow skips an
   existing tag) with `SHA256SUMS`. Then bump `KERNEL_RELEASE_TAG` in the compute repo
   (`scripts/install_node_artifacts.sh`, `scripts/stage_node_artifacts.sh`,
   `components/machined/scripts/test-firecracker.sh`, `tools/devvm/*`; both `KERNEL_RELEASE_TAG` and `KERNEL_RELEASE_TAG_AARCH64`). Each release
   ships x86_64 and aarch64 assets.

Host requirement: Cloud Hypervisor v55.0 needs a **host** kernel >= 6.8. That is a host
matter, not a guest-kernel one, but check it before rolling a CH v55 + 6.18 guest set.

## Why 6.18

- Firecracker v1.18.0 (`docs/kernel-policy.md`) validates guest kernels 5.10,
  6.1 and 6.18. 6.1's minimum support window ended 2026-09-02; 6.18 runs to
  2028-06-01 at minimum and is the line Firecracker CI exercises.
- Cloud Hypervisor v55.0 publishes no guest LTS line of its own; its
  `cloud-hypervisor/linux` fork only carries `ch-6.12.8`, `ch-6.16.9` and
  `ch-7.2.8` branches (a 6.12.8 base, ~110 stable releases stale, was what we
  were building). The fork contributes a defconfig, not required source
  patches, so we build the same stable tree plus `patches/` for both VMMs and one CVE
  stream to track.
- `CONFIG_VMGENID` (VM Generation ID, used by Cloud Hypervisor v54+ to reseed
  the guest RNG after a snapshot restore) is in-tree and forced on in both
  flavors.

## Hardening decisions

Kept or forced on: `STACKPROTECTOR_STRONG`, `RANDOMIZE_BASE/MEMORY`,
`STRICT_KERNEL_RWX`, `VMAP_STACK`, `FORTIFY_SOURCE`, `HARDENED_USERCOPY`,
`INIT_ON_ALLOC_DEFAULT_ON`, `SLAB_FREELIST_RANDOM/HARDENED`,
`SHUFFLE_PAGE_ALLOCATOR`, `RANDOMIZE_KSTACK_OFFSET_DEFAULT`, `STRICT_DEVMEM`,
all x86 speculative-execution mitigations from the Firecracker base.

Forced off: loadable modules (everything boot-critical is built in),
`/dev/mem`, `/proc/kcore`, kexec, hibernation, debugfs, USB, DRM, sound,
wireless, Bluetooth, NVMe.

Declined (with reason):

| Option | Why not |
| --- | --- |
| `INIT_ON_FREE_DEFAULT_ON` | 5-8% cost on allocation-heavy sandbox workloads; `INIT_ON_ALLOC` already stops uninitialized-use leaks. |
| `SECURITY_YAMA` ptrace scope | Sandboxes run debuggers/`strace`; the tenant is root in its own VM, the guest boundary is the VMM. |
| `LEGACY_VSYSCALL_NONE` | Breaks old static binaries/glibc in user images (`XONLY` kept). |
| `IO_URING=n` | Runtimes (libuv, tokio) use it; restrict with `kernel.io_uring_disabled` per image if wanted. |
| `RANDSTRUCT`, `KFENCE`, `UBSAN_BOUNDS` | Need plugin toolchain / measurable cost; candidates for a later pass. |
| `SECURITY_DMESG_RESTRICT` | Breaks unprivileged `dmesg` users in images. |
| CFI / shadow stacks | Clang-only / not supported by this toolchain. |

## Boot-test runbook

`test_config.py` and the container cross-build are static checks. The boot test
needs `/dev/kvm` (nested KVM is enough) and is run per VMM with
`boot-smoke.sh`, which uses a private temp dir only: it does not install
anything under `/images`, does not touch machined, and leaves the host's live
kernels and VMM pins alone.

Pinned inputs (do not float): Firecracker **v1.18.0**, Cloud Hypervisor
**v55.0** (host kernel **>= 6.8**; the script refuses to run CH on an older host),
kernels from release `kernel-v6.18.66-r1` (`kernel-x86_64.tar.gz`,
`cloud-hypervisor-kernel-x86_64.tar.gz`, `SHA256SUMS`), initrd the current
`/images/init/initrd.cpio`.

```bash
D=$(mktemp -d) && cd "$D"
REL=https://github.com/zeishdev/kernel/releases/download/kernel-v6.18.66-r1
curl -fsSLO $REL/SHA256SUMS
curl -fsSLO $REL/kernel-x86_64.tar.gz && curl -fsSLO $REL/cloud-hypervisor-kernel-x86_64.tar.gz
sha256sum -c --ignore-missing SHA256SUMS
mkdir fc ch && tar -xzf kernel-x86_64.tar.gz -C fc && tar -xzf cloud-hypervisor-kernel-x86_64.tar.gz -C ch
# VMM binaries from their release pages into ./bin (verify upstream checksums).
FC_KERNEL=$(ls fc/vmlinux-* | grep -v '\.config$')
CH_KERNEL=$(ls ch/cloud-hypervisor-kernel-* | grep -v '\.config$')
infrastructure/kernel/boot-smoke.sh --vmm firecracker       --vmm-bin ./bin/firecracker       --kernel "$FC_KERNEL" --initrd /images/init/initrd.cpio
infrastructure/kernel/boot-smoke.sh --vmm cloud-hypervisor  --vmm-bin ./bin/cloud-hypervisor  --kernel "$CH_KERNEL" --initrd /images/init/initrd.cpio
```

Expected: `PASS` for both (kernel banner `Linux version 6.18.66-zeish`,
`Run /init as init process`). Footprint: 1 vCPU, 256 MiB, under a minute each,
run serially. Rollback: none needed (temp dir; `rm -rf "$D"`). Before the
kernel replaces the fleet's `/images/kernel/vmlinux` run the guest-contract
tier: install under a scratch path, boot through machined
(`tools/benchmarks/microvm_vsock_e2e.py --vmm-kind both --count 1`), then check
vsock, balloon, virtio-mem hotplug, uffd restore, overlayfs, nftables/iptables,
IPv6 fdaa::/16, GPT overflow disk, and on CH `dmesg | grep -i vmgenid` after a
snapshot restore. Local KVM: none available to the author (Apple-silicon Mac),
so none of this has been run.
