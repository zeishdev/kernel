# Firecracker kernel experiment

Status: experimental. Updated 2026-09-08. This report records builds and
direct boot observations; it does not recommend changing the production
kernel.

## Reproduction

The deployed control kernel was fetched read-only from `/images/kernel` on the
benchmark worker. Its config SHA256 is
`e9d4a0b613ba7c1393347f7d46d90b0bb60366ba895766bb123236efc11f7674`; its
embedded version is `Linux 6.1.0-zeish+`, built with GCC 13.3 and binutils
2.42. The build used Linux commit
`830b3c68c1fb1e9176028d02ef86f3cf76aa2476` (`Linux 6.1`), matching the
deployed kernel's reported version. The deployed source provenance was not
verified.
The container ran on an arm64 host with the x86_64 cross compiler:

```text
x86_64-linux-gnu-gcc 13.3.0
GNU binutils 2.42
```

The config has `CONFIG_ACPI=y`, `CONFIG_PCI=y`, and
`CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y`. The experiment script requires this
fetched config through `BASE_CONFIG`, then creates a temporary ACPI candidate
with only `CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=n`:

```bash
BASE_CONFIG=/path/to/vmlinux.config VERSION=v6.1 \
  experiments/build-firecracker-variants.sh
```

The separately built ACPI candidate changes only:

```text
CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y -> not set
```

`CONFIG_ACPI=y`, `CONFIG_PCI=y`, and `CONFIG_X86_MPPARSE` disabled are retained
in that candidate.

## Artifacts

All hashes are SHA256 of the uncompressed `vmlinux` ELF:

| Variant | Artifact hash |
| --- | --- |
| rebuilt deployed-config v6.1 baseline | `5e5133ee54f310e86aa62fcd37a352598ca88bc3c8da189972e212e1aec24a3d` |
| rebuilt deployed-config v6.1 ACPI candidate | `e5d4a0ce099a798d1adf54e763e7a2edda4d498438028f82c7cbde74420d0c81` |
| v6.12.8 migrated CI config | `18b05504039b5838d9b5467ff2081c239935760647ef43b6fd0966321adebc22` |
| v6.12.8 no optional features | `92b680f96105c006b1bae5dcc2b7c9d64f138447a122598111dfc3f8ca8a8ae1` |
| v6.12.8 ACPI candidate | `ca95740a9c0cf13401b5a36ca90445de0fcfaa4489b67b90d8ec8be03d9a6122` |

The v6.12 builds used a non-deployed CI config and are retained only as
exploratory controls. They must not be compared with the deployed kernel as a
production upgrade candidate.

The v6.1 rebuild consumed the exact deployed config as input, but its resolved
`.config` is not byte-identical: cross-build capability checks left
`CONFIG_CC_CAN_LINK` and `CONFIG_CC_CAN_LINK_STATIC` unset, which consequently
dropped `CONFIG_BPFILTER_UMH`. The reason those capability checks differed was
not verified. The rebuilt hashes below therefore identify controlled build
artifacts, not an exact reproduction of the deployed binary.

## Direct boot observation

Using the direct boot-to-listener harness, ten interleaved runs measured:

| Kernel | Median | Range | Median serial bytes |
| --- | ---: | ---: | ---: |
| deployed Linux 6.1 | 1132 ms | 1122-1157 ms | 5364 |
| Linux 6.12 base | 1245.5 ms | 1226-1376 ms | 5317 |
| Linux 6.12 ACPI | 1221.5 ms | 1197-1763 ms | 4907 |
| Linux 6.12 without optional subsystems | 1248.5 ms | 1223-1259 ms | 5334 |

The v6.12 ACPI candidate reduced serial output but did not improve readiness
and had a large outlier. These measurements use temporary Firecracker VMs
without machined's production network namespace, MMDS, or authentication.

The v6.1 ACPI rebuild was performed incrementally from the baseline source.
The following command path was executed in the isolated Docker build
container; the wrapper script is the repeatable two-worktree form for hosts
with the cross compiler installed:

```bash
cd /workspace/.work/current/linux-firecracker
./scripts/config --disable VIRTIO_MMIO_CMDLINE_DEVICES
make ARCH=x86 CROSS_COMPILE=x86_64-linux-gnu- olddefconfig
make -j8 ARCH=x86 CROSS_COMPILE=x86_64-linux-gnu- vmlinux
```

The final interleaved v6.1 direct harness run measured the deployed binary at
1160.5 ms median (1137-1181 ms) and the rebuilt baseline at 1146.5 ms
(1127-1164 ms). A separate paired run measured the rebuilt baseline at
1155.5 ms (1142-1340 ms) and the ACPI candidate at 1138.5 ms (1119-1161 ms),
about 17 ms or 1.5 percent lower for the listener marker. All runs booted
successfully. This is a bounded listener-only result, not proof of an
improvement at the authenticated production readiness boundary; see the
companion measurements in `zeishdev/compute#141`. No default rollout or
snapshot compatibility claim follows from it.

## x86_64 MMIO resource collision

A 2026-12-10 worker serial capture with Firecracker v1.18.0 and
`console=ttyS0` recorded both of these messages for the command-line device:

```text
virtio-mmio virtio-mmio.0: error -EBUSY: can't request region for resource [mem 0xc0001000-0xc0001fff]
virtio-mmio virtio-mmio.0: probe with driver virtio-mmio failed with error -16
```

The capture repeats the pair for devices 0 through 10, with 4 KiB
ranges starting at 0xc0001000 and ending at 0xc000bfff.

[Firecracker v1.18.0 MMIO registration](https://github.com/firecracker-microvm/firecracker/blob/eaf83bb718a559d324613d566eaf776b31a62340/src/vmm/src/device_manager/mmio.rs#L249-L292)
passes the same address, length and GSI to the kernel command line and
to the ACPI DSDT. The ACPI device uses hardware ID `LNRO0005`.
[Linux v6.1's VirtIO MMIO driver](https://github.com/torvalds/linux/blob/830b3c68c1fb1e9176028d02ef86f3cf76aa2476/drivers/virtio/virtio_mmio.c#L686-L835)
matches ACPI platform devices and, with the legacy option enabled, creates
another platform device for each `virtio_mmio.device=` argument. Both
probe through `devm_platform_ioremap_resource`. The
[resource request](https://github.com/torvalds/linux/blob/830b3c68c1fb1e9176028d02ef86f3cf76aa2476/lib/devres.c#L145-L156)
returns `-EBUSY` for the second claim on the same address range. This
occurs even with `pci=off` because both paths use MMIO.

The ACPI candidate disables `CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES` and
keeps `CONFIG_ACPI=y` and `CONFIG_VIRTIO_MMIO=y`. Use it only with a
Firecracker configuration that supplies ACPI MMIO devices. The locally
retained v6.1 resolved configs differ by just this switch. The build
recipe now verifies both expected settings after Kconfig resolves them.

The September direct boot comparison held the console setup fixed
(`quiet` and `console=ttyS0` in the
[benchmark harness](https://github.com/zeishdev/compute/pull/141)).
Its published metric is time to the listener. Capture both serial logs
with identical boot arguments and device layout to confirm the December
error count falls from 22 lines to zero on the target worker. Also check
guest storage, networking and vsock, plus snapshot/restore and Docker
bridge networking before promoting the kernel.
