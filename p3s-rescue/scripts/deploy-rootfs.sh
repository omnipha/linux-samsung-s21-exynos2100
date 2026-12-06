#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Supervisor helper to stream p3s-root.img safely onto userdata (PARTNAME=userdata)
# on a booted p3s-rescue device via /usr/sbin/p3s-flash-rootfs.
#
# Usage:
#   p3s-rescue/scripts/deploy-rootfs.sh [--image PATH] [--host 172.16.42.2] [--user rescue]

set -euo pipefail
export PATH="/usr/sbin:/sbin:/usr/bin:/bin:${PATH}"

IMAGE="${P3S_ROOTFS_IMAGE:-/home/gregor/phone-second-life-data/mb011/build/p3s-root.img}"
HOST="${P3S_SSH_HOST:-172.16.42.2}"
USER="${P3S_SSH_USER:-rescue}"
LOGDIR="${P3S_LOGDIR:-/tmp/p3s-deploy-rootfs}"

while [ $# -gt 0 ]; do
    case "$1" in
        --image) IMAGE="$2"; shift 2 ;;
        --host)  HOST="$2"; shift 2 ;;
        --user)  USER="$2"; shift 2 ;;
        --logdir) LOGDIR="$2"; shift 2 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "${IMAGE}" ] || [ ! -r "${IMAGE}" ]; then
    echo "ERROR: rootfs image not found: ${IMAGE}" >&2
    exit 1
fi
if ! command -v e2label >/dev/null 2>&1; then
    echo "ERROR: e2label missing on host" >&2
    exit 1
fi
LABEL="$(e2label "${IMAGE}")"
if [ "${LABEL}" != "p3s-root" ]; then
    echo "ERROR: unexpected ext4 label '${LABEL}' on ${IMAGE} (expected p3s-root)" >&2
    exit 1
fi

IMG_BYTES="$(stat -c %s "${IMAGE}")"
IMG_SHA="$(sha256sum "${IMAGE}" | awk '{print $1}')"
SHA_FILE="${IMAGE}.sha256"
if [ -f "${SHA_FILE}" ]; then
    RECORDED_SHA="$(awk '{print $1}' "${SHA_FILE}")"
    if [ "${IMG_SHA}" != "${RECORDED_SHA}" ]; then
        echo "ERROR: ${IMAGE} sha256 (${IMG_SHA}) != ${SHA_FILE} (${RECORDED_SHA})" >&2
        exit 1
    fi
fi

mkdir -p "${LOGDIR}"
KH="${LOGDIR}/known_hosts"
rm -f "${KH}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="${KH}")

echo "Deploying ${IMAGE} (${IMG_BYTES} B, sha256=${IMG_SHA}) to ${USER}@${HOST}..."
gzip -1 -c "${IMAGE}" | ssh "${SSH_OPTS[@]}" "${USER}@${HOST}" \
    "gzip -dc | sudo -n /usr/sbin/p3s-flash-rootfs - '${IMG_BYTES}' '${IMG_SHA}'"
