#!/usr/bin/env bash
# Download the weight files listed in models.tsv: two GGUF shards + the LoRA adapter.
# Idempotent and resumable: a file of the recorded size is accepted, its hash is verified
# once after download (or on demand with --verify).
#
# models.tsv is the only source of truth (step 3.5b, R8). Nothing here is hard-coded:
# repository, subdirectory, file name, byte count, sha256, revision and hosting source
# (Hugging Face or this GitHub repo) all come from it.
#
# Usage:
#   fetch-weights.sh            # download what is missing or truncated
#   fetch-weights.sh --verify   # additionally re-hash files that already have the right size
set -euo pipefail

MODEL_DIR="${MODEL_DIR:-/workspace/models}"
TSV="${MODELS_TSV:-/app/models.tsv}"
VERIFY_ALL=0
[ "${1:-}" = "--verify" ] && VERIFY_ALL=1

[ -f "$TSV" ] || { echo "models.tsv not found: $TSV" >&2; exit 1; }
mkdir -p "$MODEL_DIR"

sha_of() { sha256sum "$1" | cut -d' ' -f1; }
bytes_of() { [ -f "$1" ] && stat -c %s "$1" || echo 0; }

verify_hash() {  # $1 path, $2 expected sha256
    local actual
    echo "  verifying sha256 (reads the whole file)"
    actual=$(sha_of "$1")
    if [ "$actual" != "$2" ]; then
        echo "  sha256 mismatch for $1" >&2
        echo "  actual   $actual" >&2
        echo "  expected $2" >&2
        return 1
    fi
    echo "  sha256 ok"
}

# Read models.tsv without tabs collapsing: IFS is a literal tab.
# Column 7 (source) is optional: an empty value means Hugging Face.
while IFS=$'\t' read -r repo subdir file want_bytes want_sha revision source; do
    case "$repo" in ''|'#'*) continue ;; esac
    source="${source:-hf}"

    # file may carry a repo path (gh rows live under weights/); the local name is the basename.
    target="$MODEL_DIR/$subdir/${file##*/}"
    mkdir -p "$MODEL_DIR/$subdir"

    # Pinned URL: the revision is a commit id, never "main".
    case "$source" in
        hf) url="https://huggingface.co/${repo}/resolve/${revision}/${file}" ;;
        gh) url="https://raw.githubusercontent.com/${repo}/${revision}/${file}" ;;
        *)  echo "unknown source '$source' for $file" >&2; exit 1 ;;
    esac

    have=$(bytes_of "$target")
    if [ "$have" = "$want_bytes" ]; then
        echo "present: $target ($have bytes)"
        [ "$VERIFY_ALL" = "1" ] && verify_hash "$target" "$want_sha"
        continue
    fi

    echo "fetching: $file"
    echo "  from   $url"
    if [ "$have" != "0" ]; then
        echo "  have $have of $want_bytes bytes, resuming"
    fi

    # -C - resumes a partial file; --retry survives flaky host links.
    curl -fL --retry 20 --retry-delay 5 --retry-all-errors \
         -C - -o "$target" "$url"

    final=$(bytes_of "$target")
    if [ "$final" != "$want_bytes" ]; then
        echo "  size mismatch: $final != $want_bytes" >&2
        exit 1
    fi
    verify_hash "$target" "$want_sha"
    echo "  ready: $target"
done < "$TSV"

echo "all weight files ready under $MODEL_DIR"
