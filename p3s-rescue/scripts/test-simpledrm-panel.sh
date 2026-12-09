#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Host-only regression tests for simple-framebuffer passive /panel fw_devlink
# handling (#79) and Exynos2100 p3s panel dimensions (71x158 mm).
#
# Usage:
#   p3s-rescue/scripts/test-simpledrm-panel.sh [--outdir DIR]

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
RESCUE_DIR=$(cd -- "${SCRIPT_DIR}/.." && pwd)
REPO_DIR=$(cd -- "${RESCUE_DIR}/.." && pwd)
OUTDIR=""

while [ $# -gt 0 ]; do
	case "$1" in
	--outdir) OUTDIR="$2"; shift 2 ;;
	-h|--help) sed -n '2,9p' "$0"; exit 0 ;;
	*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

PASS=0
ok()   { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

PROP_C="${REPO_DIR}/drivers/of/property.c"
TMPDIR_ROOT=$(mktemp -d /tmp/p3s-test-simpledrm.XXXXXX)
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

# 1. Source contract check: panel must not use unconditional DEFINE_SIMPLE_PROP.
if grep -qE '^\s*DEFINE_SIMPLE_PROP\(panel,' "${PROP_C}"; then
	fail "${PROP_C} still uses unconditional DEFINE_SIMPLE_PROP(panel, ...) (reproduces v82 deferred probe)"
fi
grep -q 'static struct device_node \*parse_panel(' "${PROP_C}" \
	|| fail "${PROP_C} missing custom parse_panel()"
ok "drivers/of/property.c defines custom parse_panel() instead of unconditional DEFINE_SIMPLE_PROP"

# 2. Extract and run the real parse_panel() implementation against mock OF nodes.
cat > "${TMPDIR_ROOT}/harness.c" <<'CEOF'
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

struct device_node {
	const char *compat;
	struct device_node *panel;
	int refcnt;
};

static struct device_node *parse_prop_cells(struct device_node *np,
					    const char *prop_name, int index,
					    const char *list_name,
					    const char *cells_name)
{
	(void)cells_name;
	if (strcmp(prop_name, list_name) != 0 || index > 0 || !np->panel)
		return NULL;
	np->panel->refcnt++;
	return np->panel;
}

static bool of_device_is_compatible(const struct device_node *np, const char *compat)
{
	return np && np->compat && strcmp(np->compat, compat) == 0;
}

static bool of_property_present(const struct device_node *np, const char *prop)
{
	if (!np || strcmp(prop, "compatible") != 0)
		return false;
	return np->compat != NULL;
}

static void of_node_put(struct device_node *np)
{
	if (np)
		np->refcnt--;
}
CEOF

python3 - "${PROP_C}" >> "${TMPDIR_ROOT}/harness.c" <<'PYEOF'
import pathlib, re, sys
src = pathlib.Path(sys.argv[1]).read_text()
m = re.search(r"static struct device_node \*parse_panel\([^\n]*\n.*?\n\}", src, re.DOTALL)
assert m, "could not extract parse_panel() from drivers/of/property.c"
print(m.group(0))
PYEOF

cat >> "${TMPDIR_ROOT}/harness.c" <<'CEOF'
int main(void)
{
	/* Case A (v82 regression): simple-framebuffer + compatible-less /panel */
	struct device_node passive_panel = { .compat = NULL, .panel = NULL, .refcnt = 0 };
	struct device_node simplefb = { .compat = "simple-framebuffer", .panel = &passive_panel, .refcnt = 0 };
	struct device_node *res = parse_panel(&simplefb, "panel", 0);
	if (res != NULL || passive_panel.refcnt != 0)
		return 1;

	/* Case B: simple-framebuffer + real compatible panel preserves supplier link */
	struct device_node real_panel = { .compat = "samsung,s6e3had", .panel = NULL, .refcnt = 0 };
	struct device_node simplefb_real = { .compat = "simple-framebuffer", .panel = &real_panel, .refcnt = 0 };
	res = parse_panel(&simplefb_real, "panel", 0);
	if (res != &real_panel || real_panel.refcnt != 1)
		return 1;
	of_node_put(res);

	/* Case C: non-simple-framebuffer consumer preserves supplier link */
	struct device_node touch = { .compat = "samsung,s6sy761", .panel = &passive_panel, .refcnt = 0 };
	res = parse_panel(&touch, "panel", 0);
	if (res != &passive_panel || passive_panel.refcnt != 1)
		return 1;
	of_node_put(res);

	/* Case D: non-panel property ignored */
	if (parse_panel(&simplefb, "clocks", 0) != NULL)
		return 1;
	return 0;
}
CEOF

gcc -Wall -Wextra -Werror -o "${TMPDIR_ROOT}/test_parse_panel" "${TMPDIR_ROOT}/harness.c"
"${TMPDIR_ROOT}/test_parse_panel"
ok "extracted parse_panel() skips passive simple-framebuffer /panel (refcnt=0) while preserving real links"

# 3. Negative control: v82 baseline DEFINE_SIMPLE_PROP(panel, ...) must compile and fail Case A at runtime.
sed 's/^static struct device_node \*parse_panel(/__attribute__((unused)) static struct device_node *disabled_parse_panel(/' \
	"${TMPDIR_ROOT}/harness.c" | \
	sed '/^int main(void)/i static struct device_node *parse_panel(struct device_node *np, const char *p, int i) { return parse_prop_cells(np, p, i, "panel", NULL); }' \
	> "${TMPDIR_ROOT}/neg.c"
gcc -Wall -Wextra -Werror -o "${TMPDIR_ROOT}/test_neg" "${TMPDIR_ROOT}/neg.c"
if "${TMPDIR_ROOT}/test_neg" >/dev/null 2>&1; then
	fail "negative control with v82 parse_prop_cells unexpectedly passed"
fi
ok "negative control proves pre-fix DEFINE_SIMPLE_PROP(panel, ...) blocks on compatible-less /panel"

# 4. If --outdir is supplied, check compiled DTB geometry, BUILTIN_DTB match, and vmlinux symbols.
if [ -n "${OUTDIR}" ]; then
	KBUILD="${OUTDIR}/kbuild"
	DTB="${KBUILD}/arch/arm64/boot/dts/exynos/exynos2100-p3s.dtb"
	IMAGE="${KBUILD}/arch/arm64/boot/Image"
	VMLINUX="${KBUILD}/vmlinux"
	[ -s "${DTB}" ] || fail "missing DTB: ${DTB}"
	[ -s "${IMAGE}" ] || fail "missing Image: ${IMAGE}"
	[ -s "${VMLINUX}" ] || fail "missing vmlinux: ${VMLINUX}"

	PANEL_PH=$(fdtget -t x "${DTB}" /chosen/framebuffer panel)
	NODE_PH=$(fdtget -t x "${DTB}" /panel phandle)
	W_MM=$(fdtget -t u "${DTB}" /panel width-mm)
	H_MM=$(fdtget -t u "${DTB}" /panel height-mm)
	[ "${PANEL_PH}" = "${NODE_PH}" ] || fail "phandle mismatch: /chosen/framebuffer=${PANEL_PH} /panel=${NODE_PH}"
	[ "${W_MM}" = "71" ] || fail "expected /panel width-mm=71, got '${W_MM}'"
	[ "${H_MM}" = "158" ] || fail "expected /panel height-mm=158, got '${H_MM}'"
	if fdtget "${DTB}" /panel compatible >/dev/null 2>&1; then
		fail "/panel unexpectedly defines compatible (would require a bound panel driver)"
	fi
	python3 - "${IMAGE}" "${DTB}" <<'PYEOF'
import pathlib, sys
img = pathlib.Path(sys.argv[1]).read_bytes()
dtb = pathlib.Path(sys.argv[2]).read_bytes()
assert img.find(dtb) != -1, "compiled DTB not found embedded inside Image"
PYEOF
	ok "outdir DTB embeds 71x158 mm /panel (phandle 0x${PANEL_PH}) inside Image"

	aarch64-linux-gnu-nm "${VMLINUX}" > "${TMPDIR_ROOT}/vmlinux.syms"
	grep -q ' parse_panel$' "${TMPDIR_ROOT}/vmlinux.syms" \
		|| fail "vmlinux missing parse_panel symbol from drivers/of/property.c"
	DISASM=$(aarch64-linux-gnu-objdump -d --disassemble=parse_panel "${VMLINUX}")
	grep -q 'of_device_is_compatible' <<< "${DISASM}" \
		|| fail "vmlinux parse_panel missing of_device_is_compatible() guard (v82-like unguarded supplier link)"
	grep -qE 'of_property_present|of_find_property' <<< "${DISASM}" \
		|| fail "vmlinux parse_panel missing compatible check on supplier /panel node"
	grep -q ' simpledrm_probe$' "${TMPDIR_ROOT}/vmlinux.syms" \
		|| fail "vmlinux missing simpledrm_probe symbol"
	ok "vmlinux parse_panel disassembly enforces simple-framebuffer + compatible check and simpledrm_probe exists"
fi

echo "ALL_TESTS_PASSED (${PASS})"
