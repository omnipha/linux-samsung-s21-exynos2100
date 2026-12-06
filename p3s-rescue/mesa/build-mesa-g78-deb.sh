#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Reproducibly cross-build a Debian arm64 package (p3s-mesa-g78) from
# Debian trixie mesa 25.0.7-2+deb13u1 with Mali-G78 (0x9202) support enabled
# in Panfrost, installing side-by-side under /opt/mesa-g78.
#
# Leaves system /usr/lib/aarch64-linux-gnu Mesa and Pixman untouched.
# Compiled .deb artifacts are written to p3s-rescue/mesa/debs/ (gitignored).
#
# Usage:
#   bash p3s-rescue/mesa/build-mesa-g78-deb.sh \
#       [--chroot /tmp/p3s-mesa-chroot] \
#       [--src-dir /tmp/p3s-mesa-src] \
#       [--out-dir p3s-rescue/mesa/debs] \
#       [--jobs 8]

set -euo pipefail
umask 0022

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
PATCH_FILE="${P3S_MESA_PATCH:-${SCRIPT_DIR}/mesa-25.0.7-panfrost-add-Mali-G78.patch}"
OUT_DIR="${P3S_MESA_OUT_DIR:-${SCRIPT_DIR}/debs}"
CHROOT_DIR="${P3S_MESA_CHROOT:-/tmp/p3s-mesa-chroot}"
SRC_ROOT="${P3S_MESA_SRC_DIR:-/tmp/p3s-mesa-src}"
PREFIX="/opt/mesa-g78"
JOBS="${P3S_MESA_JOBS:-$(nproc 2>/dev/null || echo 4)}"

PKG_NAME="p3s-mesa-g78"
UPSTREAM_VER="25.0.7"
DEB_REV="2+deb13u1"
PKG_VER="${UPSTREAM_VER}-${DEB_REV}+g78.1"
DEB_FILE="${PKG_NAME}_${PKG_VER}_arm64.deb"

ORIG_TAR="mesa_${UPSTREAM_VER}.orig.tar.xz"
ORIG_URL="${P3S_MESA_ORIG_URL:-https://deb.debian.org/debian/pool/main/m/mesa/${ORIG_TAR}}"
ORIG_SHA256="592272df3cf01e85e7db300c449df5061092574d099da275d19e97ef0510f8a6"

DEBIAN_TAR="mesa_${UPSTREAM_VER}-${DEB_REV}.debian.tar.xz"
DEBIAN_URL="${P3S_MESA_DEBIAN_URL:-https://deb.debian.org/debian/pool/main/m/mesa/${DEBIAN_TAR}}"
DEBIAN_SHA256="7ea51db6f4c6a39d28269975b7f652e37333a283819557c5901cbd3eccee446a"

while [ $# -gt 0 ]; do
	case "$1" in
	--chroot)  CHROOT_DIR="$2"; shift 2 ;;
	--src-dir) SRC_ROOT="$2"; shift 2 ;;
	--out-dir) OUT_DIR="$2"; shift 2 ;;
	--jobs)    JOBS="$2"; shift 2 ;;
	*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -f "${PATCH_FILE}" ] || { echo "ERROR: patch not found: ${PATCH_FILE}" >&2; exit 1; }

run_chroot() {
	if [ "$(id -u)" -eq 0 ]; then
		chroot "${CHROOT_DIR}" "$@"
	elif unshare --user --map-root-user chroot "${CHROOT_DIR}" true 2>/dev/null; then
		unshare --user --map-root-user chroot "${CHROOT_DIR}" "$@"
	else
		sudo -n chroot "${CHROOT_DIR}" "$@"
	fi
}

ensure_chroot() {
	if [ -x "${CHROOT_DIR}/usr/bin/aarch64-linux-gnu-gcc" ] &&
	   [ -x "${CHROOT_DIR}/usr/bin/meson" ] &&
	   [ -f "${CHROOT_DIR}/usr/include/drm/drm.h" ]; then
		echo "=== Reusing existing cross-build chroot: ${CHROOT_DIR} ==="
		return 0
	fi
	command -v mmdebstrap >/dev/null 2>&1 || {
		echo "ERROR: mmdebstrap is required to create ${CHROOT_DIR}" >&2
		exit 1
	}
	echo "=== Creating Debian trixie arm64 cross-build chroot at ${CHROOT_DIR} ==="
	rm -rf "${CHROOT_DIR}"
	mmdebstrap \
		--mode=unshare \
		--variant=minbase \
		--architectures=amd64,arm64 \
		--include="build-essential,crossbuild-essential-arm64,pkg-config,meson,ninja-build,python3-mako,python3-yaml,python3-packaging,bison,flex,quilt,patch,xz-utils,libdrm-dev:arm64,libwayland-dev:arm64,libwayland-egl-backend-dev:arm64,wayland-protocols,libglvnd-dev:arm64,libelf-dev:arm64,libexpat1-dev:arm64,libffi-dev:arm64,libzstd-dev:arm64,zlib1g-dev:arm64,libpciaccess-dev:arm64,libx11-dev:arm64,libx11-xcb-dev:arm64,libxcb-dri3-dev:arm64,libxcb-present-dev:arm64,libxcb-glx0-dev:arm64,libxcb-randr0-dev:arm64,libxcb-shm0-dev:arm64,libxcb-sync-dev:arm64,libxcb-xfixes0-dev:arm64,libxshmfence-dev:arm64,libxxf86vm-dev:arm64,libxext-dev:arm64,libxfixes-dev:arm64,libxrandr-dev:arm64" \
		trixie "${CHROOT_DIR}"
}

prepare_source() {
	mkdir -p "${SRC_ROOT}"
	local orig_path="${SRC_ROOT}/${ORIG_TAR}"
	local deb_path="${SRC_ROOT}/${DEBIAN_TAR}"
	local unpack_dir="${SRC_ROOT}/mesa-${UPSTREAM_VER}"

	if [ ! -s "${orig_path}" ]; then
		echo "=== Downloading ${ORIG_URL} ==="
		curl -fsSL -o "${orig_path}" "${ORIG_URL}"
	fi
	echo "${ORIG_SHA256}  ${orig_path}" | sha256sum -c -

	if [ ! -s "${deb_path}" ]; then
		echo "=== Downloading ${DEBIAN_URL} ==="
		curl -fsSL -o "${deb_path}" "${DEBIAN_URL}"
	fi
	echo "${DEBIAN_SHA256}  ${deb_path}" | sha256sum -c -

	rm -rf "${unpack_dir}"
	tar -xf "${orig_path}" -C "${SRC_ROOT}"
	tar -xf "${deb_path}" -C "${unpack_dir}"

	# Apply Debian trixie quilt series, then G78 patch
	if [ -s "${unpack_dir}/debian/patches/series" ]; then
		echo "=== Applying Debian ${DEB_REV} patch series ==="
		while IFS= read -r p; do
			p="${p%%#*}"
			p="${p#"${p%%[![:space:]]*}"}"
			p="${p%"${p##*[![:space:]]}"}"
			[ -n "${p}" ] || continue
			patch -d "${unpack_dir}" -p1 --batch --fuzz=0 < "${unpack_dir}/debian/patches/${p}"
		done < "${unpack_dir}/debian/patches/series"
	fi

	echo "=== Applying $(basename "${PATCH_FILE}") (--fuzz=0) ==="
	patch -d "${unpack_dir}" -p1 --batch --fuzz=0 < "${PATCH_FILE}"

	grep -q 'MODEL(0x9202, 0, "G78"' "${unpack_dir}/src/panfrost/lib/pan_props.c" || {
		echo "ERROR: G78 model entry missing after patching" >&2
		exit 1
	}
}

WORK_BUILD=$(mktemp -d "${TMPDIR:-/tmp}/p3s-mesa-build.XXXXXX")
cleanup() {
	rm -rf "${WORK_BUILD}"
}
trap cleanup EXIT

ensure_chroot
prepare_source

SRC_DIR="${SRC_ROOT}/mesa-${UPSTREAM_VER}"
CHROOT_SRC="/tmp/p3s-mesa-src"
CHROOT_BLD="/tmp/p3s-mesa-bld"
CHROOT_STAGE="/tmp/p3s-mesa-stage"
CROSS_FILE="/tmp/p3s-aarch64-cross.txt"

run_chroot rm -rf "${CHROOT_SRC}" "${CHROOT_BLD}" "${CHROOT_STAGE}" "${CROSS_FILE}"
run_chroot mkdir -p "${CHROOT_SRC}" "${CHROOT_STAGE}"
tar -C "${SRC_DIR}" -cf - . | run_chroot tar -C "${CHROOT_SRC}" -xf -

run_chroot tee "${CROSS_FILE}" > /dev/null <<'EOF'
[binaries]
c = 'aarch64-linux-gnu-gcc'
cpp = 'aarch64-linux-gnu-g++'
ar = 'aarch64-linux-gnu-ar'
strip = 'aarch64-linux-gnu-strip'
pkg-config = 'pkg-config'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'cortex-a55'
endian = 'little'
EOF

echo "=== Configuring Mesa ${UPSTREAM_VER} (Panfrost G78 -> ${PREFIX}) ==="
run_chroot env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	PKG_CONFIG_LIBDIR=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig \
	meson setup "${CHROOT_BLD}" "${CHROOT_SRC}" \
		--cross-file="${CROSS_FILE}" \
		--prefix="${PREFIX}" \
		--libdir="lib/aarch64-linux-gnu" \
		-Dbuildtype=release \
		-Dgallium-drivers=panfrost \
		-Dvulkan-drivers= \
		-Dplatforms=wayland,x11 \
		-Degl=enabled \
		-Dgbm=enabled \
		-Dglx=dri \
		-Dopengl=true \
		-Dgles1=disabled \
		-Dgles2=enabled \
		-Dglvnd=enabled \
		-Dllvm=disabled \
		-Dshared-glapi=enabled \
		-Dvideo-codecs= \
		-Dbuild-tests=false \
		-Dinstall-mesa-clc=false \
		-Dc_link_args="-Wl,-rpath,${PREFIX}/lib/aarch64-linux-gnu" \
		-Dcpp_link_args="-Wl,-rpath,${PREFIX}/lib/aarch64-linux-gnu"

echo "=== Building & staging Mesa ${UPSTREAM_VER} (-j${JOBS}) ==="
run_chroot ninja -C "${CHROOT_BLD}" -j"${JOBS}"
run_chroot env DESTDIR="${CHROOT_STAGE}" ninja -C "${CHROOT_BLD}" install

PKG_ROOT="${WORK_BUILD}/pkg"
mkdir -p "${PKG_ROOT}/DEBIAN"
run_chroot tar -C "${CHROOT_STAGE}" -cf - . | tar -C "${PKG_ROOT}" -xf -

# Trim headers/pkgconfig/static libs not needed at runtime
rm -rf "${PKG_ROOT}${PREFIX}/include" \
       "${PKG_ROOT}${PREFIX}/lib/aarch64-linux-gnu/pkgconfig"
find "${PKG_ROOT}${PREFIX}" \( -name '*.la' -o -name '*.a' \) -delete

# Strip debug symbols cleanly for arm64
find "${PKG_ROOT}${PREFIX}" -type f \( -name '*.so' -o -name '*.so.*' \) -print0 | \
	xargs -0 aarch64-linux-gnu-strip --strip-unneeded 2>/dev/null || true

# Normalize permissions across package staging directories
chmod 0755 "${PKG_ROOT}" "${PKG_ROOT}/opt" 2>/dev/null || true
chmod -R a+rX,go-w "${PKG_ROOT}${PREFIX}"

# Verify G78 model string and expected SONAMEs exist before packaging
GALLIUM_SO=$(find "${PKG_ROOT}${PREFIX}/lib/aarch64-linux-gnu" -maxdepth 1 -name 'libgallium-*.so' | head -n1 || true)
[ -n "${GALLIUM_SO}" ] || { echo "ERROR: libgallium-*.so missing in staging tree" >&2; exit 1; }
strings "${GALLIUM_SO}" > "${WORK_BUILD}/gallium.strings"
grep -qx 'Mali-G78' "${WORK_BUILD}/gallium.strings" && grep -qx 'TBOx' "${WORK_BUILD}/gallium.strings" || {
	echo "ERROR: Mali-G78 / TBOx model entry missing in ${GALLIUM_SO}" >&2
	exit 1
}
[ -f "${PKG_ROOT}${PREFIX}/share/glvnd/egl_vendor.d/50_mesa.json" ] || {
	echo "ERROR: 50_mesa.json missing in staging tree" >&2
	exit 1
}

INSTALLED_KB=$(du -sk "${PKG_ROOT}" | awk '{print $1}')
cat > "${PKG_ROOT}/DEBIAN/control" <<EOF
Package: ${PKG_NAME}
Version: ${PKG_VER}
Architecture: arm64
Maintainer: Samsung S21 Exynos 2100 Linux Port <noreply@localhost>
Installed-Size: ${INSTALLED_KB}
Section: libs
Priority: optional
Depends: libc6, libdrm2, libexpat1, libgcc-s1, libglvnd0, libstdc++6, libwayland-client0, libwayland-server0, libx11-6, libx11-xcb1, libxcb-dri3-0, libxcb-glx0, libxcb-present0, libxcb-randr0, libxcb-shm0, libxcb-sync1, libxcb-xfixes0, libxext6, libxfixes3, libxshmfence1, libxxf86vm1, libzstd1, zlib1g
Description: Side-by-side Mesa ${UPSTREAM_VER} Panfrost driver with Mali-G78 (0x9202)
 Built from Debian trixie mesa ${UPSTREAM_VER}-${DEB_REV} with Mali-G78 model ID
 0x9202 (TBOx) added to src/panfrost/lib/pan_props.c for Samsung Galaxy S21
 Ultra (p3s, Exynos 2100). Installs strictly under ${PREFIX} so system Mesa
 and Pixman rendering remain untouched until explicitly enabled.
EOF

chmod 0755 "${PKG_ROOT}" "${PKG_ROOT}/DEBIAN" "${PKG_ROOT}/opt" 2>/dev/null || true
chmod 0644 "${PKG_ROOT}/DEBIAN/control"
mkdir -p "${OUT_DIR}"
OUT_DEB="${OUT_DIR}/${DEB_FILE}"
dpkg-deb --root-owner-group --build "${PKG_ROOT}" "${OUT_DEB}"

run_chroot rm -rf "${CHROOT_SRC}" "${CHROOT_BLD}" "${CHROOT_STAGE}" "${CROSS_FILE}"

echo "=== Built ${OUT_DEB} ==="
dpkg-deb -I "${OUT_DEB}"
sha256sum "${OUT_DEB}"
