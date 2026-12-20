#!/usr/bin/env bash
# imgcheck.sh — run every image gate in one pass and report one line per gate.
#
# Contract:
#   imgcheck.sh <image-ref> [--repo DIR] [--archive FILE]
#   imgcheck.sh --print-gates <image-ref>      # print the exact commands, unexpanded
#
# Statuses: OK | SKIP:<reason> | FAIL:<gate> | ERROR:<tool>
# Exit codes: 0 all OK or SKIP, 1 a gate failed, 2 a threshold gate failed, 3 tool missing or input unrecognised.

set -uo pipefail

BIN="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
: "${TRIVY_CACHE_DIR:=${XDG_CACHE_HOME:-$HOME/.cache}/imgcheck/trivy}"
: "${GRYPE_DB_CACHE_DIR:=${XDG_CACHE_HOME:-$HOME/.cache}/imgcheck/grype}"
export TRIVY_CACHE_DIR GRYPE_DB_CACHE_DIR

REPO=""
ARCHIVE=""
IMG=""
PRINT=0

usage() {
	printf 'usage: %s <image-ref> [--repo DIR] [--archive FILE]\n       %s --print-gates <image-ref>\n' "$0" "$0"
}

while [ $# -gt 0 ]; do
	case "$1" in
		--print-gates) PRINT=1; shift ;;
		--repo) REPO="${2:-}"; shift 2 ;;
		--archive) ARCHIVE="${2:-}"; shift 2 ;;
		-h | --help) usage; exit 0 ;;
		-*) printf 'unknown option: %s\n' "$1" >&2; usage >&2; exit 3 ;;
		*) IMG="$1"; shift ;;
	esac
done

if [ -z "$IMG" ]; then
	usage >&2
	exit 3
fi

if [ -n "$REPO" ]; then
	REF_DIR="$(cd -- "$REPO" && pwd)"
else
	REF_DIR="."
fi

# The repo may keep the build inputs in a build/ subdirectory (local research tree) or at
# its root (the published repository). Use build/ when it exists, otherwise the repo root.
if [ -d "$REF_DIR/build" ]; then
	SRC_DIR="$REF_DIR/build"
	SRC_REL="build/"
else
	SRC_DIR="$REF_DIR"
	SRC_REL=""
fi

DOCKERFILE="$SRC_DIR/Dockerfile"
SHELLS_DIR="$SRC_DIR"
HADOLINT_CFG="$SRC_DIR/.hadolint.yaml"
DIVE_CFG="$SRC_DIR/.dive-ci"
SBOM="$PWD/sbom.cdx.json"

print_gates() {
	echo "\$BIN/hadolint --config ${SRC_REL}.hadolint.yaml ${SRC_REL}Dockerfile"
	echo "\$BIN/shellcheck -S warning ${SRC_REL}start.sh ${SRC_REL}fetch-weights.sh"
	echo "\$BIN/trivy image --image-src remote --severity HIGH,CRITICAL --exit-code 1 $IMG"
	echo "\$BIN/syft registry:$IMG -o cyclonedx-json=sbom.cdx.json -q"
	echo "\$BIN/grype sbom:sbom.cdx.json --fail-on critical"
	echo "CI=true \$BIN/dive docker-archive:${ARCHIVE:-image.tar} --ci-config ${SRC_REL}.dive-ci"
}

if [ "$PRINT" = 1 ]; then
	print_gates
	exit 0
fi

need() {
	command -v "$1" >/dev/null 2>&1 || { printf 'ERROR: missing tool %s\n' "$1" >&2; return 1; }
}

rows=()
code=0

add() { rows+=("$1|$2"); }
missing=0

# --- hadolint -------------------------------------------------------------
if [ -z "$REPO" ]; then
	add hadolint "SKIP:hadolint:no-repo"
elif ! need "$BIN/hadolint"; then
	add hadolint "ERROR:hadolint"; missing=1
else
	if "$BIN/hadolint" --config "$HADOLINT_CFG" "$DOCKERFILE" >/dev/null 2>&1; then
		add hadolint OK
	else
		add hadolint "FAIL:hadolint"; code=1
	fi
fi

# --- shellcheck -----------------------------------------------------------
if [ -z "$REPO" ]; then
	add shellcheck "SKIP:shellcheck:no-repo"
elif ! need "$BIN/shellcheck"; then
	add shellcheck "ERROR:shellcheck"; missing=1
else
	if "$BIN/shellcheck" -S warning "$SHELLS_DIR"/start.sh "$SHELLS_DIR"/fetch-weights.sh; then
		add shellcheck OK
	else
		add shellcheck "FAIL:shellcheck"; code=1
	fi
fi

# --- trivy ----------------------------------------------------------------
if ! need "$BIN/trivy"; then
	add trivy "ERROR:trivy"; missing=1
else
	"$BIN/trivy" image --image-src remote --severity HIGH,CRITICAL --exit-code 1 "$IMG" >"$PWD/trivy-report.txt" 2>&1
	rc=$?
	case $rc in
		0) add trivy OK ;;
		1) add trivy "FAIL:trivy"; code=2 ;;
		*) add trivy "ERROR:trivy(rc=$rc)"; missing=1 ;;
	esac
fi

# --- syft -----------------------------------------------------------------
if ! need "$BIN/syft"; then
	add syft "ERROR:syft"; missing=1
else
	if "$BIN/syft" "registry:$IMG" -o "cyclonedx-json=$SBOM" -q >/dev/null 2>&1; then
		add syft OK
	else
		add syft "FAIL:syft"; code=1
	fi
fi

# --- grype ----------------------------------------------------------------
if ! need "$BIN/grype"; then
	add grype "ERROR:grype"; missing=1
elif [ ! -s "$SBOM" ]; then
	add grype "SKIP:grype:no-sbom"
else
	"$BIN/grype" "sbom:$SBOM" --fail-on critical >"$PWD/grype-report.txt" 2>&1
	rc=$?
	case $rc in
		0) add grype OK ;;
		2) add grype "FAIL:grype"; code=2 ;;
		*) add grype "ERROR:grype(rc=$rc)"; missing=1 ;;
	esac
fi

# --- dive -----------------------------------------------------------------
if [ -z "$ARCHIVE" ]; then
	add dive "SKIP:dive:no-archive"
elif ! need "$BIN/dive"; then
	add dive "ERROR:dive"; missing=1
else
	if CI=true "$BIN/dive" "docker-archive:$ARCHIVE" --ci-config "$DIVE_CFG" >"$PWD/dive-report.txt" 2>&1; then
		add dive OK
	else
		add dive "FAIL:dive"; code=1
	fi
fi

printf '%-10s %s\n' GATE STATUS
for r in "${rows[@]}"; do
	printf '%-10s %s\n' "${r%%|*}" "${r#*|}"
done

if [ "$missing" = 1 ]; then
	exit 3
fi
exit "$code"
