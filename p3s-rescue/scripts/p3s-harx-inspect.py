#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Read-only offline inspection helper for Samsung SM-G998B (p3s) HARX/BL artifacts.

Accepts an explicitly provided local factory ZIP, Odin BL tar/tar.md5,
LZ4-compressed harx.bin.lz4, or raw/ELF harx.bin file. Never fetches over the
network, rejects path traversal / unsafe archive links, refuses extracting into
a Git working tree, reports SHA-256 hashes, format, model/version provenance vs.
mb011 (SM-G998B G998BXXSJHZC2, v83 H-Arx ver=0xe1200100), and scans AArch64 code
for Exynos HARX HVC dispatch constants (0xC6000108, 0xC6000100, etc.).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import posixpath
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import tarfile
import zipfile
from dataclasses import dataclass, asdict
from pathlib import Path
from typing import Dict, List, Optional, Tuple

MAX_BL_TAR_BYTES = 128 * 1024 * 1024
MAX_HARX_COMPRESSED_BYTES = 16 * 1024 * 1024
MAX_HARX_RAW_BYTES = 16 * 1024 * 1024
CHUNK_SIZE = 1024 * 1024

EXPECTED_MODEL = "SM-G998B"
EXPECTED_CODENAME = "p3s"
EXPECTED_BOOTLOADER_PREFIX = "G998B"
EXPECTED_V83_HARX_VER = "0xe1200100"

TARGET_HVCS: Dict[int, str] = {
    0xC6000020: "GET_HARX_INFO",
    0xC6000043: "GET_EL2_LOG",
    0xC6000100: "SET_S2MPU",
    0xC6000102: "REQUEST_FW_STAGE2_AP",
    0xC6000108: "BACKUP_RESTORE_S2MPU",
    0xC6000109: "GET_S2MPU_PD_BITMAP",
    0xC6000110: "VERIFY_SUBSYSTEM_FW",
    0xC6000120: "CHECK_STAGE2_ENABLE",
    0xC6000121: "CHECK_S2MPU_ENABLE",
}

MODEL_TOKEN_RE = re.compile(r"(SM-[A-Z0-9]{4,8}|[A-Z]\d{3}[A-Z][A-Z0-9]{5,12})")
HARX_BANNER_RE = re.compile(
    rb"(?:H-Arx|HARX|harx|Exynos\s*2100|exynos2100|S2MPU|pd_desc|0xe120\d{4}|G998B[A-Z0-9]+|G991B[A-Z0-9]+|G973F[A-Z0-9]+)"
)


class InspectError(Exception):
    """Fail-closed inspection error."""


@dataclass
class HvcHit:
    fid: str
    name: str
    offset: int
    kind: str
    register: Optional[str] = None
    pair_offset: Optional[int] = None


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(CHUNK_SIZE)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def is_inside_git_repo(path: Path) -> bool:
    cur = path.resolve()
    for cand in (cur, *cur.parents):
        if (cand / ".git").exists():
            return True
    return False


def validate_safe_member_path(raw_name: str) -> str:
    """Reject empty names, absolute paths, backslashes, NULs, and '..' segments."""
    if not raw_name or "\x00" in raw_name or "\\" in raw_name:
        raise InspectError(f"unsafe archive member name: {raw_name!r}")
    if raw_name.startswith("/"):
        raise InspectError(f"absolute archive member path rejected: {raw_name!r}")
    parts = [p for p in raw_name.split("/") if p not in ("", ".")]
    if not parts or any(p == ".." for p in parts):
        raise InspectError(f"path traversal archive member rejected: {raw_name!r}")
    return posixpath.basename(posixpath.normpath("/".join(parts)))


def copy_bounded_stream(src, dst_path: Path, max_bytes: int, label: str) -> int:
    total = 0
    with dst_path.open("wb") as out:
        while True:
            chunk = src.read(min(CHUNK_SIZE, max_bytes - total + 1))
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise InspectError(
                    f"{label} exceeds maximum allowed size ({max_bytes} bytes)"
                )
            out.write(chunk)
    os.chmod(dst_path, 0o600)
    return total


def verify_odin_tar_md5(path: Path) -> Tuple[str, Optional[str]]:
    """Verify optional Samsung Odin trailing MD5 footer without full RAM load."""
    size = path.stat().st_size
    tail_len = min(size, 4096)
    with path.open("rb") as fh:
        fh.seek(size - tail_len)
        tail = fh.read(tail_len)
    m = re.search(rb"([0-9a-fA-F]{32})\s{1,2}([^\r\n\x00]+)\r?\n\x00*$", tail)
    if not m:
        return ("absent", None)
    tar_end = size - tail_len + m.start()
    if tar_end <= 0 or (tar_end % 512) != 0:
        return ("absent", None)
    expected_md5 = m.group(1).decode("ascii").lower()
    h = hashlib.md5()
    rem = tar_end
    with path.open("rb") as fh:
        while rem > 0:
            chunk = fh.read(min(CHUNK_SIZE, rem))
            if not chunk:
                break
            h.update(chunk)
            rem -= len(chunk)
    actual_md5 = h.hexdigest()
    if actual_md5 != expected_md5:
        raise InspectError(
            f"Odin MD5 footer mismatch for {path.name}: expected {expected_md5}, got {actual_md5}"
        )
    return ("OK", expected_md5)


def extract_from_zip(zip_path: Path, work_dir: Path) -> Tuple[Path, str, List[str]]:
    """Safely extract only BL_*.tar(.md5) or harx.bin(.lz4) from a factory zip."""
    try:
        zf = zipfile.ZipFile(zip_path, "r")
    except zipfile.BadZipFile as exc:
        raise InspectError(f"invalid zip archive: {exc}") from exc

    names: List[str] = []
    chosen_info: Optional[zipfile.ZipInfo] = None
    chosen_base = ""
    with zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            mode = info.external_attr >> 16
            if stat.S_ISLNK(mode):
                raise InspectError(f"symlink member rejected in zip: {info.filename!r}")
            base = validate_safe_member_path(info.filename)
            names.append(base)
            if chosen_info is None and (
                (base.startswith("BL_") and (base.endswith(".tar.md5") or base.endswith(".tar")))
                or base in ("harx.bin", "harx.bin.lz4")
            ):
                chosen_info = info
                chosen_base = base
        if chosen_info is None:
            raise InspectError("zip contains no BL_*.tar(.md5) or harx.bin(.lz4) member")
        limit = MAX_HARX_RAW_BYTES if chosen_base.startswith("harx.") else MAX_BL_TAR_BYTES
        if chosen_info.file_size > limit:
            raise InspectError(f"zip member {chosen_base} exceeds size cap ({limit} bytes)")
        out_path = work_dir / chosen_base
        with zf.open(chosen_info, "r") as src:
            copy_bounded_stream(src, out_path, limit, chosen_base)
    return out_path, chosen_base, names


def extract_from_tar(tar_path: Path, work_dir: Path) -> Tuple[Path, str, List[str], str]:
    """Verify archive safety and extract only harx.bin or harx.bin.lz4."""
    md5_status, _ = verify_odin_tar_md5(tar_path)
    members: List[str] = []
    target_member: Optional[tarfile.TarInfo] = None
    target_base = ""
    try:
        with tarfile.open(tar_path, "r:") as tf:
            for ti in tf:
                if ti.isdir():
                    continue
                if not ti.isreg():
                    raise InspectError(
                        f"non-regular tar member rejected ({ti.type!r}): {ti.name!r}"
                    )
                base = validate_safe_member_path(ti.name)
                members.append(base)
                if base in ("harx.bin", "harx.bin.lz4") and target_member is None:
                    target_member = ti
                    target_base = base
            if target_member is None:
                raise InspectError(
                    f"tar archive does not contain harx.bin or harx.bin.lz4 (members={members})"
                )
            limit = (
                MAX_HARX_COMPRESSED_BYTES
                if target_base.endswith(".lz4")
                else MAX_HARX_RAW_BYTES
            )
            if target_member.size > limit:
                raise InspectError(f"tar member {target_base} exceeds size cap ({limit} bytes)")
            src = tf.extractfile(target_member)
            if src is None:
                raise InspectError(f"unable to read tar member {target_base}")
            out_path = work_dir / target_base
            with src:
                copy_bounded_stream(src, out_path, limit, target_base)
    except tarfile.TarError as exc:
        raise InspectError(f"invalid tar archive {tar_path.name}: {exc}") from exc
    return out_path, target_base, members, md5_status


def decompress_lz4(lz4_path: Path, out_raw: Path) -> None:
    if lz4_path.stat().st_size > MAX_HARX_COMPRESSED_BYTES:
        raise InspectError(f"lz4 input exceeds {MAX_HARX_COMPRESSED_BYTES} bytes")
    lz4_bin = shutil.which("lz4")
    if not lz4_bin:
        raise InspectError("lz4 tool not found in PATH")
    proc = subprocess.Popen(
        [lz4_bin, "-d", "-c", "-q", str(lz4_path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert proc.stdout is not None and proc.stderr is not None
    try:
        copy_bounded_stream(proc.stdout, out_raw, MAX_HARX_RAW_BYTES, lz4_path.name)
    except InspectError:
        proc.kill()
        proc.wait(timeout=5)
        out_raw.unlink(missing_ok=True)
        raise
    stderr_bytes = proc.stderr.read(4096)
    rc = proc.wait(timeout=30)
    if rc != 0 or not out_raw.is_file():
        out_raw.unlink(missing_ok=True)
        raise InspectError(
            f"lz4 decompression failed: {stderr_bytes.decode('utf-8', errors='replace').strip()}"
        )


def detect_container(path: Path) -> str:
    head = path.open("rb").read(8)
    name = path.name.lower()
    if head[:4] == b"PK\x03\x04":
        return "zip"
    if head[:4] == b"\x04\x22\x4d\x18":
        return "lz4"
    if tarfile.is_tarfile(path):
        return "tar"
    if name.endswith(".tar.md5") or name.endswith(".tar"):
        raise InspectError(f"expected tar archive but format check failed: {path.name}")
    if head[:4] == b"\x7fELF":
        return "elf"
    return "raw"


def parse_elf64_meta(data: bytes) -> Dict[str, object]:
    if len(data) < 64 or data[:4] != b"\x7fELF":
        return {"format": "raw-binary"}
    ei_class = data[4]
    ei_data = data[5]
    if ei_class != 2 or ei_data != 1:
        return {"format": f"elf-class{ei_class}-data{ei_data}"}
    e_machine, _e_ver, e_entry = struct.unpack_from("<HIQ", data, 18)
    return {
        "format": "elf64-aarch64" if e_machine == 183 else f"elf64-machine-{e_machine}",
        "e_machine": e_machine,
        "e_entry": hex(e_entry),
    }


def extract_provenance(tokens: List[str], raw_data: bytes) -> Dict[str, object]:
    found_tokens: List[str] = []
    for tok in tokens:
        for m in MODEL_TOKEN_RE.findall(tok):
            if m not in found_tokens:
                found_tokens.append(m)

    matched_banners: List[str] = []
    for m in HARX_BANNER_RE.finditer(raw_data):
        start = max(0, m.start() - 24)
        end = min(len(raw_data), m.end() + 48)
        snippet = raw_data[start:end].decode("ascii", errors="ignore")
        cleaned = re.sub(r"[^ -~]+", " ", snippet).strip()
        if cleaned and cleaned not in matched_banners:
            matched_banners.append(cleaned[:96])
        if len(matched_banners) >= 12:
            break

    banner_text = " ".join(matched_banners)
    token_text = " ".join(found_tokens) + " " + banner_text
    has_g998b = EXPECTED_MODEL in token_text or EXPECTED_BOOTLOADER_PREFIX in token_text
    has_other_model = bool(re.search(r"(SM-G991B|G991B|SM-G973F|G973F|SM-G998U)", token_text))
    if has_other_model and not has_g998b:
        status = "MODEL_MISMATCH"
    elif has_g998b:
        status = "MODEL_MATCH_EVIDENCE"
    else:
        status = "UNVERIFIED"

    return {
        "expected_target": f"{EXPECTED_MODEL} ({EXPECTED_CODENAME}, v83 {EXPECTED_V83_HARX_VER})",
        "provenance_status": status,
        "model_build_tokens": found_tokens,
        "harx_header_clues": matched_banners,
    }


def scan_hvc_references(data: bytes) -> List[HvcHit]:
    hits: List[HvcHit] = []
    seen = set()

    for off in range(0, len(data) - 3, 4):
        word = struct.unpack_from("<I", data, off)[0]
        if word in TARGET_HVCS:
            key = (word, off, "literal-le32")
            if key not in seen:
                seen.add(key)
                hits.append(HvcHit(hex(word), TARGET_HVCS[word], off, "literal-le32"))

    # Match AArch64 MOVZ Rd, #imm16 followed closely by MOVK Rd, #0xc600, LSL #16.
    low_targets = {fid & 0xFFFF: fid for fid in TARGET_HVCS}
    recent_movz: Dict[int, Tuple[int, int]] = {}
    for off in range(0, len(data) - 3, 4):
        insn = struct.unpack_from("<I", data, off)[0]
        op = insn & 0xFFE00000
        rd = insn & 0x1F
        imm16 = (insn >> 5) & 0xFFFF
        if op in (0x52800000, 0xD2800000):  # MOVZ Wd/Xd, #imm16
            recent_movz[rd] = (off, imm16)
        elif op in (0x72A00000, 0xF2A00000) and imm16 == 0xC600:  # MOVK Wd/Xd, #0xc600, LSL #16
            prev = recent_movz.get(rd)
            if prev is not None and off - prev[0] <= 32 and prev[1] in low_targets:
                fid = low_targets[prev[1]]
                reg_prefix = "x" if (insn & 0x80000000) else "w"
                key = (fid, prev[0], "aarch64-movz-movk")
                if key not in seen:
                    seen.add(key)
                    hits.append(
                        HvcHit(
                            hex(fid),
                            TARGET_HVCS[fid],
                            prev[0],
                            "aarch64-movz-movk",
                            register=f"{reg_prefix}{rd}",
                            pair_offset=off,
                        )
                    )
    return sorted(hits, key=lambda h: (h.offset, h.fid))


def disasm_windows(raw_path: Path, fmt: str, hits: List[HvcHit]) -> List[Dict[str, object]]:
    objdump = shutil.which("aarch64-linux-gnu-objdump") or shutil.which("objdump")
    if not objdump or not hits:
        return []
    windows: List[Dict[str, object]] = []
    cmd_base = [objdump]
    if fmt.startswith("elf64"):
        cmd_base += ["-d", str(raw_path)]
    else:
        cmd_base += ["-D", "-b", "binary", "-m", "aarch64", str(raw_path)]
    res = subprocess.run(cmd_base, capture_output=True, text=True, timeout=30)
    if res.returncode != 0:
        return []
    lines = res.stdout.splitlines()
    for hit in hits[:8]:
        pat = re.compile(rf"^\s*0*{hit.offset:x}:\s")
        for idx, line in enumerate(lines):
            if pat.search(line):
                lo = max(0, idx - 3)
                hi = min(len(lines), idx + 8)
                windows.append(
                    {
                        "fid": hit.fid,
                        "offset": hex(hit.offset),
                        "lines": lines[lo:hi],
                    }
                )
                break
    return windows


def inspect_input(
    input_path: Path,
    extract_dir: Optional[Path],
    overwrite: bool,
    with_disasm: bool,
) -> Dict[str, object]:
    if not input_path.is_file():
        raise InspectError(f"input file does not exist: {input_path}")
    if extract_dir is not None and is_inside_git_repo(extract_dir):
        raise InspectError(
            f"refusing --extract-dir inside a Git working tree: {extract_dir}"
        )

    outer_sha = sha256_file(input_path)
    outer_size = input_path.stat().st_size
    outer_fmt = detect_container(input_path)
    provenance_tokens = [input_path.name]
    odin_md5_status = "n/a"
    tar_members: List[str] = []

    with tempfile.TemporaryDirectory(prefix="p3s-harx-inspect-") as tmp:
        tmp_dir = Path(tmp)
        cur_path = input_path
        cur_fmt = outer_fmt

        if cur_fmt == "zip":
            cur_path, zip_member, _zip_names = extract_from_zip(cur_path, tmp_dir)
            provenance_tokens.append(zip_member)
            cur_fmt = detect_container(cur_path)

        if cur_fmt == "tar":
            cur_path, tar_member, tar_members, odin_md5_status = extract_from_tar(
                cur_path, tmp_dir
            )
            provenance_tokens.append(tar_member)
            cur_fmt = detect_container(cur_path)

        if cur_fmt == "lz4":
            raw_path = tmp_dir / "harx.bin"
            decompress_lz4(cur_path, raw_path)
            cur_path = raw_path
        elif cur_fmt not in ("elf", "raw"):
            raise InspectError(f"unsupported inner format for harx payload: {cur_fmt}")

        raw_size = cur_path.stat().st_size
        if raw_size > MAX_HARX_RAW_BYTES:
            raise InspectError(f"harx binary exceeds size cap ({MAX_HARX_RAW_BYTES} bytes)")
        raw_sha = sha256_file(cur_path)
        raw_data = cur_path.read_bytes()
        elf_meta = parse_elf64_meta(raw_data)
        provenance = extract_provenance(provenance_tokens, raw_data)
        hits = scan_hvc_references(raw_data)
        disasm = (
            disasm_windows(cur_path, str(elf_meta["format"]), hits) if with_disasm else []
        )

        extracted_to: Optional[str] = None
        if extract_dir is not None:
            extract_dir.mkdir(parents=True, exist_ok=True)
            os.chmod(extract_dir, 0o700)
            dest = extract_dir / "harx.bin"
            if dest.exists() and not overwrite:
                raise InspectError(
                    f"destination exists (pass --overwrite to replace): {dest}"
                )
            shutil.copyfile(cur_path, dest)
            os.chmod(dest, 0o600)
            extracted_to = str(dest)

    return {
        "input": {
            "path": str(input_path),
            "format": outer_fmt,
            "size_bytes": outer_size,
            "sha256": outer_sha,
            "odin_tar_md5": odin_md5_status,
            "bl_tar_members": tar_members,
        },
        "harx": {
            "size_bytes": raw_size,
            "sha256": raw_sha,
            "extracted_to": extracted_to,
            **elf_meta,
        },
        "provenance": provenance,
        "hvc_hits": [asdict(h) for h in hits],
        "disasm_windows": disasm,
    }


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description="Read-only offline inspection helper for SM-G998B HARX/BL artifacts."
    )
    ap.add_argument("--input", required=True, help="Explicit local firmware/harx path")
    ap.add_argument(
        "--extract-dir",
        help="Optional private non-repo dir to save extracted harx.bin (mode 0600)",
    )
    ap.add_argument(
        "--overwrite",
        action="store_true",
        help="Overwrite existing harx.bin in --extract-dir",
    )
    ap.add_argument(
        "--disasm",
        action="store_true",
        help="Include bounded objdump disassembly windows around HVC hits",
    )
    ap.add_argument("--json", action="store_true", help="Emit machine-readable JSON")
    args = ap.parse_args(argv)

    try:
        report = inspect_input(
            Path(args.input),
            Path(args.extract_dir) if args.extract_dir else None,
            args.overwrite,
            args.disasm,
        )
    except InspectError as exc:
        print(f"HARX_INSPECT_ERR: {exc}", file=sys.stderr)
        return 1

    if args.json:
        print(json.dumps(report, indent=2))
        return 0

    inp = report["input"]
    harx = report["harx"]
    prov = report["provenance"]
    print(f"INPUT: path={inp['path']} format={inp['format']} size={inp['size_bytes']} sha256={inp['sha256']}")
    print(f"ODIN_TAR_MD5: {inp['odin_tar_md5']}")
    if inp["bl_tar_members"]:
        print(f"BL_TAR_MEMBERS: {', '.join(inp['bl_tar_members'])}")
    print(
        f"HARX: format={harx['format']} size={harx['size_bytes']} sha256={harx['sha256']} extracted={harx['extracted_to'] or 'none'}"
    )
    print(
        f"PROVENANCE: status={prov['provenance_status']} target={prov['expected_target']} tokens={prov['model_build_tokens']}"
    )
    for hit in report["hvc_hits"]:
        print(
            f"HVC_HIT: fid={hit['fid']} ({hit['name']}) off=0x{hit['offset']:x} kind={hit['kind']}"
            + (f" reg={hit['register']}" if hit["register"] else "")
        )
    if report["disasm_windows"]:
        for win in report["disasm_windows"]:
            print(f"--- DISASM {win['fid']} @ {win['offset']} ---")
            for line in win["lines"]:
                print(line)
    print(f"HARX_INSPECT_OK hvc_hits={len(report['hvc_hits'])} status={prov['provenance_status']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
