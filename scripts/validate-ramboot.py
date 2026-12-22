#!/usr/bin/env python3
"""Static guard for the single SBE1V1K Linux 7.3 RAM-boot FIT artifact."""
import gzip
import importlib.util
import json
import os
import struct
import sys
import tempfile
from pathlib import Path

MAX_BYTES = 256 * 1024 * 1024
EXPECTED_LOAD = 0x42200000


def load_parser():
    path = Path(__file__).with_name("validate-sbe1v1k.py")
    spec = importlib.util.spec_from_file_location("sbe_validator", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main():
    artifact = Path(sys.argv[1])
    v = load_parser()
    checks = []
    notes = []

    def check(ok, name, detail=""):
        checks.append({"ok": bool(ok), "name": name, "detail": str(detail)})
        print(f"[{'PASS' if ok else 'FAIL'}] {name}" + (f": {detail}" if detail else ""))

    check(artifact.is_file(), "initramfs FIT artifact exists", artifact.name)
    size = artifact.stat().st_size
    check(size <= MAX_BYTES, "artifact <= 256 MiB", f"{size} bytes")
    check(artifact.name.endswith("-askey_sbe1v1k-initramfs-fit-uImage.itb"),
          "artifact filename is askey_sbe1v1k initramfs-fit-uImage.itb", artifact.name)
    check(not artifact.name.endswith(".bin"), "artifact is not sysupgrade/factory .bin")
    check("chainloader" not in artifact.name.lower(), "artifact is not chainloader")

    fit = v.parse_fdt(artifact)
    raw = artifact.read_bytes()
    magic, totalsize = struct.unpack_from(">II", raw, 0)
    check(magic == 0xD00DFEED and totalsize == size,
          "FIT header magic/totalsize matches file", f"magic=0x{magic:08x} totalsize={totalsize}")
    configs = [n for n in fit["nodes"] if n.startswith("/configurations/")
               and "/" not in n[len("/configurations/"):]]
    check(bool(configs), "FIT has default configuration candidate(s)", configs)
    default_root = fit["props"].get("/configurations", {})
    default_name = default_root.get("default", b"").rstrip(b"\0").decode(errors="replace")
    default_node = "/configurations/" + default_name
    check(default_name != "" and default_node in configs,
          "FIT default configuration resolves", default_name)
    cfg = fit["props"].get(default_node, {})

    def ref(name):
        return cfg.get(name, b"").rstrip(b"\0").decode(errors="replace")

    kernel_ref, fdt_ref = ref("kernel"), ref("fdt")
    kernel_node, fdt_node = "/images/" + kernel_ref, "/images/" + fdt_ref
    check(kernel_ref != "" and kernel_node in fit["props"],
          "default configuration kernel image exists", kernel_ref)
    check(fdt_ref != "" and fdt_node in fit["props"],
          "default configuration FDT image exists", fdt_ref)
    kp = fit["props"].get(kernel_node, {})
    fp = fit["props"].get(fdt_node, {})
    kdata = kp.get("data", b"")
    fdt_data = fp.get("data", b"")
    check(bool(kdata) and bool(fdt_data), "kernel and FDT data are inline in FIT",
          f"kernel={len(kdata)} fdt={len(fdt_data)} bytes")
    check(kp.get("arch", b"").rstrip(b"\0") == b"arm64", "FIT kernel arch arm64",
          kp.get("arch", b"").rstrip(b"\0").decode(errors="replace"))

    def prop_int(props, name):
        value = props.get(name)
        if value is None or len(value) not in (4, 8):
            return None
        return int.from_bytes(value, "big")

    load, entry = prop_int(kp, "load"), prop_int(kp, "entry")
    check(load == EXPECTED_LOAD, "FIT kernel load == 0x42200000",
          f"0x{load:x}" if load is not None else "missing")
    check(entry == EXPECTED_LOAD, "FIT kernel entry == 0x42200000",
          f"0x{entry:x}" if entry is not None else "missing")
    notes.append(f"FIT kernel: load={load:#x} entry={entry:#x} compression={kp.get('compression', b'').rstrip(chr(0).encode()).decode(errors='replace')}")
    notes.append(f"FIT config: default={default_name} kernel={kernel_ref} fdt={fdt_ref}")
    for label, props in (("kernel", kp), ("fdt", fp)):
        for key in ("load", "entry"):
            val = prop_int(props, key)
            notes.append(f"FIT {label} {key}: {hex(val) if val is not None else '<not specified>'}")

    image = b""
    try:
        image = gzip.decompress(kdata)
        check(len(image) > 0, "FIT gzip kernel data decompresses", f"{len(image)} bytes")
    except Exception as exc:
        check(False, "FIT gzip kernel data decompresses", str(exc))
    if load is not None and image:
        if os.environ.get("EXPECT_EARLYCON") == "1":
            cmdline = b"earlycon=msm_serial_dm,0x78b1000 console=ttyMSM0,115200n8"
            check(cmdline in image,
                  "forced built-in earlycon cmdline is embedded in kernel Image",
                  "earlycon=msm_serial_dm,0x78b1000 console=ttyMSM0,115200n8")
            notes.append("earlycon diagnostic: built-in forced cmdline string present in decompressed kernel Image")
        if os.environ.get("EXPECT_NETCONSOLE") == "1":
            cmdline = b"netconsole=6666@192.168.255.1/lan1,6666@255.255.255.255/ console=ttyMSM0,115200n8"
            check(cmdline in image,
                  "forced built-in netconsole UDP6666 cmdline is embedded in kernel Image",
                  "netconsole=6666@192.168.255.1/lan1,6666@255.255.255.255/ console=ttyMSM0,115200n8")
            check(b"earlycon=msm_serial_dm,0x78b1000" not in image,
                  "earlycon diagnostic token is absent from netconsole-only build")
            # KALLSYMS stores names compressed, so use raw rodata string
            # literals from drivers/net/netconsole.c and net/core/netpoll.c.
            # All three are absent from the previous non-netconsole Image.
            markers = (
                b"network logging started\n",
                b"netconsole: dropping message, requested skb len",
                b"%s doesn't support polling, aborting\n",
            )
            check(all(m in image for m in markers),
                  "built-in netconsole/netpoll rodata markers are present in decompressed Image",
                  [m in image for m in markers])
            notes.append("netconsole diagnostic: built-in forced UDP6666 cmdline present; earlycon token absent")
            wrt = Path(sys.argv[2]) if len(sys.argv) > 2 else None
            cfgs = sorted((wrt / "build_dir").glob("target-*/linux-qualcommbe_ipq95xx/linux-*/.config")) if wrt else []
            check(len(cfgs) == 1, "one final built kernel .config found", [str(x) for x in cfgs])
            if len(cfgs) == 1:
                actual = {}
                for line in cfgs[0].read_text(errors="replace").splitlines():
                    if line.startswith("CONFIG_") and "=" in line:
                        key, val = line.split("=", 1)
                        actual[key] = val
                    elif line.startswith("# CONFIG_") and line.endswith(" is not set"):
                        actual[line[2:-11]] = "n"
                expected = {
                    "CONFIG_NETCONSOLE": "y",
                    "CONFIG_NETPOLL": "y",
                    "CONFIG_NET_POLL_CONTROLLER": "y",
                    "CONFIG_NETCONSOLE_DYNAMIC": "n",
                    "CONFIG_NETCONSOLE_EXTENDED_LOG": "n",
                    "CONFIG_MHI_BUS_PCI_GENERIC": "n",
                    "CONFIG_QCOM_PPE": "m",
                }
                for key, want in expected.items():
                    got = actual.get(key, "<absent>")
                    okval = (got == want) or (want == "n" and key not in actual)
                    check(okval, f"final kernel .config {key}={want}", f"actual={got}")
                    notes.append(f"actual kernel .config: {key}={got}")
        kend = load + len(image)
        notes.append(f"kernel runtime RAM range: {load:#x}..{kend:#x} ({len(image)} bytes, gzip input {len(kdata)})")
        emb = fdt_data
        try:
            with tempfile.NamedTemporaryFile(suffix=".dtb", delete=False) as tmp:
                tmp.write(emb)
                tmp_path = Path(tmp.name)
            dtb = v.parse_fdt(tmp_path)
            tmp_path.unlink(missing_ok=True)
        except Exception as exc:
            check(False, "embedded FDT data parses", str(exc))
            dtb = None
        if dtb is not None:
            reserved = []
            for node in dtb["nodes"]:
                if not node.startswith("/reserved-memory/"):
                    continue
                reg = dtb["props"].get(node, {}).get("reg")
                if reg is None or len(reg) != 16:
                    continue
                base, length = struct.unpack(">QQ", reg)
                reserved.append((node, base, base + length))
                notes.append(f"reserved {node}: {base:#x}..{base+length:#x} ({length} bytes)")
                overlap = load < base + length and base < kend
                check(not overlap, f"kernel runtime does not overlap {node}",
                      f"kernel {load:#x}..{kend:#x} reserved {base:#x}..{base+length:#x}")
            if reserved:
                first = min(reserved, key=lambda x: x[1])
                gap = first[1] - kend
                notes.append(f"gap after kernel range to first reserved {first[0]}: {gap} bytes ({gap/1048576:.2f} MiB)")
                check(gap >= 0, "kernel image ends below first reserved RAM region", f"gap={gap}")
            else:
                check(False, "DTB contains reserved-memory ranges", "none parsed")
    print("--- RAMBOOT SUMMARY ---")
    for line in notes:
        print(line)
    failed = [c for c in checks if not c["ok"]]
    print(f"checks={len(checks)} failed={len(failed)} size={size} artifact_sha256=",
          __import__("hashlib").sha256(raw).hexdigest())
    (artifact.parent / "ramboot-validation.json").write_text(
        json.dumps({"checks": checks, "notes": notes, "size": size}, indent=2), encoding="utf-8")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
