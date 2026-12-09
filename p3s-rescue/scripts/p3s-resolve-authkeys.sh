#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
#
# Shared fail-closed operator SSH public-key resolution for build-rootfs.sh and
# verify-rootfs.sh. Never prints key material.

p3s_resolve_authkeys() {
    AUTHKEYS=""
    if [ -n "${P3S_AUTHORIZED_KEYS:-}" ]; then
        AUTHKEYS="${P3S_AUTHORIZED_KEYS}"
    else
        if [ "$(id -u)" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
            echo "ERROR: refusing implicit authorized_keys lookup under root/sudo; run unprivileged or set P3S_AUTHORIZED_KEYS explicitly" >&2
            return 1
        fi
        if [ -z "${HOME:-}" ] || [ "${HOME}" = "/root" ] || [ "${HOME}" = "/" ]; then
            echo "ERROR: invalid operator HOME '${HOME:-}'; set P3S_AUTHORIZED_KEYS explicitly" >&2
            return 1
        fi
        if [ -e "${HOME}/.ssh/authorized_keys" ]; then
            AUTHKEYS="${HOME}/.ssh/authorized_keys"
        else
            AUTHKEYS="${HOME}/.ssh/id_ed25519.pub"
        fi
        case "${AUTHKEYS}" in
            /root/*)
                echo "ERROR: refusing /root key path ${AUTHKEYS} unless P3S_AUTHORIZED_KEYS names it explicitly" >&2
                return 1
                ;;
        esac
        if [ ! -f "${AUTHKEYS}" ] || [ ! -r "${AUTHKEYS}" ] || [ ! -s "${AUTHKEYS}" ]; then
            echo "ERROR: operator public key not found, unreadable, or empty at ${AUTHKEYS}" >&2
            return 1
        fi
        key_uid=$(stat -Lc %u "${AUTHKEYS}" 2>/dev/null || echo 0)
        if [ "${key_uid}" = "0" ]; then
            echo "ERROR: refusing root-owned key file ${AUTHKEYS} unless P3S_AUTHORIZED_KEYS names it explicitly" >&2
            return 1
        fi
    fi

    if [ ! -f "${AUTHKEYS}" ] || [ ! -r "${AUTHKEYS}" ] || [ ! -s "${AUTHKEYS}" ]; then
        echo "ERROR: operator public key not found, unreadable, or empty at ${AUTHKEYS}" >&2
        return 1
    fi
    export AUTHKEYS
}
