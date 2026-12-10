#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# test-harx-inspect.sh — Synthetic fixture tests for p3s-harx-inspect.py (#60).
# Verifies offline read-only container handling (.zip, .tar.md5, .lz4, raw),
# path-traversal/symlink/repo-extract defenses, Odin MD5 checks, model
# provenance classification, and AArch64 HVC dispatch constant scanning.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(cd -- "${SCRIPT_DIR}/../.." && pwd)
TOOL="${SCRIPT_DIR}/p3s-harx-inspect.py"

if [ ! -x "${TOOL}" ]; then
	echo "FAIL: ${TOOL} missing or not executable" >&2
	exit 1
fi

TMPDIR_HOST=$(mktemp -d /tmp/p3s-harx-inspect-test.XXXXXX)
trap 'rm -rf "${TMPDIR_HOST}"' EXIT

python3 - "${TOOL}" "${TMPDIR_HOST}" "${REPO_ROOT}" <<'PYEOF'
import hashlib
import io
import json
import os
import stat
import struct
import subprocess
import sys
import tarfile
import zipfile
from pathlib import Path

tool = Path(sys.argv[1])
tmp = Path(sys.argv[2])
repo_root = Path(sys.argv[3])


def build_synthetic_harx(banner: bytes, include_hvcs: bool = True) -> bytes:
    buf = bytearray()
    # 16 bytes NOP padding + banner
    buf.extend(struct.pack("<I", 0xD503201F) * 4)
    if include_hvcs:
        # movz w0, #0x0108 ; movk w0, #0xc600, lsl #16 ; hvc #0
        buf.extend(struct.pack("<I", 0x52800000 | (0x0108 << 5) | 0))
        buf.extend(struct.pack("<I", 0x72A00000 | (0xC600 << 5) | 0))
        buf.extend(struct.pack("<I", 0xD4000002))
        # movz x1, #0x0100 ; movk x1, #0xc600, lsl #16 ; literal table word 0xc6000109
        buf.extend(struct.pack("<I", 0xD2800000 | (0x0100 << 5) | 1))
        buf.extend(struct.pack("<I", 0xF2A00000 | (0xC600 << 5) | 1))
        buf.extend(struct.pack("<I", 0xC6000109))
    buf.extend(banner)
    # Pad to 4-byte boundary
    while len(buf) % 4 != 0:
        buf.append(0)
    return bytes(buf)


def lz4_compress(raw: bytes) -> bytes:
    res = subprocess.run(["lz4", "-z", "-c", "-q"], input=raw, capture_output=True, check=True)
    return res.stdout


def make_tar(out_path: Path, entries: list[tuple[str, bytes, int]], add_md5: bool = False, bad_md5: bool = False) -> None:
    bio = io.BytesIO()
    with tarfile.open(fileobj=bio, mode="w") as tf:
        for name, data, ttype in entries:
            ti = tarfile.TarInfo(name=name)
            ti.type = ttype
            if ttype == tarfile.SYMTYPE:
                ti.linkname = "/etc/passwd"
                ti.size = 0
                tf.addfile(ti)
            else:
                ti.size = len(data)
                tf.addfile(ti, io.BytesIO(data))
    payload = bio.getvalue()
    if add_md5:
        digest = hashlib.md5(payload).hexdigest()
        if bad_md5:
            digest = "0" * 32
        payload += f"{digest}  {out_path.name.removesuffix('.md5')}\n".encode("ascii")
    out_path.write_bytes(payload)


def run_tool(*args: str, expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
    res = subprocess.run([sys.executable, str(tool), *args], capture_output=True, text=True)
    if expect_ok and res.returncode != 0:
        raise AssertionError(f"unexpected failure rc={res.returncode} args={args}\nstderr={res.stderr}\nstdout={res.stdout}")
    if not expect_ok and res.returncode == 0:
        raise AssertionError(f"expected failure rc!=0 args={args}\nstdout={res.stdout}")
    return res


# Case 1: Positive synthetic BL_G998BXXSJHZC2.tar.md5 -> lz4 harx.bin, HVC scan + disasm + extract_dir
harx_raw = build_synthetic_harx(b"H-Arx ver=0xe1200100 G998BXXSJHZC2 pd_desc\x00")
harx_lz4 = lz4_compress(harx_raw)
bl_md5 = tmp / "BL_G998BXXSJHZC2_synthetic.tar.md5"
make_tar(
    bl_md5,
    [
        ("sboot.bin.lz4", lz4_compress(b"dummy-sboot"), tarfile.REGTYPE),
        ("harx.bin.lz4", harx_lz4, tarfile.REGTYPE),
    ],
    add_md5=True,
)
extract_out = tmp / "private-out"
r1 = run_tool("--input", str(bl_md5), "--extract-dir", str(extract_out), "--disasm", "--json")
d1 = json.loads(r1.stdout)
assert d1["input"]["format"] == "tar", d1
assert d1["input"]["odin_tar_md5"] == "OK", d1
assert d1["harx"]["size_bytes"] == len(harx_raw), d1
assert d1["harx"]["sha256"] == hashlib.sha256(harx_raw).hexdigest(), d1
assert d1["provenance"]["provenance_status"] == "MODEL_MATCH_EVIDENCE", d1
fids = {(h["fid"], h["kind"]) for h in d1["hvc_hits"]}
assert ("0xc6000108", "aarch64-movz-movk") in fids, d1["hvc_hits"]
assert ("0xc6000100", "aarch64-movz-movk") in fids, d1["hvc_hits"]
assert ("0xc6000109", "literal-le32") in fids, d1["hvc_hits"]
assert (extract_out / "harx.bin").is_file()
assert (stat.S_IMODE((extract_out / "harx.bin").stat().st_mode)) == 0o600
assert len(d1["disasm_windows"]) >= 2, d1["disasm_windows"]
print("PASS: synthetic SM-G998B BL tar.md5 -> lz4 extract, Odin MD5 verify, provenance match, HVC scan & disasm")

# Case 2: Refuses overwriting extracted harx.bin unless --overwrite is passed
run_tool("--input", str(bl_md5), "--extract-dir", str(extract_out), expect_ok=False)
r2b = run_tool("--input", str(bl_md5), "--extract-dir", str(extract_out), "--overwrite")
assert "HARX_INSPECT_OK" in r2b.stdout
print("PASS: existing extracted harx.bin protected unless --overwrite specified")

# Case 3: Factory ZIP wrapping BL_*.tar.md5 in read-only mode (no --extract-dir)
fac_zip = tmp / "SM-G998B_synthetic_fac.zip"
with zipfile.ZipFile(fac_zip, "w") as zf:
    zf.write(bl_md5, arcname="BL_G998BXXSJHZC2_synthetic.tar.md5")
r3 = run_tool("--input", str(fac_zip), "--json")
d3 = json.loads(r3.stdout)
assert d3["input"]["format"] == "zip", d3
assert d3["harx"]["sha256"] == hashlib.sha256(harx_raw).hexdigest(), d3
assert d3["harx"]["extracted_to"] is None, d3
print("PASS: factory ZIP wrapping BL_*.tar.md5 inspected read-only without disk extract")

# Case 4: Model mismatch detection (SM-G991B o1s vs expected SM-G998B p3s)
g991_raw = build_synthetic_harx(b"H-Arx G991BXXU1AAAA\x00", include_hvcs=False)
g991_bin = tmp / "harx_g991b.bin"
g991_bin.write_bytes(g991_raw)
r4 = run_tool("--input", str(g991_bin), "--json")
d4 = json.loads(r4.stdout)
assert d4["provenance"]["provenance_status"] == "MODEL_MISMATCH", d4["provenance"]
print("PASS: non-p3s model (G991B) flagged as MODEL_MISMATCH")

# Case 5: Refuse --extract-dir inside Git repository
repo_sub = repo_root / "p3s-rescue" / "scripts" / "forbidden-out"
res_git = run_tool("--input", str(g991_bin), "--extract-dir", str(repo_sub), expect_ok=False)
assert "Git working tree" in res_git.stderr, res_git.stderr
assert not repo_sub.exists()
print("PASS: --extract-dir inside Git repository rejected fail-closed")

# Case 6: Reject Odin MD5 footer corruption
bad_md5_tar = tmp / "BL_bad_md5.tar.md5"
make_tar(bad_md5_tar, [("harx.bin", harx_raw, tarfile.REGTYPE)], add_md5=True, bad_md5=True)
res_md5 = run_tool("--input", str(bad_md5_tar), expect_ok=False)
assert "Odin MD5 footer mismatch" in res_md5.stderr
print("PASS: corrupted Odin MD5 footer fails closed")

# Case 7: Reject tar path traversal ('../evil') and tar symlink members
trav_tar = tmp / "BL_traversal.tar"
make_tar(trav_tar, [("../evil", b"x", tarfile.REGTYPE), ("harx.bin", harx_raw, tarfile.REGTYPE)])
res_trav = run_tool("--input", str(trav_tar), expect_ok=False)
assert "path traversal" in res_trav.stderr

sym_tar = tmp / "BL_symlink.tar"
make_tar(sym_tar, [("harx.bin", b"", tarfile.SYMTYPE)])
res_sym = run_tool("--input", str(sym_tar), expect_ok=False)
assert "non-regular tar member rejected" in res_sym.stderr
print("PASS: tar path traversal and symlink members rejected fail-closed")

# Case 8: Reject zip path traversal ('../evil.tar.md5') and zip symlink member
trav_zip = tmp / "evil_trav.zip"
with zipfile.ZipFile(trav_zip, "w") as zf:
    zf.writestr("../BL_G998B_evil.tar.md5", b"not-a-tar")
res_zt = run_tool("--input", str(trav_zip), expect_ok=False)
assert "path traversal" in res_zt.stderr

sym_zip = tmp / "evil_sym.zip"
with zipfile.ZipFile(sym_zip, "w") as zf:
    zi = zipfile.ZipInfo("BL_G998B_sym.tar")
    zi.create_system = 3
    zi.external_attr = (stat.S_IFLNK | 0o777) << 16
    zf.writestr(zi, b"/etc/passwd")
res_zs = run_tool("--input", str(sym_zip), expect_ok=False)
assert "symlink member rejected" in res_zs.stderr
print("PASS: zip path traversal and symlink members rejected fail-closed")

# Case 9: Reject missing harx.bin inside BL tar and missing input file
no_harx_tar = tmp / "BL_G973F_no_harx.tar"
make_tar(no_harx_tar, [("uh.bin", b"dummy", tarfile.REGTYPE)])
res_nh = run_tool("--input", str(no_harx_tar), expect_ok=False)
assert "does not contain harx.bin" in res_nh.stderr
run_tool("--input", str(tmp / "nonexistent.bin"), expect_ok=False)
print("PASS: missing harx.bin in BL archive and missing input fail cleanly")
print("ALL_TESTS_PASSED (9)")
PYEOF
