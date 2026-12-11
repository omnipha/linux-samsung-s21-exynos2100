#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# build-omnipha-debs.sh — Check origin/main of deck, keel, and rudder against
# the newest omnipha-debs-vN staging directory and rebuild any updated
# component for Debian 13 (trixie) arm64 into omnipha-debs-v(N+1) (#70).
#
# Reused v9/v10 Debian 13 (trixie) arm64 chroot build recipe (omnipha-chroot):
#   Exports clean git archive of origin/main into /build/<comp>-deb-v(N+1),
#   reuses cached Meson subprojects if present in prior build dirs, mounts
#   proc/sys/devpts cleanly for chroot execution, and builds with:
#   - deck:   DEB_BUILD_OPTIONS="nocheck parallel=<J>"
#             DEB_BUILD_PROFILES="pkg.deck.nolib pkg.deck.nopintool pkg.deck.unlocked nodoc"
#             -> runtime debs: deck, deck-common, deck-mobile-tweaks, deck-plugins
#   - keel:   DEB_BUILD_OPTIONS="nocheck parallel=<J>"
#             DEB_BUILD_PROFILES="pkg.keel.embedwlroots pkg.keel.privatewayland nodoc"
#             PKG_CONFIG_PATH="/build/wayland-1.24-dev/opt/omnipha/lib/aarch64-linux-gnu/pkgconfig:/opt/omnipha/share/pkgconfig"
#             PATH="/build/wayland-1.24-dev/opt/omnipha/bin:..."
#             -> runtime deb: keel
#   - rudder: DEB_BUILD_OPTIONS="nocheck parallel=<J>"
#             DEB_BUILD_PROFILES="pkg.rudder.nouim nodoc nocheck"
#             -> runtime debs: rudder, rudder-common
#   Stages all 7 runtime .debs (excluding dbgsym/dev/doc) into
#   <debs-root>/omnipha-debs-v(N+1) with SHA256SUMS, Packages.gz, and
#   SOURCES.txt (recording origin/main SHAs and changelog versions).
#   Does NOT modify debian/changelog or push to any component repository; prints
#   NEEDS_REVISION_BUMP if commits landed on origin/main without a changelog bump.
#
# Usage:
#   p3s-rescue/scripts/build-omnipha-debs.sh [--check-only] [--debs-root PATH] [--headless-e2e]
#
# Options:
#   --check-only       Fetch origin/main and compare only; exit 0 if UP_TO_DATE,
#                      exit 10 if an update or revision bump is needed
#   --debs-root PATH   Parent directory holding omnipha-debs-vN
#                      (default: ${P3S_DATA_ROOT:-/home/user/phone-second-life-data}/mb011/build)
#   --headless-e2e     Run test-omnipha-headless-e2e.sh on the staged .debs before
#                      finalizing omnipha-debs-v(N+1) and printing BUILD_READY (default off)
#   -h, --help         Show this help
#
# Exit codes:
#   0  = UP_TO_DATE or BUILD_READY <dir> succeeded
#   1  = build or verification error
#   2  = invalid CLI usage
#   10 = update needed (under --check-only)
#   12 = NEEDS_REVISION_BUMP (un-bumped commits on origin/main in build mode)

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=p3s-data-root.sh
. "${SCRIPT_DIR}/p3s-data-root.sh"
CHECK_ONLY=0
HEADLESS_E2E=0
DEBS_ROOT="${P3S_DEBS_ROOT:-$(p3s_mb011_path "build")}"
DECK_REPO="${P3S_DECK_REPO:-${HOME}/github_repos/deck}"
KEEL_REPO="${P3S_KEEL_REPO:-${HOME}/github_repos/keel}"
RUDDER_REPO="${P3S_RUDDER_REPO:-${HOME}/github_repos/rudder}"
CHROOT_DIR="${P3S_CHROOT_DIR:-$(p3s_mb011_path "build/omnipha-chroot")}"
BUILD_JOBS="${P3S_BUILD_JOBS:-6}"
BUILD_COMPONENT_CMD="${P3S_BUILD_COMPONENT_CMD:-}"
HEADLESS_E2E_CMD="${P3S_HEADLESS_E2E_CMD:-${SCRIPT_DIR}/test-omnipha-headless-e2e.sh}"
NO_FETCH="${P3S_NO_FETCH:-0}"

usage() {
	sed -n '2,46p' "$0"
}

refresh_subproject_wraps() {
	local dst_sub="$1"
	local -a sudo_cmd=()
	if [ ! -w "${dst_sub}" ]; then
		sudo_cmd=(sudo -n)
	fi

	"${sudo_cmd[@]}" python3 - "${dst_sub}" <<'PYEOF'
import configparser, pathlib, subprocess, sys

sub_dir = pathlib.Path(sys.argv[1]).resolve()
pkg_dir = sub_dir / "packagefiles"

for wrap_path in sorted(sub_dir.glob("*.wrap")):
    cfg = configparser.ConfigParser()
    cfg.read(wrap_path)
    sec = next((s for s in cfg.sections() if s.startswith("wrap-")), None)
    if not sec:
        continue
    diff_raw = cfg[sec].get("diff_files", "").strip()
    target_rel = cfg[sec].get("directory", wrap_path.stem).strip()
    target_dir = sub_dir / target_rel
    if not diff_raw or not (target_dir / ".git").exists():
        continue

    # Mark safe.directory in case caller uid differs from root-owned chroot copy
    subprocess.run(
        ["git", "-c", f"safe.directory={target_dir}", "-C", str(target_dir), "checkout", "--", "."],
        check=True,
    )
    subprocess.run(
        ["git", "-c", f"safe.directory={target_dir}", "-C", str(target_dir), "clean", "-fd"],
        check=True,
    )
    hash_file = target_dir / ".meson-subproject-wrap-hash.txt"
    if hash_file.exists():
        hash_file.unlink()

    for entry in diff_raw.split(","):
        rel_patch = entry.strip()
        if not rel_patch:
            continue
        patch_path = (pkg_dir / rel_patch).resolve()
        if not patch_path.is_file():
            raise SystemExit(f"ERROR: missing wrap patch {patch_path} referenced by {wrap_path}")
        subprocess.run(
            ["patch", "-d", str(target_dir), "-p1", "-i", str(patch_path)],
            check=True,
        )
PYEOF
}

if [ "${1:-}" = "--refresh-wraps" ]; then
	[ $# -eq 2 ] && [ -d "$2" ] || { echo "ERROR: --refresh-wraps requires an existing subprojects directory" >&2; exit 2; }
	refresh_subproject_wraps "$2"
	exit 0
fi

while [ $# -gt 0 ]; do
	case "$1" in
	--check-only)   CHECK_ONLY=1; shift ;;
	--headless-e2e) HEADLESS_E2E=1; shift ;;
	--debs-root)
		[ $# -ge 2 ] || { echo "ERROR: missing value for --debs-root" >&2; exit 2; }
		DEBS_ROOT="$2"; shift 2 ;;
	-h|--help) usage; exit 0 ;;
	*) echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
	esac
done

case "${BUILD_JOBS}" in
	''|*[!0-9]*) echo "ERROR: invalid P3S_BUILD_JOBS='${BUILD_JOBS}'" >&2; exit 2 ;;
esac
[ -d "${DEBS_ROOT}" ] || { echo "ERROR: debs root not found: ${DEBS_ROOT}" >&2; exit 1; }

repo_for() {
	case "$1" in
	deck)   printf '%s' "${DECK_REPO}" ;;
	keel)   printf '%s' "${KEEL_REPO}" ;;
	rudder) printf '%s' "${RUDDER_REPO}" ;;
	*) return 1 ;;
	esac
}

runtime_pkgs_for() {
	case "$1" in
	deck)   echo "deck deck-common deck-mobile-tweaks deck-plugins" ;;
	keel)   echo "keel" ;;
	rudder) echo "rudder rudder-common" ;;
	*) return 1 ;;
	esac
}

for comp in deck keel rudder; do
	repo=$(repo_for "${comp}")
	[ -d "${repo}/.git" ] || [ -f "${repo}/.git" ] || { echo "ERROR: missing git repository for ${comp}: ${repo}" >&2; exit 1; }
	if [ "${NO_FETCH}" != "1" ]; then
		git -C "${repo}" fetch --quiet origin main
	fi
done

# Find highest omnipha-debs-vN under DEBS_ROOT (fallback N=0 / omnipha-debs if present)
LATEST_DIR=""
LATEST_N=0
for d in "${DEBS_ROOT}"/omnipha-debs-v[0-9]*; do
	[ -d "${d}" ] || continue
	bn=$(basename "${d}")
	num=${bn#omnipha-debs-v}
	case "${num}" in
		''|*[!0-9]*) continue ;;
	esac
	if [ "${num}" -gt "${LATEST_N}" ]; then
		LATEST_N="${num}"
		LATEST_DIR="${d}"
	fi
done
if [ -z "${LATEST_DIR}" ] && [ -d "${DEBS_ROOT}/omnipha-debs" ]; then
	LATEST_DIR="${DEBS_ROOT}/omnipha-debs"
	LATEST_N=0
fi

NEXT_N=$((LATEST_N + 1))
NEXT_DIR="${DEBS_ROOT}/omnipha-debs-v${NEXT_N}"

read_staged_version() {
	local dir="$1" comp="$2" deb_match=""
	[ -n "${dir}" ] && [ -d "${dir}" ] || return 0
	deb_match=$(find "${dir}" -maxdepth 1 -type f -name "${comp}_*_*.deb" ! -name '*-dbgsym_*' | sort -V | tail -n1 || true)
	[ -n "${deb_match}" ] || return 0
	local bn rest
	bn=$(basename "${deb_match}")
	rest=${bn#"${comp}_"}
	printf '%s' "${rest%_*.deb}"
}

read_sources_kv() {
	local dir="$1" key="$2"
	[ -n "${dir}" ] && [ -r "${dir}/SOURCES.txt" ] || return 0
	awk -F= -v k="${key}" '$1 == k {sub(/^[^=]*=/, ""); print; exit}' "${dir}/SOURCES.txt"
}

declare -A COMP_STATE
declare -A COMP_HEAD_SHA
declare -A COMP_HEAD_VER
declare -A COMP_STAGED_VER
declare -A COMP_REC_SHA

any_needs_build=0
any_needs_bump=0

TMP_CL=$(mktemp /tmp/p3s-build-changelog.XXXXXX)
cleanup_all() {
	rm -f "${TMP_CL}"
	if [ -n "${STAGE_TMP:-}" ]; then
		rm -rf "${STAGE_TMP}"
	fi
}
STAGE_TMP=""
trap cleanup_all EXIT

for comp in deck keel rudder; do
	repo=$(repo_for "${comp}")
	head_sha=$(git -C "${repo}" rev-parse origin/main)
	git -C "${repo}" show origin/main:debian/changelog > "${TMP_CL}"
	head_ver=$(dpkg-parsechangelog -l "${TMP_CL}" -S Version)
	ch_sha=$(git -C "${repo}" log -n1 --format=%H origin/main -- debian/changelog)
	non_ch_changes=$(git -C "${repo}" diff --name-only "${ch_sha}..${head_sha}" -- . ':!debian/changelog' | wc -l)
	staged_ver=$(read_staged_version "${LATEST_DIR}" "${comp}")
	rec_sha=$(read_sources_kv "${LATEST_DIR}" "${comp}_sha")

	COMP_HEAD_SHA["${comp}"]="${head_sha}"
	COMP_HEAD_VER["${comp}"]="${head_ver}"
	COMP_STAGED_VER["${comp}"]="${staged_ver}"
	COMP_REC_SHA["${comp}"]="${rec_sha}"

	if [ -z "${LATEST_DIR}" ] || [ -z "${staged_ver}" ]; then
		COMP_STATE["${comp}"]="needs_build"
		any_needs_build=1
	elif [ -n "${rec_sha}" ]; then
		if [ "${head_sha}" = "${rec_sha}" ] && [ "${head_ver}" = "${staged_ver}" ]; then
			COMP_STATE["${comp}"]="up_to_date"
		elif [ "${head_ver}" != "${staged_ver}" ]; then
			COMP_STATE["${comp}"]="needs_build"
			any_needs_build=1
		else
			COMP_STATE["${comp}"]="needs_revision_bump"
			any_needs_bump=1
		fi
	else
		if [ "${head_ver}" != "${staged_ver}" ]; then
			COMP_STATE["${comp}"]="needs_build"
			any_needs_build=1
		elif [ "${non_ch_changes}" -eq 0 ]; then
			COMP_STATE["${comp}"]="up_to_date"
		else
			COMP_STATE["${comp}"]="needs_revision_bump"
			any_needs_bump=1
		fi
	fi

	echo "STATUS ${comp}: state=${COMP_STATE[${comp}]} origin_main=${head_sha:0:12} changelog=${head_ver} staged=${staged_ver:-none} recorded_sha=${rec_sha:-none}"
done

if [ "${any_needs_build}" -eq 0 ] && [ "${any_needs_bump}" -eq 0 ]; then
	echo "UP_TO_DATE dir=${LATEST_DIR}"
	exit 0
fi

if [ "${any_needs_bump}" -eq 1 ]; then
	for comp in deck keel rudder; do
		if [ "${COMP_STATE[${comp}]}" = "needs_revision_bump" ]; then
			echo "NEEDS_REVISION_BUMP ${comp}: origin/main (${COMP_HEAD_SHA[${comp}]:0:12}) has un-bumped changes while debian/changelog remains at ${COMP_HEAD_VER[${comp}]}; bump debian/changelog in ${comp} before building"
		fi
	done
fi

if [ "${CHECK_ONLY}" -eq 1 ]; then
	echo "UPDATE_NEEDED next=${NEXT_DIR}"
	exit 10
fi

if [ "${any_needs_bump}" -eq 1 ]; then
	echo "ERROR: refusing to build with un-bumped debian/changelog (see NEEDS_REVISION_BUMP above); repositories left untouched" >&2
	exit 12
fi

copy_cached_subprojects() {
	local comp="$1" dst_sub="$2"
	local sub=""
	for sub in "${CHROOT_DIR}/build/${comp}"-deb*/subprojects; do
		[ -d "${sub}" ] || continue
		local d
		for d in "${sub}"/*; do
			[ -d "${d}" ] || continue
			[ "$(basename "${d}")" = "packagefiles" ] && continue
			[ -e "${dst_sub}/$(basename "${d}")" ] && continue
			sudo -n cp -a "${d}" "${dst_sub}/"
		done
	done
}

build_component_chroot() {
	local comp="$1" ver="$2" dst_out="$3"
	local repo
	repo=$(repo_for "${comp}")

	if [ -n "${BUILD_COMPONENT_CMD}" ]; then
		"${BUILD_COMPONENT_CMD}" "${comp}" "${ver}" "${repo}" "${dst_out}" "${NEXT_N}"
		return $?
	fi

	[ -d "${CHROOT_DIR}" ] || { echo "ERROR: chroot not found: ${CHROOT_DIR}" >&2; return 1; }

	local src_name="${comp}-deb-v${NEXT_N}"
	local out_name="${comp}-deb-v${NEXT_N}-out"
	local profiles="" extra_env=""
	case "${comp}" in
	deck)
		profiles="pkg.deck.nolib pkg.deck.nopintool pkg.deck.unlocked nodoc"
		extra_env="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
		;;
	keel)
		profiles="pkg.keel.embedwlroots pkg.keel.privatewayland nodoc"
		extra_env="PATH=/build/wayland-1.24-dev/opt/omnipha/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin PKG_CONFIG_PATH=/build/wayland-1.24-dev/opt/omnipha/lib/aarch64-linux-gnu/pkgconfig:/opt/omnipha/share/pkgconfig"
		;;
	rudder)
		profiles="pkg.rudder.nouim nodoc nocheck"
		extra_env="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
		;;
	*) return 1 ;;
	esac

	local runner
	runner=$(mktemp /tmp/p3s-build-comp.XXXXXX.sh)
	cat > "${runner}" <<EOF
#!/bin/bash
set -euo pipefail
cleanup_mounts() {
    umount -lf "${CHROOT_DIR}/dev/pts" 2>/dev/null || true
    umount -lf "${CHROOT_DIR}/sys" 2>/dev/null || true
    umount -lf "${CHROOT_DIR}/proc" 2>/dev/null || true
}
trap cleanup_mounts EXIT
rm -rf "${CHROOT_DIR}/build/${src_name}" "${CHROOT_DIR}/build/${out_name}"
mkdir -p "${CHROOT_DIR}/build/${src_name}" "${CHROOT_DIR}/build/${out_name}"
git -C "${repo}" archive origin/main | tar -xf - -C "${CHROOT_DIR}/build/${src_name}"
EOF
	chmod +x "${runner}"
	sudo -n "${runner}"
	rm -f "${runner}"

	if [ -d "${CHROOT_DIR}/build/${src_name}/subprojects" ]; then
		copy_cached_subprojects "${comp}" "${CHROOT_DIR}/build/${src_name}/subprojects"
		refresh_subproject_wraps "${CHROOT_DIR}/build/${src_name}/subprojects"
	fi

	cat > "${runner}" <<EOF
#!/bin/bash
set -euo pipefail
cleanup_mounts() {
    umount -lf "${CHROOT_DIR}/dev/pts" 2>/dev/null || true
    umount -lf "${CHROOT_DIR}/sys" 2>/dev/null || true
    umount -lf "${CHROOT_DIR}/proc" 2>/dev/null || true
}
trap cleanup_mounts EXIT
chown -R 0:0 "${CHROOT_DIR}/build/${src_name}"
mount -t proc proc "${CHROOT_DIR}/proc"
mount -t sysfs sysfs "${CHROOT_DIR}/sys"
mount -t devpts devpts "${CHROOT_DIR}/dev/pts"
chroot "${CHROOT_DIR}" /usr/bin/env -i \
    HOME=/root \
    LC_ALL=C.UTF-8 \
    DEBIAN_FRONTEND=noninteractive \
    DEB_BUILD_OPTIONS="nocheck parallel=${BUILD_JOBS}" \
    DEB_BUILD_PROFILES="${profiles}" \
    ${extra_env} \
    /bin/bash -c "set -euo pipefail; cd /build/${src_name} && dpkg-buildpackage -b -us -uc"
mv -f "${CHROOT_DIR}/build"/${comp}*_${ver}_* "${CHROOT_DIR}/build/${out_name}/"
EOF
	chmod +x "${runner}"
	sudo -n "${runner}"
	rm -f "${runner}"

	local pkg deb_file
	for pkg in $(runtime_pkgs_for "${comp}"); do
		deb_file=$(sudo -n find "${CHROOT_DIR}/build/${out_name}" -maxdepth 1 -type f -name "${pkg}_${ver}_*.deb" | head -n1 || true)
		[ -n "${deb_file}" ] || { echo "ERROR: missing built runtime deb ${pkg}_${ver}_*.deb" >&2; return 1; }
		sudo -n cp -f "${deb_file}" "${dst_out}/"
	done
}

STAGE_TMP=$(mktemp -d "${DEBS_ROOT}/.omnipha-debs-v${NEXT_N}.XXXXXX")

if [ -n "${LATEST_DIR}" ] && [ -r "${LATEST_DIR}/SHA256SUMS" ]; then
	(cd "${LATEST_DIR}" && sha256sum -c SHA256SUMS >/dev/null)
fi

declare -A COMP_ORIGIN
for comp in deck keel rudder; do
	if [ "${COMP_STATE[${comp}]}" = "needs_build" ]; then
		echo "Building ${comp} ${COMP_HEAD_VER[${comp}]} (${COMP_HEAD_SHA[${comp}]:0:12}) in arm64 chroot..."
		build_component_chroot "${comp}" "${COMP_HEAD_VER[${comp}]}" "${STAGE_TMP}"
		COMP_ORIGIN["${comp}"]="built"
	else
		echo "Reusing unchanged ${comp} ${COMP_STAGED_VER[${comp}]} from ${LATEST_DIR}..."
		for pkg in $(runtime_pkgs_for "${comp}"); do
			src_deb=$(find "${LATEST_DIR}" -maxdepth 1 -type f -name "${pkg}_${COMP_STAGED_VER[${comp}]}_*.deb" ! -name '*-dbgsym_*' | head -n1 || true)
			[ -r "${src_deb}" ] || { echo "ERROR: missing reusable deb ${pkg} in ${LATEST_DIR}" >&2; exit 1; }
			cp -f "${src_deb}" "${STAGE_TMP}/"
		done
		COMP_ORIGIN["${comp}"]="reused:$(basename "${LATEST_DIR}")"
	fi
done

if find "${STAGE_TMP}" ! -user "$(id -un)" 2>/dev/null | grep -q .; then
	sudo -n chown -R "$(id -un):$(id -gn)" "${STAGE_TMP}"
fi
chmod 0755 "${STAGE_TMP}"
chmod 0644 "${STAGE_TMP}"/*.deb

{
	echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "staging_dir=${NEXT_DIR}"
	for comp in deck keel rudder; do
		echo "${comp}_sha=${COMP_HEAD_SHA[${comp}]}"
		echo "${comp}_version=${COMP_HEAD_VER[${comp}]}"
		echo "${comp}_source=${COMP_ORIGIN[${comp}]}"
	done
} > "${STAGE_TMP}/SOURCES.txt"

(
	cd "${STAGE_TMP}"
	sha256sum *.deb > SHA256SUMS
	dpkg-scanpackages --multiversion . /dev/null 2>/dev/null | gzip -9n > Packages.gz
	chmod 0644 SHA256SUMS Packages.gz SOURCES.txt
	sha256sum -c SHA256SUMS
)

if [ "${HEADLESS_E2E}" -eq 1 ]; then
	echo "Running optional packaged headless E2E check (--headless-e2e)..."
	"${HEADLESS_E2E_CMD}" --debs-dir "${STAGE_TMP}"
fi

if [ -e "${NEXT_DIR}" ]; then
	echo "ERROR: target staging directory already exists: ${NEXT_DIR}" >&2
	exit 1
fi
mv "${STAGE_TMP}" "${NEXT_DIR}"
STAGE_TMP=""
rm -f "${TMP_CL}"
trap - EXIT

echo "BUILD_READY ${NEXT_DIR}"
