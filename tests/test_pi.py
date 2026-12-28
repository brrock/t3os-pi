"""Tests for full Raspberry Pi support (Pi 3/3+, Zero 2 W, Pi 4/400/CM4, Pi 5/500/CM5):
host SD-card image builder, on-Pi reboot installer, arm64 dev tools, storage,
flasher SD support, and t3os/doctor Raspberry Pi hardware checks.
Run: python3 -m unittest tests/test_pi.py"""

import importlib.machinery
import importlib.util
import lzma
import os
import shutil
import struct
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
STICK = ROOT / "stick"
BOX = STICK / "root"


def load_module(name, path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(name, loader))
    loader.exec_module(module)
    return module


doctor = load_module("t3os_doctor_pi", ROOT / "bin/t3os-doctor")
t3os_cmd = load_module("t3os_cmd_pi", BOX / "usr/local/bin/t3os")


def make_synthetic_pi_img(path: Path, compress_xz: bool = False) -> Path:
    """Create a tiny MBR disk image with a valid FAT16/FAT32 partition 1 at LBA 2048
    containing a stock config.txt, formatted via mformat (no root/loop mounts)."""
    raw = path.with_suffix(".img") if compress_xz else path
    part_lba = 2048
    part_sectors = 16384  # 8 MiB FAT partition
    total_size = (part_lba + part_sectors) * 512
    with open(raw, "wb") as f:
        f.truncate(total_size)
        # Write MBR partition entry 1: type 0x0C (FAT32 LBA), start LBA 2048, size 16384 sectors
        mbr = bytearray(512)
        struct.pack_into("<BBBBBBBBII", mbr, 446, 0x80, 0, 0, 0, 0x0C, 0, 0, 0, part_lba, part_sectors)
        mbr[510:512] = b"\x55\xaa"
        f.seek(0)
        f.write(mbr)
    env = {**os.environ, "MTOOLS_SKIP_CHECK": "1"}
    spec = f"{raw}@@{part_lba * 512}"
    subprocess.run(["mformat", "-i", spec, "-F", "-v", "system-boot", "::"], check=True, env=env, capture_output=True)
    cfg = raw.parent / "stock-config.txt"
    cfg.write_text("[all]\narm_64bit=1\n")
    subprocess.run(["mcopy", "-i", spec, str(cfg), "::/config.txt"], check=True, env=env, capture_output=True)
    cfg.unlink()
    if compress_xz:
        with open(raw, "rb") as src, lzma.open(path, "wb") as dst:
            shutil.copyfileobj(src, dst)
        raw.unlink()
    return path


@unittest.skipUnless(shutil.which("mcopy") and shutil.which("mformat"), "needs mtools")
class PiImageBuilderTests(unittest.TestCase):
    def build_pi(self, compress_xz=False, **extra_env):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp).resolve()
            base_img = make_synthetic_pi_img(tmp / ("base.img.xz" if compress_xz else "base.img"), compress_xz=compress_xz)
            out_img = tmp / "out.img"
            keys = tmp / "id.pub"
            keys.write_text("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey pi@host\n")
            wifi_pw = tmp / "wifi"
            wifi_pw.write_text("supersecret123\n")
            env = {
                "PATH": os.environ["PATH"],
                "HOME": str(tmp),
                "T3OS_HOME": str(tmp / "keys"),
                "T3OS_USER": "piagent",
                "T3OS_NAME": "Pi Agent",
                "T3OS_HOSTNAME": "pi5-lab",
                "T3OS_TIMEZONE": "UTC",
                "SSH_KEYS_FILE": str(keys),
                "WIFI_SSID": "Lab Wi-Fi",
                "WIFI_PASS_FILE": str(wifi_pw),
                "WIFI_COUNTRY": "US",
                "BASE_PI_IMG": str(base_img),
                "OUT_IMG": str(out_img),
                **extra_env,
            }
            result = subprocess.run([str(STICK / "build-pi.sh")], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(out_img.is_file())

            # Inspect injected files from FAT32 partition 1 via mcopy.
            mtools_env = {**os.environ, "MTOOLS_SKIP_CHECK": "1"}
            spec = f"{out_img}@@{2048 * 512}"
            extracted = tmp / "extracted"
            extracted.mkdir()
            for name in ("user-data", "meta-data", "network-config", "config.txt",
                         "t3os/settings", "t3os/pi-late.sh", "t3os/t3os-root.tar.gz",
                         "t3os/authorized_keys", "t3os/ssh_host_ed25519_key", "t3os/wifi.yaml"):
                dest = extracted / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                subprocess.run(["mcopy", "-i", spec, f"::/{name}", str(dest)], check=True, env=mtools_env, capture_output=True)

            files = {
                name: (extracted / name).read_text(errors="replace")
                for name in ("user-data", "meta-data", "network-config", "config.txt", "t3os/settings", "t3os/wifi.yaml")
            }
            with tarfile.open(extracted / "t3os/t3os-root.tar.gz", "r:gz") as tar:
                files["tar_members"] = tar.getnames()
            return result.stdout, files

    def test_builds_flashable_pi_image_from_xz_with_cloud_init_and_firmware_config(self):
        stdout, files = self.build_pi(compress_xz=True, PI_PCIE_GEN3="1", PI_ENABLE_UART="1")
        self.assertIn("Raspberry Pi (arm64:", stdout)
        self.assertIn("#cloud-config", files["user-data"])
        self.assertIn('name: "piagent"', files["user-data"])
        self.assertIn("pi-late.sh", files["user-data"])
        self.assertIn("instance-id: t3os-", files["meta-data"])
        self.assertIn('regulatory-domain: "US"', files["network-config"])
        self.assertIn('"Lab Wi-Fi":', files["network-config"])
        self.assertIn("dtparam=watchdog=on", files["config.txt"])
        self.assertIn("dtparam=pciex1_gen=3", files["config.txt"])
        self.assertIn("enable_uart=1", files["config.txt"])
        self.assertIn("T3OS_TARGET=pi", files["t3os/settings"])
        self.assertIn("WIFI_COUNTRY=US", files["t3os/settings"])
        self.assertIn("./usr/local/sbin/t3os-firstboot", files["tar_members"])
        self.assertIn("./usr/local/share/t3os/install-linux-user.sh", files["tar_members"])
        self.assertIn("./usr/local/bin/t3os-doctor", files["tar_members"])
        self.assertIn("./usr/local/share/t3os/guide/docs/raspberry-pi.md", files["tar_members"])

    def test_builds_pi_image_with_default_pcie_gen2_and_uncompressed_base(self):
        _, files = self.build_pi(compress_xz=False)
        self.assertIn("dtparam=pciex1", files["config.txt"])
        self.assertNotIn("pciex1_gen=3", files["config.txt"])
        self.assertNotIn("enable_uart=1", files["config.txt"])

    def test_invalid_pi_settings_stop_the_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            keys = Path(tmp, "id.pub")
            keys.write_text("ssh-ed25519 AAAA test\n")
            base_env = {"PATH": os.environ["PATH"], "HOME": tmp, "T3OS_USER": "pi",
                        "T3OS_TIMEZONE": "UTC", "SSH_KEYS_FILE": str(keys)}
            for bad_env, err in (
                ({"T3OS_TARGET": "mips"}, "T3OS_TARGET must be pc or pi"),
                ({"T3OS_TARGET": "pi", "T3OS_DESKTOP": "maybe"}, "T3OS_DESKTOP must be auto, 0, or 1"),
                ({"T3OS_TARGET": "pi", "WIFI_COUNTRY": "usa"}, "WIFI_COUNTRY must be a 2-letter"),
                ({"T3OS_TARGET": "pi", "PI_PCIE_GEN3": "2"}, "PI_PCIE_GEN3 must be 0 or 1"),
            ):
                with self.subTest(bad_env=bad_env):
                    res = subprocess.run([str(STICK / "build.sh")], env={**base_env, **bad_env}, capture_output=True, text=True)
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn(err, res.stderr)


class PiOnDeviceInstallerTests(unittest.TestCase):
    def stage_on_pi(self, model, ram_mib, args=(), extra_env=None, existing_keys=True, netplan=True):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        tmp = Path(td.name).resolve()
        root = tmp / "rootfs"
        for folder in ("etc/ssh", "etc/sudoers.d", "boot/firmware", "home/tester/.ssh"):
            (root / folder).mkdir(parents=True)
        if netplan:
            (root / "etc/netplan").mkdir(parents=True)
        (root / "boot/firmware/config.txt").write_text("[all]\narm_64bit=1\n")
        (root / "etc/passwd").write_text("root:x:0:0:root:/root:/bin/bash\ntester:x:1000:1000:Tester:/home/tester:/bin/bash\n")
        if existing_keys:
            (root / "home/tester/.ssh/authorized_keys").write_text("ssh-ed25519 AAAA existing@pi\n")
        dt_model = tmp / "model"
        dt_model.write_bytes(model.encode() + b"\x00")
        meminfo = tmp / "meminfo"
        meminfo.write_text(f"MemTotal:       {ram_mib * 1024} kB\n")
        os_rel = tmp / "os-release"
        os_rel.write_text('ID=ubuntu\nPRETTY_NAME="Ubuntu 26.04.1 LTS"\n')

        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(tmp),
            "T3OS_ROOT_PREFIX": str(root),
            "T3OS_ARCH_OVERRIDE": "aarch64",
            "T3OS_DT_MODEL": str(dt_model),
            "T3OS_MEMINFO": str(meminfo),
            "T3OS_OS_RELEASE": str(os_rel),
            "T3OS_USER": "tester",
            "T3OS_HOSTNAME": "my-pi",
            **(extra_env or {}),
        }
        result = subprocess.run([str(STICK / "pi-install.sh"), *args], env=env, capture_output=True, text=True)
        return result, root

    def test_stages_across_all_supported_64bit_pi_models_for_reboot_install(self):
        models = (
            ("Raspberry Pi 5 Model B Rev 1.0", 8192, "enabled"),
            ("Raspberry Pi 500 Rev 1.0", 8192, "enabled"),
            ("Raspberry Pi Compute Module 5 Rev 1.0", 4096, "enabled"),
            ("Raspberry Pi 4 Model B Rev 1.5", 4096, "enabled"),
            ("Raspberry Pi 400 Rev 1.0", 4096, "enabled"),
            ("Raspberry Pi 3 Model B Plus Rev 1.3", 1024, "headless"),
            ("Raspberry Pi Zero 2 W Rev 1.0", 512, "headless"),
        )
        for model, ram_mib, expected_screen in models:
            with self.subTest(model=model):
                res, root = self.stage_on_pi(model, ram_mib)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn(model, res.stdout)
                self.assertIn(expected_screen, res.stdout)
                self.assertIn("Run 'sudo reboot' when ready.", res.stdout)
                self.assertTrue((root / "etc/t3os/settings").is_file())
                self.assertIn("T3OS_TARGET=pi", (root / "etc/t3os/settings").read_text())
                self.assertTrue((root / "etc/t3os/build-id").is_file())
                self.assertTrue((root / "var/lib/t3os/history.jsonl").is_file())
                self.assertTrue((root / "etc/sudoers.d/90-t3os").is_file())
                self.assertTrue((root / "etc/ssh/ssh_host_ed25519_key").is_file())
                self.assertFalse((root / "etc/apt/sources.list.d/t3os-kernel.sources").exists())
                self.assertFalse((root / "etc/apt/preferences.d/t3os-kernel").exists())
                self.assertIn("dtparam=watchdog=on", (root / "boot/firmware/config.txt").read_text())
                self.assertIn("dtparam=pciex1", (root / "boot/firmware/config.txt").read_text())
                self.assertTrue((root / "etc/netplan/60-t3os.yaml").is_file())

    def test_dry_run_and_keep_flags_respect_existing_system(self):
        res, root = self.stage_on_pi("Raspberry Pi 5 Model B Rev 1.0", 8192, args=("--dry-run",))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("dry run complete", res.stdout)
        self.assertFalse((root / "etc/t3os/settings").exists())

        res, root = self.stage_on_pi("Raspberry Pi 400 Rev 1.0", 4096, args=("--keep-host-key", "--keep-network"))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse((root / "etc/ssh/ssh_host_ed25519_key").exists())
        self.assertFalse((root / "etc/netplan/60-t3os.yaml").exists())

    def test_rejects_32bit_os_and_non_pi_without_force(self):
        res, _ = self.stage_on_pi("Raspberry Pi 3 Model B Plus Rev 1.3", 1024, extra_env={"T3OS_ARCH_OVERRIDE": "armv7l"})
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("32-bit OS", res.stderr)

        res, _ = self.stage_on_pi("Generic ARM Board", 4096)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("does not look like a Raspberry Pi", res.stderr)

        res, _ = self.stage_on_pi("Generic ARM Board", 4096, args=("--force",))
        self.assertEqual(res.returncode, 0, res.stderr)


class PiRuntimeAndToolsTests(unittest.TestCase):
    def test_install_linux_user_supports_aarch64_and_skip_browser(self):
        stubs = dict.fromkeys("git gh delta lazygit tig rg fd jq btop tmux fnm ffmpeg yt-dlp cloc tokei just hyperfine go vp pnpm opencode".split(), "") | {
            "uname": '[ "$1" = -s ] && echo Linux || echo aarch64',
            "bun": "mkdir -p ~/.bun/bin; cp $0 ~/.bun/bin/ccusage",
            "curl": "exit 0",
            "npx": "echo should-not-run >&2; exit 1",
        }
        with tempfile.TemporaryDirectory() as tmp:
            for name, text in stubs.items():
                Path(tmp, name).write_text(f"#!/bin/sh\n{text}\n")
                Path(tmp, name).chmod(0o755)
            for name in ("bash", "cat", "chmod", "cp", "install", "mkdir", "mktemp", "rm"):
                Path(tmp, name).symlink_to(shutil.which(name))
            result = subprocess.run(
                ["bash", str(STICK / "install-linux-user.sh")], text=True, capture_output=True,
                env={"HOME": tmp, "PATH": tmp, "T3OS_SKIP_BROWSER": "1"},
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("All common tools present.", result.stdout)

    def test_pi_storage_swap_sizes_match_doctor_expectations(self):
        cases = (
            (512, 16, 2),    # Zero 2 W on 16 GB SD
            (1024, 32, 4),   # Pi 3B+ on 32 GB SD
            (4096, 64, 4),   # Pi 4 / 400 on 64 GB SD
            (8192, 256, 8),  # Pi 5 / 500 on 256 GB NVMe
            (16384, 512, 16),  # Pi 5 16 GB on 512 GB NVMe
            (4096, 16, 2),   # Pi 4 on small 16 GB SD (capped at disk/8)
        )
        for ram_mib, disk_gib, expected in cases:
            with self.subTest(ram_mib=ram_mib, disk_gib=disk_gib):
                res = subprocess.run(
                    ["bash", "-c", f'. "{BOX / "usr/local/lib/t3os/storage.sh"}"; pi_swap_gib {ram_mib} {disk_gib}'],
                    capture_output=True, text=True, check=True,
                )
                self.assertEqual(int(res.stdout.strip()), expected)
                self.assertEqual(doctor.pi_swap_target(ram_mib * 2**20, disk_gib * 2**30) // 2**30, expected)

    def test_t3os_hardware_and_cpu_detect_raspberry_pi(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            dt = tmp / "model"
            dt.write_bytes(b"Raspberry Pi 500 Rev 1.0\x00")
            self.assertEqual(t3os_cmd.hardware(dmi_dir=str(tmp / "no-dmi/"), dt_model=str(dt)), "Raspberry Pi 500 Rev 1.0")
            cpuinfo = tmp / "cpuinfo"
            for part, name in (("0xd03", "ARM Cortex-A53"), ("0xd08", "ARM Cortex-A72"), ("0xd0b", "ARM Cortex-A76")):
                cpuinfo.write_text(f"processor\t: 0\nCPU part\t: {part}\n")
                self.assertEqual(t3os_cmd.cpu_name(str(cpuinfo)), name)

    def test_doctor_pi_power_loss_throttling_and_headless_checks(self):
        box = object.__new__(doctor.Box)
        box.linux, box.laptop = True, False
        with mock.patch.object(doctor, "pi_model", return_value="Raspberry Pi 5 Model B Rev 1.0"):
            self.assertEqual(doctor.boot_power_loss(box)[0], doctor.OK)
        self.assertEqual(doctor.parse_pi_throttled("throttled=0x0"), ([], []))
        active, past = doctor.parse_pi_throttled("throttled=0x50005")
        self.assertIn("under-voltage now", active)
        self.assertIn("thermally throttled now", active)
        self.assertIn("under-voltage occurred since boot", past)

        with mock.patch.object(doctor, "pi_model", return_value="Raspberry Pi 4 Model B Rev 1.5"), \
                mock.patch.object(doctor, "read", side_effect=lambda p, d="": "52000\n" if "temp" in str(p) else "0x0\n"):
            status, detail = doctor.limits_pi_health(box)
            self.assertEqual(status, doctor.OK)
            self.assertIn("52C", detail)

        with mock.patch.object(doctor, "pi_model", return_value="Raspberry Pi 4 Model B Rev 1.5"), \
                mock.patch.object(doctor, "read", side_effect=lambda p, d="": "82000\n" if "temp" in str(p) else "0x50000\n"):
            status, detail = doctor.limits_pi_health(box)
            self.assertEqual(status, doctor.WARN)
            self.assertIn("under-voltage occurred", detail)

        with mock.patch.object(doctor, "pi_model", return_value="Raspberry Pi 5 Model B Rev 1.0"), \
                mock.patch.object(doctor, "read", side_effect=lambda p, d="": "60000\n" if "temp" in str(p) else "0x50001\n"):
            status, detail = doctor.limits_pi_health(box)
            self.assertEqual(status, doctor.FAIL)
            self.assertIn("under-voltage now", detail)

        with mock.patch.object(doctor, "pi_model", return_value=""):
            self.assertEqual(doctor.limits_pi_health(box)[0], doctor.SKIP)

    def test_flash_accepts_pi_img_and_sd_card_readers(self):
        script = (STICK / "flash.sh").read_text().replace("-b /dev/$disk", "-f $disk")
        mocks = r"""
dirname() { echo .; }
date() { :; }
mkdir() { :; }
uname() { echo Darwin; }
grep() { /usr/bin/grep "$@"; }
sed() { /usr/bin/sed "$@"; }
tr() { /usr/bin/tr "$@"; }
diskutil() {
    case "$1" in
      info) printf '   %s\n' "Device / Media Name:  Apple SDXC Reader" "Protocol:  Secure Digital" \
                "Device Location:  External" "Disk Size:  32G (10 Bytes)" ;;
      eject) return 0 ;;
    esac
}
stat() { echo 10; }
tee() { read -r line; echo "$line" >"$1"; }
sudo() { echo "$1"; }
PATH=/nonexistent
"""
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, ".cache").mkdir()
            Path(tmp, ".cache/t3os-pi-0.0.8-alpha-abcdef0.img").write_bytes(b"pi-img")
            result = subprocess.run(
                ["bash", "-c", mocks + script, "flash", "disk99", "Apple SDXC Reader 32G"],
                cwd=tmp, env={}, stdin=subprocess.DEVNULL, capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("t3os-pi-0.0.8-alpha-abcdef0.img", Path(tmp, ".cache/flash.status").read_text())

    def test_t3os_wifi_emits_valid_yaml_with_regulatory_domain(self):
        script = (BOX / "usr/local/sbin/t3os-wifi").read_text()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "etc/t3os").mkdir(parents=True)
            (root / "etc/netplan").mkdir(parents=True)
            (root / "sys/class/net/wlan0").mkdir(parents=True)
            (root / "sys/class/rfkill").mkdir(parents=True)
            (root / "etc/t3os/settings").write_text("WIFI_COUNTRY=GB\n")
            (root / "etc/t3os/wifi.yaml").write_text(
                '      access-points:\n        "HomeNet":\n          password: "secretpassword"\n'
            )
            fake_bin = root / "bin"
            fake_bin.mkdir()
            for cmd in ("udevadm", "iw", "netplan"):
                p = fake_bin / cmd
                p.write_text("#!/bin/sh\nexit 0\n")
                p.chmod(0o755)
            patched = (
                script.replace("/etc/t3os", f"{root}/etc/t3os")
                .replace("/etc/netplan", f"{root}/etc/netplan")
                .replace("/sys/class/net", f"{root}/sys/class/net")
                .replace("/sys/class/rfkill", f"{root}/sys/class/rfkill")
            )
            env = {**os.environ, "PATH": f"{fake_bin}:{os.environ['PATH']}"}
            res = subprocess.run(["sh", "-c", patched], env=env, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            out = (root / "etc/netplan/61-t3os-wifi.yaml").read_text()
            self.assertIn('      regulatory-domain: "GB"\n      access-points:\n', out)


if __name__ == "__main__":
    unittest.main()
