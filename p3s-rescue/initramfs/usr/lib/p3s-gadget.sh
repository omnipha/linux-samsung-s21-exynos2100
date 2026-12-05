# USB gadget state machine for the p3s rescue image (sourced, POSIX sh).
#
# There is one UDC on Exynos 2100 (10e00000.usb). ACM, NCM, and RNDIS are
# functions of one configfs gadget bound to that UDC:
#   - idVendor=0x18d1, idProduct=0x4ee2, manufacturer="omnipha" so the host
#     udev rule (/etc/udev/rules.d/90-omnipha-usb-net.rules) configures
#     172.16.42.1/24 on cdc_ncm automatically.
#   - ACM is created and linked first so ttyGS0 serial console works even
#     if NCM/RNDIS fails or cannot bind (falls back to ACM-only bind).

P3S_CONFIGFS="${P3S_CONFIGFS:-/sys/kernel/config}"
P3S_UDC_DIR="${P3S_UDC_DIR:-/sys/class/udc}"
P3S_NET_DIR="${P3S_NET_DIR:-/sys/class/net}"
P3S_BIND_TRIES="${P3S_BIND_TRIES:-5}"
P3S_BIND_DELAY="${P3S_BIND_DELAY:-1}"
P3S_UDC_TRIES="${P3S_UDC_TRIES:-10}"
P3S_UDC_DELAY="${P3S_UDC_DELAY:-0.5}"

p3s_glog() {
    if [ -n "${P3S_LOG:-}" ]; then
        echo "p3s-rescue: $*" >> "${P3S_LOG}"
        return 0
    fi
    if [ -w "${KMSG:-/dev/kmsg}" ]; then
        echo "p3s-rescue: $*" > "${KMSG:-/dev/kmsg}" 2> /dev/null
    fi
    if [ -w /dev/console ]; then
        echo "p3s-rescue: $*" > /dev/console 2> /dev/null
    fi
    echo "p3s-rescue: $*"
}

p3s_bind_udc() {
    _cfg="$1"
    _udc="$2"
    _i=1
    while [ "${_i}" -le "${P3S_BIND_TRIES}" ]; do
        if echo "${_udc}" > "${_cfg}/UDC" 2> /dev/null; then
            return 0
        fi
        [ "${_i}" -lt "${P3S_BIND_TRIES}" ] && sleep "${P3S_BIND_DELAY}"
        _i=$((_i + 1))
    done
    return 1
}

p3s_udc_attr() {
    _val=$(cat "$1" 2> /dev/null || true)
    case "${_val}" in
        *[![:space:]]*) printf '%s' "${_val}" ;;
    esac
}

p3s_gadget_setup() {
    cfg="${P3S_CONFIGFS}/usb_gadget/p3s"
    P3S_GADGET_STATUS=1
    P3S_GADGET_STAGE="cfgfs-fail"
    P3S_GADGET_LINKED=""
    P3S_GADGET_UDC=""
    P3S_NCM_IF=""
    P3S_RNDIS_IF=""

    # If a built-in kernel composite gadget (e.g. g_cdc) already bound a UDC
    # before /init ran, reuse its interfaces instead of colliding in configfs.
    # Require a non-empty <udc>/function: an unbound dwc3 UDC can expose an
    # empty function attribute and/or gadget/driver entry.
    _pre_udc_logged=0
    for _udc_path in "${P3S_UDC_DIR}"/*; do
        [ -d "${_udc_path}" ] || continue
        _udc="${_udc_path##*/}"
        _func=$(p3s_udc_attr "${_udc_path}/function")
        _udc_state=$(p3s_udc_attr "${_udc_path}/state")
        if [ -n "${_func}" ]; then
            P3S_GADGET_STATUS=0
            P3S_GADGET_STAGE="kernel-bound"
            P3S_GADGET_UDC="${_udc}"
            P3S_GADGET_LINKED="${_func}"
            [ -d "${P3S_NET_DIR}/usb0" ] && P3S_NCM_IF="usb0"
            p3s_glog "gadget branch=kernel-bound stage=0:${P3S_GADGET_STAGE} udc=${_udc} state=${_udc_state:-unknown} driver=${P3S_GADGET_LINKED} net=${P3S_NCM_IF:-none}"
            return 0
        fi
        p3s_glog "gadget branch=configfs udc=${_udc} function=empty state=${_udc_state:-unknown}"
        _pre_udc_logged=1
    done
    [ "${_pre_udc_logged}" -eq 0 ] && p3s_glog "gadget branch=configfs udc=none state=absent"

    mkdir -p "${cfg}" || {
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:${P3S_GADGET_STAGE} cannot create ${cfg}"
        return "${P3S_GADGET_STATUS}"
    }

    echo 0x18d1 > "${cfg}/idVendor"
    echo 0x4ee2 > "${cfg}/idProduct"
    echo 0x0100 > "${cfg}/bcdDevice"
    echo 0x0200 > "${cfg}/bcdUSB"

    mkdir -p "${cfg}/strings/0x409"
    echo "p3s rescue"  > "${cfg}/strings/0x409/product"
    echo "omnipha"     > "${cfg}/strings/0x409/manufacturer"
    echo "p3s-rescue"  > "${cfg}/strings/0x409/serialnumber"

    mkdir -p "${cfg}/configs/c.1/strings/0x409"
    echo "p3s rescue (ACM console + NCM/RNDIS)" \
        > "${cfg}/configs/c.1/strings/0x409/configuration"
    echo 500 > "${cfg}/configs/c.1/MaxPower"

    if ! mkdir -p "${cfg}/functions/acm.usb2"; then
        _ret=$?
        P3S_GADGET_STAGE="acm-instance-fail"
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:${P3S_GADGET_STAGE} ret=${_ret}"
        return "${P3S_GADGET_STATUS}"
    fi
    echo 1 > "${cfg}/functions/acm.usb2/console" 2> /dev/null || true
    if ! ln -s "${cfg}/functions/acm.usb2" "${cfg}/configs/c.1/" 2> /dev/null; then
        _ret=$?
        P3S_GADGET_STAGE="acm-link-fail"
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:${P3S_GADGET_STAGE} ret=${_ret}"
        return "${P3S_GADGET_STATUS}"
    fi
    P3S_GADGET_LINKED="acm.usb2"
    p3s_glog "gadget stage=${P3S_GADGET_STATUS}:acm-linked ttyGS0 console registered"

    if mkdir -p "${cfg}/functions/ncm.usb0" \
       && echo "ncm%d" > "${cfg}/functions/ncm.usb0/ifname" 2> /dev/null \
       && { echo "02:50:33:50:00:01" > "${cfg}/functions/ncm.usb0/dev_addr" 2> /dev/null || true; } \
       && { echo "02:50:33:50:00:02" > "${cfg}/functions/ncm.usb0/host_addr" 2> /dev/null || true; } \
       && ln -s "${cfg}/functions/ncm.usb0" "${cfg}/configs/c.1/" 2> /dev/null; then
        P3S_GADGET_LINKED="${P3S_GADGET_LINKED} ncm.usb0"
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:ncm-linked"
    else
        _ret=$?
        rm -rf "${cfg}/functions/ncm.usb0" 2> /dev/null
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:ncm-skipped ret=${_ret}"
    fi

    if mkdir -p "${cfg}/functions/rndis.usb1" \
       && echo "rndis%d" > "${cfg}/functions/rndis.usb1/ifname" 2> /dev/null \
       && { echo "02:50:33:50:00:03" > "${cfg}/functions/rndis.usb1/dev_addr" 2> /dev/null || true; } \
       && { echo "02:50:33:50:00:04" > "${cfg}/functions/rndis.usb1/host_addr" 2> /dev/null || true; } \
       && ln -s "${cfg}/functions/rndis.usb1" "${cfg}/configs/c.1/" 2> /dev/null; then
        P3S_GADGET_LINKED="${P3S_GADGET_LINKED} rndis.usb1"
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:rndis-linked"
    else
        _ret=$?
        rm -rf "${cfg}/functions/rndis.usb1" 2> /dev/null
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:rndis-skipped ret=${_ret}"
    fi

    _i=1
    _udc=""
    while [ "${_i}" -le "${P3S_UDC_TRIES}" ]; do
        _udc=$(ls -1 "${P3S_UDC_DIR}" 2> /dev/null | head -n 1)
        [ -n "${_udc}" ] && break
        [ "${_i}" -lt "${P3S_UDC_TRIES}" ] && sleep "${P3S_UDC_DELAY}"
        _i=$((_i + 1))
    done
    if [ -z "${_udc}" ]; then
        P3S_GADGET_STATUS=2
        P3S_GADGET_STAGE="udc-absent"
        p3s_glog "gadget stage=${P3S_GADGET_STATUS}:${P3S_GADGET_STAGE} no UDC in ${P3S_UDC_DIR}"
        return "${P3S_GADGET_STATUS}"
    fi

    if p3s_bind_udc "${cfg}" "${_udc}"; then
        P3S_GADGET_STATUS=0
        P3S_GADGET_STAGE="bound"
        P3S_GADGET_UDC="${_udc}"
        _udc_state=$(p3s_udc_attr "${P3S_UDC_DIR}/${_udc}/state")
        p3s_glog "gadget branch=configfs stage=${P3S_GADGET_STATUS}:${P3S_GADGET_STAGE} udc=${_udc} state=${_udc_state:-unknown} linked=[${P3S_GADGET_LINKED}]"
    else
        _ret=$?
        p3s_glog "gadget branch=configfs stage=${P3S_GADGET_STATUS}:bind-failed-full udc=${_udc} ret=${_ret}; retrying ACM only"
        for _f in "${cfg}/configs/c.1/ncm.usb0" "${cfg}/configs/c.1/rndis.usb1"; do
            [ -L "${_f}" ] && rm -f "${_f}"
        done
        P3S_GADGET_LINKED="acm.usb2"
        if p3s_bind_udc "${cfg}" "${_udc}"; then
            P3S_GADGET_STATUS=0
            P3S_GADGET_STAGE="bound-acm-fallback"
            P3S_GADGET_UDC="${_udc}"
            _udc_state=$(p3s_udc_attr "${P3S_UDC_DIR}/${_udc}/state")
            p3s_glog "gadget branch=configfs stage=${P3S_GADGET_STATUS}:${P3S_GADGET_STAGE} udc=${_udc} state=${_udc_state:-unknown} linked=[${P3S_GADGET_LINKED}]"
        else
            _ret=$?
            P3S_GADGET_STATUS=3
            P3S_GADGET_STAGE="bind-failed-all"
            _udc_state=$(p3s_udc_attr "${P3S_UDC_DIR}/${_udc}/state")
            p3s_glog "gadget branch=configfs stage=${P3S_GADGET_STATUS}:${P3S_GADGET_STAGE} udc=${_udc} state=${_udc_state:-unknown} ret=${_ret}"
            return "${P3S_GADGET_STATUS}"
        fi
    fi

    if [ -L "${cfg}/configs/c.1/ncm.usb0" ]; then
        P3S_NCM_IF=$(cat "${cfg}/functions/ncm.usb0/ifname" 2> /dev/null)
    fi
    if [ -L "${cfg}/configs/c.1/rndis.usb1" ]; then
        P3S_RNDIS_IF=$(cat "${cfg}/functions/rndis.usb1/ifname" 2> /dev/null)
    fi
    p3s_glog "gadget stage=${P3S_GADGET_STAGE}:netdevs ncm=${P3S_NCM_IF:-none} rndis=${P3S_RNDIS_IF:-none}"
    return "${P3S_GADGET_STATUS}"
}
