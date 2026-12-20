#!/usr/bin/env python3
"""Generate deterministic A/B package, kernel config and prepare-script diffs."""
import argparse
import difflib
import json
from pathlib import Path


def find_file(root, *names):
    for name in names:
        hits = list(root.rglob(name))
        if hits:
            return hits[0]
    return None


def read_manifest(path):
    packages = {}
    if path and path.exists():
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            if " - " in line:
                name, version = line.split(" - ", 1)
                packages[name.strip()] = version.strip()
    return packages


def read_kernel_config(path):
    values = {}
    if path and path.exists():
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("CONFIG_") and "=" in line:
                key, value = line.split("=", 1)
                values[key] = value
            elif line.startswith("# CONFIG_") and line.endswith(" is not set"):
                values[line[2:-11].strip()] = "n"
    return values


def write_diff(a_lines, b_lines, fromfile, tofile, path):
    diff = "".join(difflib.unified_diff(
        [x + "\n" for x in sorted(a_lines)], [x + "\n" for x in sorted(b_lines)],
        fromfile=fromfile, tofile=tofile, lineterm="\n",
    ))
    path.write_text(diff, encoding="utf-8")
    return diff


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir_a")
    ap.add_argument("dir_b")
    ap.add_argument("--out", default="ab-diff-report")
    ap.add_argument("--prepare-diff", default="")
    args = ap.parse_args()
    a, b = Path(args.dir_a), Path(args.dir_b)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    man_a = read_manifest(find_file(a, "sbe-manifest.txt", "*.manifest"))
    man_b = read_manifest(find_file(b, "sbe-manifest.txt", "*.manifest"))
    pkg_diff = write_diff(
        [f"{k} - {v}" for k, v in man_a.items()],
        [f"{k} - {v}" for k, v in man_b.items()],
        "probe-min A packages", "no-backports B packages", out / "packages.diff",
    )
    cfg_a = read_kernel_config(find_file(a, "kernel-config.txt"))
    cfg_b = read_kernel_config(find_file(b, "kernel-config.txt"))
    key_prefixes = (
        "CONFIG_ATH", "CONFIG_CFG80211", "CONFIG_MAC80211", "CONFIG_MT76",
        "CONFIG_NET", "CONFIG_ETHERNET", "CONFIG_PHY", "CONFIG_PCS",
        "CONFIG_MDIO", "CONFIG_PPE", "CONFIG_EDMA", "CONFIG_QCOM", "CONFIG_IPQ",
        "CONFIG_NSS", "CONFIG_PWM", "CONFIG_LEDS", "CONFIG_THERMAL", "CONFIG_HWMON",
        "CONFIG_CRYPTO", "CONFIG_GPIO", "CONFIG_PINCTRL", "CONFIG_BRIDGE",
        "CONFIG_VLAN", "CONFIG_INET", "CONFIG_IPV6", "CONFIG_DEBUG_FS",
    )
    keys = sorted(set(cfg_a) | set(cfg_b))
    key_diff_lines = []
    all_cfg_diff_lines = []
    for key in keys:
        va, vb = cfg_a.get(key, "<absent>"), cfg_b.get(key, "<absent>")
        if va != vb:
            line = f"{key}: A={va} B={vb}"
            all_cfg_diff_lines.append(line)
            if key.startswith(key_prefixes):
                key_diff_lines.append(line)
    (out / "kernel-config.diff").write_text("\n".join(all_cfg_diff_lines) + "\n", encoding="utf-8")
    (out / "kernel-config-key.diff").write_text("\n".join(key_diff_lines) + "\n", encoding="utf-8")

    prepare_diff = ""
    if args.prepare_diff and Path(args.prepare_diff).exists():
        prepare_diff = Path(args.prepare_diff).read_text(encoding="utf-8", errors="replace")
        (out / "prepare-sbe1v1k.diff").write_text(prepare_diff, encoding="utf-8")

    def only(one, two):
        return sorted(set(one) - set(two))

    summary = [
        "SBE1V1K A/B DIFF REPORT (static artifact comparison only; not a runtime guarantee)",
        f"A packages={len(man_a)} B packages={len(man_b)}",
        "A-only packages: " + (", ".join(only(man_a, man_b)) or "none"),
        "B-only packages: " + (", ".join(only(man_b, man_a)) or "none"),
        "package version changes:",
        pkg_diff if pkg_diff else "  none",
        "",
        f"kernel config changed keys: total={len(all_cfg_diff_lines)} key={len(key_diff_lines)}",
        "\n".join("  " + x for x in key_diff_lines) or "  none",
        "",
        "prepare-sbe1v1k.sh change summary:",
        prepare_diff[:12000] if prepare_diff else "  (prepare diff not supplied)",
    ]
    (out / "ab-diff-report.txt").write_text("\n".join(summary) + "\n", encoding="utf-8")
    (out / "ab-diff-report.json").write_text(json.dumps({
        "a_only_packages": only(man_a, man_b), "b_only_packages": only(man_b, man_a),
        "a_packages": man_a, "b_packages": man_b,
        "kernel_key_diff": key_diff_lines, "kernel_all_diff_count": len(all_cfg_diff_lines),
    }, indent=2), encoding="utf-8")
    print("\n".join(summary[:8]))


if __name__ == "__main__":
    main()
