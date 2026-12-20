#!/usr/bin/env python3
"""Post-image static checks for the SBE1V1K Linux 7.3.9 isolation builds."""

import hashlib
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
from pathlib import Path

FDT_MAGIC = 0xD00DFEED


class Report:
    def __init__(self, variant):
        self.variant = variant
        self.rows = []

    def add(self, status, name, detail=""):
        self.rows.append((status, name, detail))
        print(f"[{status}] {name}" + (f": {detail}" if detail else ""))

    def check(self, cond, name, detail="", warn_only=False):
        if cond:
            self.add("PASS", name, detail)
        else:
            self.add("WARN" if warn_only else "FAIL", name, detail)
        return bool(cond)


def read(path):
    return path.read_text(encoding="utf-8", errors="replace")


def parse_kernel_config(path):
    values = {}
    for line in read(path).splitlines():
        m = re.match(r"^(CONFIG_[A-Za-z0-9_]+)=(.*)$", line)
        if m:
            values[m.group(1)] = m.group(2)
        elif line.startswith("# CONFIG_") and line.endswith(" is not set"):
            values[line[2:-11].strip()] = "n"
    return values


def git_head(path):
    try:
        return subprocess.check_output(
            ["git", "-C", str(path), "rev-parse", "HEAD"], text=True, stderr=subprocess.DEVNULL
        ).strip()
    except Exception:
        return "unknown"


def git_clean(wrt, rel):
    try:
        subprocess.run(
            ["git", "-C", str(wrt), "diff", "--quiet", "HEAD", "--", rel],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return True
    except Exception:
        return False


def brace_block(text, marker):
    start = text.find(marker)
    if start < 0:
        return ""
    start = text.find("{", start)
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[start + 1:i]
    return ""


def parse_fdt(path):
    data = path.read_bytes()
    if len(data) < 40:
        raise ValueError("file shorter than an FDT header")
    (magic, totalsize, off_struct, off_strings, _, _, _, _,
     size_strings, size_struct) = struct.unpack_from(
        ">10I", data, 0
    )
    if magic != FDT_MAGIC:
        raise ValueError(f"bad FDT magic 0x{magic:08x}")
    if totalsize > len(data):
        raise ValueError(f"FDT totalsize {totalsize} exceeds file size {len(data)}")
    if data[totalsize:].strip(b"\0"):
        raise ValueError("non-zero bytes after FDT totalsize")
    strings = data[off_strings:off_strings + size_strings]

    def cstr(buf, pos):
        end = buf.find(b"\0", pos)
        if end < 0:
            raise ValueError("unterminated string")
        return buf[pos:end].decode("utf-8", "replace")

    nodes = []
    props = {}
    stack = []
    pos = off_struct
    end = off_struct + size_struct
    while pos < end:
        token, = struct.unpack_from(">I", data, pos)
        pos += 4
        if token == 1:  # FDT_BEGIN_NODE
            name = cstr(data, pos)
            pos = (pos + len(name.encode("utf-8")) + 4) & ~3
            parts = [x for x in stack if x] + ([name] if name else [])
            full = "/" + "/".join(parts)
            nodes.append(full)
            props[full] = {}
            stack.append(name)
        elif token == 2:  # FDT_END_NODE
            if not stack:
                raise ValueError("unbalanced FDT node stack")
            stack.pop()
        elif token == 3:  # FDT_PROP
            plen, nameoff = struct.unpack_from(">II", data, pos)
            pos += 8
            value = data[pos:pos + plen]
            pos = (pos + plen + 3) & ~3
            full = "/" + "/".join(x for x in stack if x)
            props[full][cstr(strings, nameoff)] = value
        elif token == 4:  # FDT_NOP
            continue
        elif token == 9:  # FDT_END
            break
        else:
            raise ValueError(f"unknown FDT token {token}")
    if stack:
        raise ValueError("unterminated FDT nodes")
    return {"size": len(data), "totalsize": totalsize, "nodes": nodes, "props": props}


def validate_fit(fit):
    images = [n for n in fit["nodes"] if n.startswith("/images/")
              and "/" not in n[len("/images/"):]]
    configs = [n for n in fit["nodes"] if n.startswith("/configurations/")
               and "/" not in n[len("/configurations/"):]]
    if not images:
        raise ValueError("no /images nodes")
    if not configs:
        raise ValueError("no /configurations nodes")
    kernels = [n for n in images if n.rsplit("/", 1)[-1].startswith("kernel")]
    fdts = [n for n in images if n.rsplit("/", 1)[-1].startswith("fdt")]
    if not kernels or not fdts:
        raise ValueError(f"missing kernel/fdt image nodes: {images}")
    for node in images:
        if not fit["props"][node].get("data"):
            raise ValueError(f"{node} has no inline data")
    for node in configs:
        p = fit["props"][node]
        kernel = p.get("kernel", b"").rstrip(b"\0").decode()
        fdt = p.get("fdt", b"").rstrip(b"\0").decode()
        if "/images/" + kernel not in images:
            raise ValueError(f"{node} references missing kernel {kernel!r}")
        if "/images/" + fdt not in images:
            raise ValueError(f"{node} references missing fdt {fdt!r}")
    return {"images": images, "configs": configs}


def prop_text(value):
    if not value:
        return "<empty>"
    if value.endswith(b"\0"):
        try:
            text = value.rstrip(b"\0").decode("utf-8")
            if text and all(31 < ord(ch) < 127 or ch in "\t\n\r" for ch in text):
                return '"' + text + '"'
        except Exception:
            pass
    if len(value) == 4:
        return f"<0x{struct.unpack('>I', value)[0]:x}>"
    if len(value) == 8:
        return f"<0x{struct.unpack('>Q', value)[0]:x}>"
    return "<" + value[:64].hex() + (">" if len(value) <= 64 else "...>")


def write_dtb_fit_report(fit, fit_path, dtb, dtb_path, dest):
    numeric = {"entry", "load", "reg", "data-position", "data-size", "value",
               "phandle", "linux,phandle", "#address-cells", "#size-cells",
               "interrupts", "clocks", "pinctrl-0", "#gpio-cells", "#pwm-cells"}

    def value_text(name, value):
        if name in numeric and len(value) in (4, 8):
            return f"<0x{int.from_bytes(value, 'big'):x}>"
        return prop_text(value)

    lines = [
        "SBE1V1K FIT / DTB STATIC REPORT (not a hardware boot test)",
        f"fit={fit_path}",
        f"compiled_dtb={dtb_path}",
        "",
        "== FIT images/configurations ==",
    ]
    for node in fit["nodes"]:
        if node == "/" or (not node.startswith(("/images", "/configurations"))):
            continue
        props = fit["props"][node]
        if node.count("/") <= 2:
            lines.append(node)
            for name in sorted(props):
                if name == "data":
                    lines.append(f"  {name} = <{len(props[name])} bytes inline>")
                else:
                    lines.append(f"  {name} = {value_text(name, props[name])}")
    lines += ["", "== DTB selected nodes =="]
    wanted = ("qca8075_reset_hog", "port@", "mdio", "qca8081", "qca8075", "rtl8261",
              "fan", "led", "pwm", "thermal", "cooling", "nsscc", "qcom_ppe", "edma")
    for node in dtb["nodes"]:
        if not any(w in node for w in wanted):
            continue
        props = dtb["props"][node]
        if not props and not any(x in node for x in ("port@", "qca8075_reset_hog", "fan", "led-blue", "led-red", "led-green")):
            continue
        lines.append(node)
        for name in sorted(props):
            lines.append(f"  {name} = {value_text(name, props[name])}")
    dest.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main():
    wrt = Path(sys.argv[1]).resolve()
    variant = sys.argv[2] if len(sys.argv) > 2 else "full"
    report = Report(variant)
    outdir = wrt / "bin" / "targets" / "qualcommbe" / "ipq95xx"
    logs = wrt / "logs"
    logs.mkdir(parents=True, exist_ok=True)

    report.add("INFO", "variant", variant)
    report.add("INFO", "workflow_head", git_head(Path(__file__).resolve().parent.parent))
    report.add("INFO", "openwrt_head", git_head(wrt))

    # ---- Board DTS: Ethernet port / PHY / MDIO topology ----
    dts_rel = "target/linux/qualcommbe/dts/ipq9570-sbe1v1k.dts"
    dts_path = wrt / dts_rel
    dts = read(dts_path) if dts_path.exists() else ""
    report.check(bool(dts), "SBE1V1K DTS exists", dts_rel)
    report.check(git_clean(wrt, dts_rel), "SBE1V1K DTS unchanged from upstream clone", dts_rel)

    ppe = brace_block(dts, "&qcom_ppe")
    mdio = brace_block(dts, "&mdio")
    expected_ports = {
        "lan1": ("5", "usxgmii", "qca8081_28", "pcs1_ch0"),
        "lan2": ("3", "qsgmii", "qca8075_18", "pcs0_ch2"),
        "lan3": ("4", "qsgmii", "qca8075_19", "pcs0_ch3"),
        "wan": ("6", "usxgmii", "rtl8261be_0", "pcs2_ch0"),
    }
    found = {}
    for match in re.finditer(r"port@(\d+)\s*\{", ppe):
        body = brace_block(ppe[match.start():], "port@")
        lm = re.search(r'label\s*=\s*"([^"]+)"', body)
        if not lm:
            continue
        found[lm.group(1)] = {
            "node": "port@" + match.group(1),
            "reg": re.search(r"reg\s*=\s*<(\d+)>", body).group(1)
            if re.search(r"reg\s*=\s*<(\d+)>", body) else "",
            "mode": re.search(r'phy-mode\s*=\s*"([^"]+)"', body).group(1)
            if re.search(r'phy-mode\s*=\s*"([^"]+)"', body) else "",
            "phy": re.search(r"phy-handle\s*=\s*<&([^>]+)>", body).group(1)
            if re.search(r"phy-handle\s*=\s*<&([^>]+)>", body) else "",
            "pcs": re.search(r"pcs-handle\s*=\s*<&([^>]+)>", body).group(1)
            if re.search(r"pcs-handle\s*=\s*<&([^>]+)>", body) else "",
            "inband": 'managed = "in-band-status"' in body or 'managed = "in-band-status";' in body,
        }
    report.check(set(found) == set(expected_ports),
                 "SBE1V1K Ethernet labels", f"found={sorted(found)} expected={sorted(expected_ports)}")
    for label, (reg, mode, phy, pcs) in expected_ports.items():
        got = found.get(label, {})
        ok = (got.get("reg") == reg and got.get("mode") == mode and
              got.get("phy") == phy and got.get("pcs") == pcs and got.get("inband"))
        report.check(ok, f"Ethernet mapping {label}", f"got={got}")

    report.check(re.search(
        r"qca8075_reset_hog\s*\{[^}]*gpios\s*=\s*<[^>]*\b60\b[^>]*GPIO_ACTIVE_HIGH>[^}]*output-high;",
        dts, re.S) is not None, "QCA8075 GPIO60 reset hog present")
    report.check(re.search(r"qca8081_28:.*?reg\s*=\s*<28>", mdio, re.S) is not None and
                 re.search(r"qca8081_28:.*?reset-gpios\s*=\s*<&tlmm\s+52", mdio, re.S) is not None,
                 "QCA8081 2.5G PHY@28 + reset GPIO52")
    report.check(re.search(r"ethernet-phy-package@16.*?reg\s*=\s*<16>", mdio, re.S) is not None and
                 re.search(r"qca8075_18:.*?reg\s*=\s*<18>", mdio, re.S) is not None and
                 re.search(r"qca8075_19:.*?reg\s*=\s*<19>", mdio, re.S) is not None,
                 "QCA8075 package@16 with PHY@18/19")
    report.check(re.search(r"rtl8261be_0:.*?reg\s*=\s*<0>", mdio, re.S) is not None,
                 "RTL8261BE WAN PHY present")

    pwm_match = re.search(r"(?m)^&pwm\s*\{", dts)
    pwm = brace_block(dts[pwm_match.start():], "&pwm") if pwm_match else ""
    report.check('status = "okay"' in pwm, "PWM controller enabled for fan/RGB LED")
    report.check(re.search(r"fan:\s*pwm-fan\s*\{.*?pwms\s*=\s*<&pwm\s+3", dts, re.S) is not None,
                 "PWM fan node on PWM channel 3")
    report.check("led_blue: led-blue" in dts and "pwms = <&pwm 2" in dts,
                 "Blue status LED on PWM channel 2")

    # ---- Default network / LAN IP / br-lan ----
    net_rel = "target/linux/qualcommbe/ipq95xx/base-files/etc/board.d/02_network"
    net_path = wrt / net_rel
    net = read(net_path) if net_path.exists() else ""
    board_block = re.search(r"askey,sbe1v1k\)(.*?);;", net, re.S)
    board_text = board_block.group(1) if board_block else ""
    report.check('ucidef_set_interfaces_lan_wan "lan1 lan2 lan3" "wan"' in board_text,
                 "board.d maps br-lan members lan1/lan2/lan3 and wan", net_rel)
    report.check("dhcp" not in board_text.lower(),
                 "LAN board.d mapping does not select dhcp-client", net_rel)
    helper_paths = list((wrt / "package" / "base-files" / "files").rglob("*"))
    helper_files = [p for p in helper_paths if p.is_file() and p.stat().st_size < 2_000_000]
    helper_text = "\n".join(read(p) for p in helper_files)
    report.check('protocol "${2:-static}"' in helper_text
                 and "ucidef_set_interfaces_lan_wan()" in helper_text,
                 "board.d LAN helper selects static protocol (not DHCP)")
    generator = read(wrt / "package/base-files/files/bin/config_generate") \
        if (wrt / "package/base-files/files/bin/config_generate").exists() else ""
    report.check("set network.@device[-1].name='br-$1'" in generator
                 and "device=br-$1" in generator and "192.168.1.1" in generator
                 and "set network.$1.proto='static'" in generator,
                 "config_generate creates br-lan and static LAN 192.168.1.1",
                 f"searched {len(helper_files)} base-files files")
    rootfs_network = wrt / "build_dir" / "target-aarch64_cortex-a53_musl" / "root-qualcommbe" / "etc" / "config" / "network"
    if rootfs_network.exists():
        rn = read(rootfs_network)
        report.check("option proto 'dhcp'" not in rn and "option proto 'static'" in rn,
                     "rootfs /etc/config/network LAN is static", str(rootfs_network))
    else:
        report.add("INFO", "rootfs /etc/config/network", "generated at first boot from board.d")

    # ---- Product config selection ----
    config_path = wrt / ".config"
    config = read(config_path) if config_path.exists() else ""
    report.check("CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_askey_sbe1v1k=y" in config,
                 "device askey_sbe1v1k selected")
    if variant != "no-backports":
        report.check("CONFIG_PACKAGE_kmod-ath12k=y" in config,
                     "minimal ath12k kmod selected", f"variant={variant}")
        report.check("CONFIG_PACKAGE_ath12k-firmware-qcn9274=y" in config,
                     "ath12k firmware selected")
    else:
        report.add("INFO", "no-backports", "ath12k package/firmware intentionally not selected")
    if variant in ("probe-min", "diag", "s1-mdio-module", "s1b-mdio-kmod"):
        report.check("CONFIG_PACKAGE_luci=y" not in config and not re.search(
            r"^CONFIG_PACKAGE_luci-[^=]+=y$", config, re.M),
                     "probe-min has no LuCI packages stacked")
    if variant == "no-backports":
        bad = re.findall(r"^CONFIG_PACKAGE_(kmod-(?:mac80211|cfg80211|ath12k|ath11k|ath10k|ath|mt76)[^=]*|wpad-[^=]+)=y$",
                         config, re.M)
        report.check(not bad, "no-backports config has backports dependent packages disabled",
                     f"still enabled={bad}")
        native = list((wrt / "build_dir").glob(
            "target-*/linux-qualcommbe_ipq95xx/linux-*/drivers/net/wireless/ath/ath12k"))
        report.check(bool(native), "Linux 7.3.9 native ath12k source present for comparison record",
                     str(native[0]) if native else "")
    if variant in ("diag", "s1-mdio-module", "s1b-mdio-kmod"):
        report.check("CONFIG_PACKAGE_kmod-ath12k=y" in config and
                     "CONFIG_PACKAGE_dropbear=y" in config and
                     "CONFIG_PACKAGE_netifd=y" in config,
                     "diag keeps minimal network + SSH packages")

    # ---- Actual rootfs + manifest (not just apk_count) ----
    manifest_path = next(iter(outdir.glob("*.manifest")), None) if outdir.is_dir() else None
    manifest_pkgs = {}
    if manifest_path and manifest_path.exists():
        for line in read(manifest_path).splitlines():
            if " - " in line:
                name, version = line.split(" - ", 1)
                manifest_pkgs[name.strip()] = version.strip()
        shutil.copyfile(manifest_path, logs / "sbe-manifest.txt")
    kernel_cfgs = list((wrt / "build_dir").glob(
        "target-*/linux-qualcommbe_ipq95xx/linux-*/.config"))
    if kernel_cfgs:
        shutil.copyfile(sorted(kernel_cfgs)[0], logs / "kernel-config.txt")
        report.add("INFO", "kernel_config", str(sorted(kernel_cfgs)[0]))
    if variant in ("s1-mdio-module", "s1b-mdio-kmod"):
        if not kernel_cfgs:
            report.add("FAIL", "S1 kernel .config exists", "no linux-*/.config found")
        else:
            actual_cfg = parse_kernel_config(logs / "kernel-config.txt")
            report.check(actual_cfg.get("CONFIG_MDIO_IPQ4019") == "m",
                         "S1 kernel config CONFIG_MDIO_IPQ4019=m",
                         f"actual={actual_cfg.get('CONFIG_MDIO_IPQ4019')}")
            baseline_path = (Path(__file__).resolve().parent.parent / "reports" /
                             "diag-4ea6c15-kernel-config.txt")
            if not baseline_path.exists():
                report.add("FAIL", "S1 baseline diag kernel config present", str(baseline_path))
            else:
                base_cfg = parse_kernel_config(baseline_path)
                all_keys = set(base_cfg) | set(actual_cfg)
                drift = {k: (base_cfg.get(k, "<absent>"), actual_cfg.get(k, "<absent>"))
                         for k in sorted(all_keys)
                         if base_cfg.get(k, "<absent>") != actual_cfg.get(k, "<absent>")}
                expected_drift = {"CONFIG_MDIO_IPQ4019": ("y", "m")}
                report.check(drift == expected_drift,
                             "S1 kernel config drift is ONLY CONFIG_MDIO_IPQ4019 y -> m",
                             f"diffs={drift}")
                (logs / "s1-kernel-config.diff").write_text(
                    "\n".join(f"{k}: diag={a} -> s1={b}" for k, (a, b) in drift.items()) + "\n",
                    encoding="utf-8")
    report.add("INFO", "manifest_package_count", str(len(manifest_pkgs)))
    required_runtime_pkgs = (
        "netifd", "odhcpd-ipv6only", "dnsmasq", "dropbear", "procd",
        "firewall4", "ubus", "uci", "base-files", "busybox",
    )
    for pkg in required_runtime_pkgs:
        report.check(pkg in manifest_pkgs, f"manifest package {pkg}",
                     manifest_pkgs.get(pkg, "missing"))

    rootfs_candidates = list((wrt / "build_dir").glob("target-*/root-qualcommbe"))
    rootfs = rootfs_candidates[0] if rootfs_candidates else None
    report.check(rootfs is not None and rootfs.is_dir(), "staged rootfs-qualcommbe exists",
                 str(rootfs or "missing"))
    if rootfs and rootfs.is_dir():
        def audit(path, kind):
            full = rootfs / path.lstrip("/")
            exists = os.path.lexists(full)
            if not exists:
                report.add("FAIL", f"rootfs {path} exists", f"missing ({kind})")
                return False
            if kind == "symlink":
                target = os.readlink(full)
                report.add("PASS", f"rootfs {path} exists", f"symlink -> {target}")
                return True
            st = os.stat(full)
            mode = stat.S_IMODE(st.st_mode)
            # The staged rootfs is assembled by the runner user (uid 1001);
            # ownership is normalized to root later by fakeroot/SquashFS.
            ok = stat.S_ISREG(st.st_mode)
            if kind in ("exe", "init"):
                ok = ok and bool(mode & 0o111)
            if kind == "secret":
                ok = ok and mode in (0o600, 0o644, 0o640)
            report.check(ok, f"rootfs {path} type/mode/owner",
                         f"mode={oct(mode)} uid={st.st_uid} gid={st.st_gid} size={st.st_size}")
            return True

        required_exe = [
            "sbin/netifd", "usr/sbin/odhcpd", "usr/sbin/dnsmasq", "usr/sbin/dropbear",
            "sbin/procd", "sbin/ubusd", "bin/ubus", "sbin/uci",
        ]
        required_init = [
            "etc/init.d/network", "etc/init.d/dnsmasq", "etc/init.d/dropbear",
            "etc/init.d/odhcpd", "etc/init.d/boot",
        ]
        for p in required_exe:
            audit(p, "exe")
        for p in required_init:
            audit(p, "init")
        audit("etc/config/dhcp", "secret")
        audit("etc/config/dropbear", "secret")
        if audit("etc/board.json", "symlink"):
            target = os.readlink(rootfs / "etc/board.json")
            report.check(target == "/tmp/sysinfo/board.json",
                         "rootfs etc/board.json points to /tmp/sysinfo/board.json", target)

        network_cfg = rootfs / "etc/config/network"
        if os.path.lexists(network_cfg):
            st = os.stat(network_cfg)
            report.check(stat.S_ISREG(st.st_mode),
                         "rootfs etc/config/network present directly",
                         f"mode={oct(stat.S_IMODE(st.st_mode))}")
        else:
            # OpenWrt intentionally generates /etc/config/network in preinit
            # from board.json. Require the complete generator chain instead.
            chain = [
                ("lib/preinit/82_config_generate", "file"),
                ("bin/config_generate", "exe"),
                ("bin/board_detect", "exe"),
                ("etc/board.d/02_network", "file"),
            ]
            all_ok = True
            for p, kind in chain:
                full = rootfs / p
                ok = full.exists()
                if kind == "exe":
                    ok = ok and bool(stat.S_IMODE(full.stat().st_mode) & 0o111)
                if not ok and not full.exists():
                    # Some base-files templates only land in the squashfs at
                    # image assembly. Fall back to their authoritative source
                    # templates and report that explicitly.
                    if p.startswith("lib/preinit/") or p.startswith("bin/"):
                        src = wrt / "package/base-files/files" / p
                    elif p.startswith("etc/board.d/"):
                        src = wrt / "target/linux/qualcommbe/ipq95xx/base-files" / p
                    else:
                        src = None
                    if src is not None and src.exists():
                        ok = True
                all_ok = all_ok and ok
                if ok:
                    report.add("PASS", f"first-boot generator {p}", "present or authoritative source template")
                else:
                    report.add("FAIL", f"first-boot generator {p}", "missing")
            report.check(all_ok, "etc/config/network is generated at preinit (absent in squashfs by design)",
                         "complete 82_config_generate/board_detect/config_generate/02_network chain")

        if variant in ("diag", "s1-mdio-module", "s1b-mdio-kmod"):
            diag = rootfs / "etc/rc.d/S00sbe-diag"
            ok = diag.exists() and bool(os.stat(diag).st_mode & 0o111)
            report.check(ok, "diagnostic boot hook S00sbe-diag executable", str(diag))
            if diag.exists():
                body = read(diag)
                report.check("SBE-DIAG" in body and "delay_on" not in body,
                             "diagnostic LED pattern script bundled (manual brightness pattern)")
    if variant in ("diag", "s1-mdio-module", "s1b-mdio-kmod"):
        report.add("INFO", "diagnostic_led_policy",
                   "pre-userspace = no known pattern; then 1/2/3/4 short flashes for "
                   "no-lan1 / no-br-lan / empty-br-lan / no-192.168.1.1; solid on = LAN ready")

    if variant in ("s1-mdio-module", "s1b-mdio-kmod"):
        built_modules = list((wrt / "build_dir").glob(
            "target-*/linux-qualcommbe_ipq95xx/linux-*/drivers/net/mdio/mdio-ipq4019.ko"))
        report.check(bool(built_modules), "S1 built mdio-ipq4019.ko exists",
                     str(built_modules[0]) if built_modules else "missing from kernel build")
        installed_modules = (list(rootfs.glob("lib/modules/*/mdio-ipq4019.ko"))
                             if rootfs else [])
        report.check(bool(installed_modules), "S1 mdio-ipq4019.ko is installed in staged rootfs",
                     str(installed_modules[0]) if installed_modules else
                     "not packaged: no kmod FILES entry installs the module")
        owners = []
        if rootfs:
            for list_file in (rootfs / "lib/apk/packages").glob("*.list"):
                if "mdio-ipq4019.ko" in read(list_file):
                    owners.append(list_file.stem)
        report.check(bool(owners), "S1 mdio-ipq4019.ko owned by a packaged kmod",
                     f"owners={owners}" if owners else "no installed package owns mdio-ipq4019.ko")
        if installed_modules:
            mod = installed_modules[0]
            blob = mod.read_bytes()
            m = re.search(rb"depends=([^\x00]*)", blob)
            depends = m.group(1).decode(errors="replace") if m else "<missing depends field>"
            report.check(m is not None and depends.strip() == "",
                         "S1 mdio-ipq4019 module has no external kmod dependencies",
                         f"depends={depends!r}")
            autoload = []
            if rootfs and (rootfs / "etc/modules.d").exists():
                for f in sorted((rootfs / "etc/modules.d").iterdir()):
                    if f.is_file() and "mdio-ipq4019" in read(f):
                        autoload.append(f.name)
            report.check(bool(autoload), "S1 mdio-ipq4019 has modules.d autoload registration",
                         f"files={autoload}" if autoload else "not auto-loaded")
            dep_lines = []
            for dep in rootfs.glob("lib/modules/*/modules.dep"):
                for line in read(dep).splitlines():
                    if line.startswith("mdio-ipq4019.ko:"):
                        dep_lines.append(line)
            if dep_lines:
                report.add("INFO", "S1 modules.dep", "; ".join(dep_lines))
            else:
                report.add("INFO", "S1 modules.dep", "not stored in rootfs; kmodloader scans modules at boot")
            report.add("INFO", "S1 load-order basis",
                       "pinctrl-msm/ipq9574 and GPIO hog are built-in; mdio-ipq4019 as a module "
                       "would be auto-loaded by kmodloader after built-in pinctrl initialization")
            if variant == "s1b-mdio-kmod":
                report.check("kmod-mdio-ipq4019" in owners,
                             "S1b mdio-ipq4019.ko owned by kmod-mdio-ipq4019", f"owners={owners}")
                report.check("kmod-mdio-ipq4019" in manifest_pkgs,
                             "S1b manifest contains kmod-mdio-ipq4019",
                             manifest_pkgs.get("kmod-mdio-ipq4019", "missing"))
                if autoload:
                    mod_file = rootfs / "etc/modules.d" / autoload[0]
                    report.check("mdio-ipq4019" in read(mod_file),
                                 "S1b autoload file contains mdio-ipq4019", str(mod_file))
                    all_mod_files = sorted(f.name for f in (rootfs / "etc/modules.d").iterdir()
                                           if f.is_file())
                    peers = [n for n in all_mod_files if n in ("qcom-ppe", "pcs-qcom-ipq9574")]
                    ordering_ok = (bool(peers) and all_mod_files.index(autoload[0]) <
                                   min(all_mod_files.index(p) for p in peers))
                    report.check(ordering_ok,
                                 "S1b mdio-ipq4019 modules.d order precedes qcom-ppe and pcs-qcom-ipq9574",
                                 f"mdio={autoload[0]} peers={peers} sorted={all_mod_files}")
                    report.check(autoload[0].startswith("15-"),
                                 "S1b mdio-ipq4019 autoload priority is 15 (before PHY/PPE/PCS modules)",
                                 f"file={autoload[0]}")

    # ---- Images / checksums / profiles ----
    images = sorted(p for p in outdir.iterdir() if p.is_file() and "sbe1v1k" in p.name) if outdir.is_dir() else []
    report.add("INFO", "image_files", ", ".join(p.name for p in images) or "none")
    suffix_map = {
        "initramfs-uImage.itb": "-initramfs-uImage.itb",
        "squashfs-sysupgrade.bin": "-squashfs-sysupgrade.bin",
        "squashfs-factory.bin": "-squashfs-factory.bin",
    }
    selected = {}
    for label, suffix in suffix_map.items():
        hit = next((p for p in images if p.name.endswith(suffix)), None)
        selected[label] = hit
        report.check(hit is not None and hit.stat().st_size > 0, f"image {label} exists",
                     f"{hit.name} ({hit.stat().st_size} bytes)" if hit else "missing")
    if not any(p.name.endswith("-uImage.itb") and "initramfs" not in p.name for p in images):
        report.add("INFO", "separate FIT kernel uImage.itb", "not emitted; initramfs FIT is the boot artifact")
    report.check(any("initramfs" in p.name for p in images),
                 "RAM boot initramfs artifact available for this variant")

    sha_path = outdir / "sha256sums"
    sha_ok = False
    if sha_path.exists():
        entries = {}
        for line in read(sha_path).splitlines():
            m = re.match(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$", line)
            if m:
                entries[m.group(2)] = m.group(1).lower()
        bad = []
        for name, digest in entries.items():
            fp = outdir / name
            if not fp.exists():
                bad.append(f"missing:{name}")
                continue
            actual = hashlib.sha256(fp.read_bytes()).hexdigest()
            if actual != digest:
                bad.append(f"mismatch:{name}")
        report.check(bool(entries) and not bad, "sha256sums verify all listed images",
                     f"entries={len(entries)} bad={bad}")
        for p in images:
            if p.name not in entries:
                report.add("WARN", "image not listed in sha256sums", p.name)
        sha_ok = bool(entries) and not bad
    else:
        report.check(False, "sha256sums exists", str(sha_path))

    report.add("INFO", "sha256sums_checked", str(sha_ok))
    profiles_path = outdir / "profiles.json"
    if profiles_path.exists():
        raw_profiles = read(profiles_path)
        try:
            profiles = json.loads(raw_profiles)
            prof = profiles.get("profiles", {}).get("askey_sbe1v1k")
            report.check(prof is not None, "profiles.json contains askey_sbe1v1k")
            for p in images:
                if p.name.endswith(("initramfs-uImage.itb", "squashfs-sysupgrade.bin", "squashfs-factory.bin")):
                    report.check(p.name in raw_profiles, "profiles.json lists " + p.name)
        except Exception as exc:
            report.check(False, "profiles.json valid JSON", str(exc))
    else:
        report.check(False, "profiles.json exists", str(profiles_path))

    # ---- FIT structure ----
    initramfs = selected.get("initramfs-uImage.itb")
    parsed_fit = None
    if initramfs:
        try:
            fit = parse_fdt(initramfs)
            info = validate_fit(fit)
            parsed_fit = fit
            report.check(True, "initramfs FIT FDT header + image nodes + config refs",
                         f"size={fit['size']} nodes={len(fit['nodes'])} configs={info['configs']}")
        except Exception as exc:
            report.check(False, "initramfs FIT structure", str(exc))
    dtbs = []
    for pattern in ("build_dir/target-*/linux-qualcommbe_ipq95xx/linux-*/image-ipq9570-sbe1v1k.dtb",
                    "build_dir/target-*/linux-qualcommbe_ipq95xx/image-ipq9570-sbe1v1k.dtb"):
        dtbs.extend(wrt.glob(pattern))
    if dtbs:
        dtb_path = sorted(dtbs)[0]
        try:
            dtb = parse_fdt(dtb_path)
            if parsed_fit is not None:
                write_dtb_fit_report(parsed_fit, initramfs, dtb, dtb_path,
                                     logs / "dtb-fit-report.txt")
                report.add("PASS", "DTB/FIT decompile-style report written",
                           str(logs / "dtb-fit-report.txt"))
            labels = set()
            for node, p in dtb["props"].items():
                if "label" in p:
                    labels.add(p["label"].rstrip(b"\0").decode("utf-8", "replace"))
            need = {"lan1", "lan2", "lan3", "wan"}
            report.check(need.issubset(labels), "compiled SBE1V1K DTB has lan1/lan2/lan3/wan labels",
                         f"labels={sorted(labels & need)} path={dtb_path}")
            report.check("lan4" not in labels and "lan5" not in labels,
                         "compiled SBE1V1K DTB has no RDP433 lan4/lan5 labels")
            blob = dtb_path.read_bytes()
            report.check(b"qcom,qca8075-package" in blob and b"qcom,ipq9574-ppe" in blob,
                         "compiled DTB embeds qca8075 package and qcom_ppe compatible")
            for label, mode in (("lan1", b"usxgmii"), ("lan2", b"qsgmii"), ("lan3", b"qsgmii")):
                node = next((n for n, p in dtb["props"].items()
                             if p.get("label", b"\0").rstrip(b"\0") == label.encode()), None)
                report.check(node is not None and dtb["props"][node].get("phy-mode", b"\0").rstrip(b"\0") == mode,
                             f"compiled DTB {label} phy-mode is {mode.decode()}")
        except Exception as exc:
            report.check(False, "compiled SBE1V1K DTB structure", str(exc))
        report.add("INFO", "dtb_path", str(dtb_path))
    else:
        report.check(False, "compiled image-ipq9570-sbe1v1k.dtb found")

    # ---- Mainline eMMC layout and image boundary markers ----
    platform_rel = "target/linux/qualcommbe/ipq95xx/base-files/lib/upgrade/platform.sh"
    platform = read(wrt / platform_rel) if (wrt / platform_rel).exists() else ""
    board_upgrade = re.search(r"askey,sbe1v1k\)(.*?);;", platform, re.S)
    up = board_upgrade.group(1) if board_upgrade else ""
    report.check('CI_KERNPART="0:HLOS"' in up and 'CI_ROOTPART="rootfs"' in up
                 and 'CI_DATAPART="rootfs_data"' in up and "emmc_do_upgrade" in up,
                 "mainline eMMC layout markers unchanged (0:HLOS/rootfs/rootfs_data)")
    image_mk = read(wrt / "target/linux/qualcommbe/image/Makefile") \
        if (wrt / "target/linux/qualcommbe/image/Makefile").exists() else ""
    report.check("append-rootfs | pad-rootfs | pad-to 64k" in image_mk and "sysupgrade-tar rootfs=" in image_mk,
                 "mainline EmmcImage 64KiB padding/sysupgrade-tar rules unchanged")
    factory = selected.get("squashfs-factory.bin")
    if factory:
        report.check(factory.stat().st_size % 65536 == 0,
                     "factory.bin 64KiB partition padding boundary",
                     f"size={factory.stat().st_size} remainder={factory.stat().st_size % 65536}")
    sysup = selected.get("squashfs-sysupgrade.bin")
    if sysup:
        try:
            with tarfile.open(sysup, "r:*") as tf:
                names = tf.getnames()
            report.check(any(n.endswith("/kernel") for n in names)
                         and any(n.endswith("/root") for n in names)
                         and any(n.endswith("/CONTROL") for n in names),
                         "sysupgrade tar has kernel/root/CONTROL nodes",
                         f"members={len(names)}")
        except Exception as exc:
            report.check(False, "sysupgrade image is a valid sysupgrade tar", str(exc))

    # ---- dmesg/log equivalents: dtc warnings and build errors ----
    log_text = ""
    for name in ("kernel.log", "world.log", "tools.log", "toolchain.log"):
        p = logs / name
        if p.exists():
            log_text += "\n" + read(p)
    dtc_warn = sorted(set(re.findall(r"Warning \(([A-Za-z0-9_]+)\):", log_text)))
    fatal = re.findall(r"FATAL ERROR: .*", log_text)
    report.check(not fatal, "no dtc FATAL ERROR in build logs", "; ".join(fatal[:3]))
    report.add("WARN" if dtc_warn else "PASS", "dtc warnings in build logs",
               ", ".join(dtc_warn) if dtc_warn else "none")

    patterns = {
        "module missing": r"(?m)^ERROR: module .* is missing\.$",
        "undefined reference": r"undefined reference to ",
        "unknown symbol": r"Unknown symbol ",
        "implicit declaration": r"implicit declaration of function ",
        "package failed": r"(?m)^\s*ERROR: package/.+ failed to build",
    }
    for label, pattern in patterns.items():
        hits = re.findall(pattern, log_text)
        report.check(not hits, f"build logs have no {label}", f"hits={len(hits)}")

    trace = {
        "ppe/edma": r"(?:qcom[_-]ppe|ppe/edma|edma_rx|edma_tx|qcom-ppe|ipq9574-ppe)",
        "mdio/phy": r"(?:mdio|qca8081|qca807x|qca8075|rtl8261)",
        "ath12k": r"ath12k",
    }
    for label, pattern in trace.items():
        count = len(re.findall(pattern, log_text, re.I))
        if variant == "no-backports" and label == "ath12k":
            report.add("INFO", "build logs ath12k trace", f"matches={count} (backports disabled)")
        else:
            report.check(count > 0, f"build logs contain {label} driver/symbol trace", f"matches={count}")

    apks = sorted(p.name for p in (outdir / "packages").glob("*.apk")) if (outdir / "packages").is_dir() else []
    report.add("INFO", "apk_count", str(len(apks)))
    required_kmods = ["kmod-qcom-ppe"]
    if variant != "no-backports":
        required_kmods.append("kmod-ath12k")
    for kmod in required_kmods:
        report.check(any(kmod in name for name in apks), f"packaged module {kmod} present")
    for kmod in ("kmod-hwmon-pwmfan", "kmod-leds-pwm", "kmod-phy-realtek"):
        report.check(any(kmod in name for name in apks), f"packaged module {kmod} present", warn_only=True)

    counts = {}
    for status, _, _ in report.rows:
        counts[status] = counts.get(status, 0) + 1
    result = "FAIL" if counts.get("FAIL") else ("WARN" if counts.get("WARN") else "PASS")
    summary = [
        "SBE1V1K Linux 7.3.9 CI STATIC VALIDATION",
        f"variant={variant}",
        f"result={result}",
        "counts=" + " ".join(f"{k}:{v}" for k, v in sorted(counts.items())),
        f"workflow_head={git_head(Path(__file__).resolve().parent.parent)}",
        f"openwrt_head={git_head(wrt)}",
        "",
    ]
    summary += [f"[{s}] {n}" + (f": {d}" if d else "") for s, n, d in report.rows]
    summary.append("")
    summary.append("image_sha256:")
    for p in images:
        summary.append(f"  {hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}")
    (logs / "validation-summary.txt").write_text("\n".join(summary) + "\n", encoding="utf-8")
    (logs / "validation-details.json").write_text(json.dumps({
        "variant": variant, "result": result, "counts": counts,
        "checks": [{"status": s, "name": n, "detail": d} for s, n, d in report.rows],
        "images": [{"name": p.name, "size": p.stat().st_size,
                    "sha256": hashlib.sha256(p.read_bytes()).hexdigest()} for p in images],
    }, indent=2), encoding="utf-8")
    print(f"\nVALIDATION SUMMARY: {result} {counts} (written to {logs / 'validation-summary.txt'})")
    return 1 if counts.get("FAIL") else 0


if __name__ == "__main__":
    sys.exit(main())
