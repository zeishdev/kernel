import pathlib
import re
import subprocess
import unittest

HERE = pathlib.Path(__file__).parent
BUILD_SH = (HERE / "build.sh").read_text()
FRAGMENT = (HERE / "zeish.fragment").read_text()

CONFIGS = {
    "firecracker": HERE / "microvm-kernel-ci-x86_64-6.18.config",
    "cloud-hypervisor": HERE / "cloud-hypervisor-x86_64-6.18.config",
}

# Guest ABI every Zeish kernel must keep, whichever VMM boots it.
REQUIRED = (
    # template bundle overflow disks are GPT partitions mounted by initd
    "CONFIG_EFI_PARTITION", "CONFIG_VIRTIO_BLK", "CONFIG_BLK_DEV_INITRD",
    # device + memory contract
    "CONFIG_PCI", "CONFIG_VIRTIO_PCI", "CONFIG_VSOCKETS", "CONFIG_VIRTIO_VSOCKETS",
    "CONFIG_VIRTIO_BALLOON", "CONFIG_VIRTIO_MEM", "CONFIG_VIRTIO_PMEM",
    "CONFIG_BLK_DEV_PMEM", "CONFIG_MEMORY_HOTPLUG", "CONFIG_USERFAULTFD",
    "CONFIG_HW_RANDOM_VIRTIO",
    # Cloud Hypervisor v54+ VM Generation ID (H2): reseed RNG after restore/clone
    "CONFIG_VMGENID",
    # filesystems
    "CONFIG_OVERLAY_FS", "CONFIG_FUSE_FS", "CONFIG_EXT4_FS", "CONFIG_SQUASHFS",
    # networking: IPv6 mesh, docker-in-guest, nftables
    "CONFIG_IPV6", "CONFIG_NET_NS", "CONFIG_VETH", "CONFIG_BRIDGE", "CONFIG_TUN",
    "CONFIG_NF_CONNTRACK", "CONFIG_NF_NAT", "CONFIG_NF_TABLES", "CONFIG_NFT_CT",
    "CONFIG_NFT_NAT", "CONFIG_NFT_MASQ", "CONFIG_NFT_COMPAT", "CONFIG_IP_NF_IPTABLES",
    "CONFIG_IP_NF_NAT", "CONFIG_IP_NF_RAW", "CONFIG_IP6_NF_IPTABLES",
    # containers in the guest
    "CONFIG_NAMESPACES", "CONFIG_USER_NS", "CONFIG_CGROUPS", "CONFIG_MEMCG",
    "CONFIG_SECCOMP_FILTER", "CONFIG_BPF_SYSCALL",
    # hardening
    "CONFIG_STACKPROTECTOR_STRONG", "CONFIG_RANDOMIZE_BASE", "CONFIG_RANDOMIZE_MEMORY",
    "CONFIG_STRICT_KERNEL_RWX", "CONFIG_VMAP_STACK", "CONFIG_FORTIFY_SOURCE",
    "CONFIG_HARDENED_USERCOPY", "CONFIG_INIT_ON_ALLOC_DEFAULT_ON",
    "CONFIG_SLAB_FREELIST_RANDOM", "CONFIG_SLAB_FREELIST_HARDENED",
    "CONFIG_SHUFFLE_PAGE_ALLOCATOR", "CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT",
)

# Must stay off: attack surface a microVM guest never needs.
FORBIDDEN = (
    "CONFIG_MODULES", "CONFIG_DEVMEM", "CONFIG_PROC_KCORE", "CONFIG_KEXEC",
    "CONFIG_HIBERNATION", "CONFIG_DEBUG_FS", "CONFIG_USB_SUPPORT", "CONFIG_DRM",
    "CONFIG_SOUND", "CONFIG_BT", "CONFIG_WIRELESS",
)


def enabled(text, option):
    return re.search(rf"^{option}=[ym]$", text, re.M) is not None


class GuestKernelConfigTest(unittest.TestCase):
    def test_required_options(self):
        for flavor, path in CONFIGS.items():
            text = path.read_text()
            for option in REQUIRED:
                with self.subTest(flavor=flavor, option=option):
                    self.assertTrue(enabled(text, option), f"{option} not enabled in {path.name}")

    def test_forbidden_options(self):
        for flavor, path in CONFIGS.items():
            text = path.read_text()
            for option in FORBIDDEN:
                with self.subTest(flavor=flavor, option=option):
                    self.assertFalse(enabled(text, option), f"{option} enabled in {path.name}")

    def test_cloud_hypervisor_is_superset_of_firecracker(self):
        # One guest ABI for every workload: the CH kernel only adds options.
        fc = {m.group(0) for m in re.finditer(r"^CONFIG_\w+=[ym]$", CONFIGS["firecracker"].read_text(), re.M)}
        ch = {m.group(0) for m in re.finditer(r"^CONFIG_\w+=[ym]$", CONFIGS["cloud-hypervisor"].read_text(), re.M)}
        # Values that legitimately differ by VMM or by version string.
        ignore = {"CONFIG_MHP_DEFAULT_ONLINE_TYPE_OFFLINE=y"}
        self.assertEqual(sorted((fc - ch) - ignore), [])

    def test_cloud_hypervisor_device_model(self):
        text = CONFIGS["cloud-hypervisor"].read_text()
        for option in ("CONFIG_ACPI_HOTPLUG_MEMORY", "CONFIG_HOTPLUG_PCI_ACPI", "CONFIG_ACPI_BUTTON",
                       "CONFIG_FW_CFG_SYSFS", "CONFIG_VIRTIO_IOMMU", "CONFIG_PVPANIC_PCI",
                       "CONFIG_MHP_DEFAULT_ONLINE_TYPE_ONLINE_AUTO"):
            with self.subTest(option=option):
                self.assertTrue(enabled(text, option))

    def test_core_drivers_are_built_in(self):
        # No modules and no initramfs module loading: boot-critical drivers
        # must be =y, not =m.
        for flavor, path in CONFIGS.items():
            text = path.read_text()
            for option in ("CONFIG_VIRTIO_BLK", "CONFIG_VIRTIO_NET", "CONFIG_VIRTIO_VSOCKETS",
                           "CONFIG_EFI_PARTITION", "CONFIG_OVERLAY_FS", "CONFIG_EXT4_FS"):
                with self.subTest(flavor=flavor, option=option):
                    self.assertRegex(text, re.compile(rf"^{option}=y$", re.M), f"{option} must be built in")

    def test_configs_target_the_pinned_kernel_line(self):
        version = re.search(r'^: "\$\{KERNEL_VERSION:=v(\d+\.\d+)\.\d+\}"', BUILD_SH, re.M)
        self.assertIsNotNone(version, "KERNEL_VERSION pin not found in build.sh")
        for flavor, path in CONFIGS.items():
            with self.subTest(flavor=flavor):
                self.assertIn(f"Linux/x86 {version.group(1)}.", path.read_text().split("\n", 4)[2])

    def test_pin_is_a_point_release_with_commit(self):
        m = re.search(r'^: "\$\{KERNEL_VERSION:=(v\d+\.\d+\.\d+)\}"', BUILD_SH, re.M)
        self.assertIsNotNone(m, "KERNEL_VERSION must be a vX.Y.Z point release")
        self.assertRegex(BUILD_SH, re.compile(r'^: "\$\{KERNEL_COMMIT:=[0-9a-f]{40}\}"', re.M))

    def test_fragment_forces_what_the_tests_require(self):
        # Every required option must be set by the fragment itself, so a base
        # config bump cannot silently drop it.
        for option in REQUIRED:
            with self.subTest(option=option):
                self.assertRegex(FRAGMENT, re.compile(rf"^{option}=y$", re.M), f"{option} missing from zeish.fragment")

    def test_modules_stay_off_in_fragment(self):
        self.assertIn("# CONFIG_MODULES is not set", FRAGMENT)

    def test_build_script_syntax(self):
        subprocess.run(["bash", "-n", str(HERE / "build.sh")], check=True)


if __name__ == "__main__":
    unittest.main()
