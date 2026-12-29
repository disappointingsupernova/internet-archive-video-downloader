
#!/usr/bin/env bash
set -Eeuo pipefail

ONE_PER_VIDEO=0
SKIP_EXISTING_VARIANT=0
PREFER="mp4,mkv,m4v,webm,mov,avi,mpeg,mpg,wmv,flv,ts,ogv,3gp"
EXCLUDE=()
EXCLUDE_MATCH=()

usage() {
    cat <<'EOF'
Usage:
  archive-video-download.sh [OPTIONS] URL OUTPUT_DIR

Options:
  --one-per-video           Select one format per video
  --prefer EXT,EXT          Preferred formats, in order
  --exclude DIR, -e DIR     Exclude a directory (repeatable)
  --exclude-match STR, -m   Exclude files whose name contains STR (repeatable)
  --skip-existing-variant   Don't download if another local
                            video format already exists
  -h, --help                Show this help

Examples:
  archive-video-download.sh \
    --one-per-video \
    --prefer mp4,mkv \
    --skip-existing-variant \
    "https://archive.org/details/example" \
    "/mnt/media/movies"
EOF
}

POSITIONAL=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --one-per-video)
            ONE_PER_VIDEO=1
            shift
            ;;
        --skip-existing-variant)
            SKIP_EXISTING_VARIANT=1
            shift
            ;;
        --exclude|-e)
            [[ $# -ge 2 ]] || {
                echo "ERROR: --exclude requires a value" >&2
                exit 1
            }
            EXCLUDE+=("$2")
            shift 2
            ;;
        --exclude-match|-m)
            [[ $# -ge 2 ]] || {
                echo "ERROR: --exclude-match requires a value" >&2
                exit 1
            }
            EXCLUDE_MATCH+=("$2")
            shift 2
            ;;
        --prefer)
            [[ $# -ge 2 ]] || {
                echo "ERROR: --prefer requires a value" >&2
                exit 1
            }
            PREFER="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        -*)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

if [[ ${#POSITIONAL[@]} -ne 2 ]]; then
    usage
    exit 1
fi

for cmd in python3 curl wget; do
    command -v "$cmd" >/dev/null || {
        echo "Missing dependency: $cmd" >&2
        exit 1
    }
done

ARCHIVE_URL="${POSITIONAL[0]}"
OUTPUT_DIR="${POSITIONAL[1]}"

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Parse and validate identifier, and extract optional subdirectory prefix
read -r IDENTIFIER SUBDIR < <(python3 - "$ARCHIVE_URL" <<'PY'
import sys
from urllib.parse import urlparse, unquote

value = sys.argv[1].strip()
subdir = ""

if "://" not in value:
    ident = value
else:
    parsed = urlparse(value)

    if parsed.scheme not in ("http", "https"):
        sys.exit("Invalid URL scheme")

    if parsed.hostname not in ("archive.org", "www.archive.org"):
        sys.exit("Not an Internet Archive URL")

    parts = parsed.path.strip("/").split("/")

    if len(parts) < 2 or parts[0] not in ("details", "download"):
        sys.exit("Expected an Archive.org item URL")

    ident = unquote(parts[1])

    # Anything after the identifier is a subdirectory prefix
    if len(parts) > 2:
        subdir = "/".join(unquote(p) for p in parts[2:]).strip("/")

if not ident or "/" in ident or ident in (".", ".."):
    sys.exit("Invalid identifier")

print(ident, subdir)
PY
)

ENCODED_ID="$(python3 - "$IDENTIFIER" <<'PY'
import sys
from urllib.parse import quote
print(quote(sys.argv[1], safe=""))
PY
)"

echo "======================================"
echo " Internet Archive Video Downloader"
echo "======================================"
echo "Item:          $IDENTIFIER"
echo "Subdirectory:  ${SUBDIR:-(none)}"
echo "Output:        $OUTPUT_DIR"
echo "One per video: $ONE_PER_VIDEO"
echo "Skip variants: $SKIP_EXISTING_VARIANT"
echo "Preferences:   $PREFER"
echo "Excluded dirs: ${EXCLUDE[*]:-(none)}"
echo "Excl. matches: ${EXCLUDE_MATCH[*]:-(none)}"
echo

echo "[INFO] Fetching metadata..."

curl -fLsS \
    --retry 5 \
    --connect-timeout 20 \
    "https://archive.org/metadata/$ENCODED_ID" \
    -o "$TMP_DIR/metadata.json"

cat > "$TMP_DIR/manifest.py" <<'PY'
import json
import sys
import os
import re
from pathlib import Path, PurePosixPath
from urllib.parse import quote
from collections import defaultdict

args = sys.argv[1:]
split = args.index("--match") if "--match" in args else len(args)
fixed_args = args[:8]
exclude_dirs  = args[8:split]
exclude_match = args[split+1:]

(
    metadata_file,
    identifier,
    output_dir,
    one_per_video,
    skip_existing,
    preferred,
    multi_count_file,
    subdir
) = fixed_args

one_per_video = one_per_video == "1"
skip_existing = skip_existing == "1"
subdir = subdir.strip("/")
exclude_dirs  = [d.strip("/").casefold() for d in exclude_dirs  if d.strip()]
exclude_match = [m.casefold()            for m in exclude_match if m.strip()]

extensions = {
    ".mp4", ".mkv", ".avi", ".mov",
    ".webm", ".m4v", ".mpeg", ".mpg",
    ".wmv", ".flv", ".ts", ".ogv", ".3gp"
}

preferred = [
    "." + x.strip().lower().lstrip(".")
    for x in preferred.split(",")
    if x.strip()
]

if not preferred or any(x not in extensions for x in preferred):
    sys.exit("Invalid --prefer extension list")

with open(metadata_file, encoding="utf-8") as fh:
    metadata = json.load(fh)

if metadata.get("is_dark") or metadata.get("is_dark_item"):
    sys.exit("Archive item is restricted or unavailable")

# Common Internet Archive derivative suffixes.
# Only remove suffixes that strongly indicate
# transcoded versions of the same source video.
derivative_suffixes = (
    "_512kb",
    "_256kb",
    "_h264",
    "_h265",
    "_x264",
    "_x265"
)

def normalise_stem(stem):
    s = stem.casefold()

    changed = True
    while changed:
        changed = False
        for suffix in derivative_suffixes:
            if s.endswith(suffix):
                s = s[:-len(suffix)]
                changed = True
                break

    return s

def identity(name):
    path = PurePosixPath(name)
    return (
        str(path.parent).casefold(),
        normalise_stem(path.stem)
    )

def preference(entry):
    name = entry["name"]
    extension = PurePosixPath(name).suffix.lower()

    try:
        priority = preferred.index(extension)
    except ValueError:
        priority = len(preferred) + 1

    source_priority = (
        0 if entry.get("source") == "original" else 1
    )

    try:
        size = int(entry.get("size", 0))
    except (TypeError, ValueError):
        size = 0

    # Format priority first, original source second,
    # then larger file as final tie-breaker.
    return (priority, source_priority, -size, name)

files = []

for entry in metadata.get("files", []):
    name = entry.get("name", "")

    if not name or not isinstance(name, str):
        continue

    parts = name.split("/")

    # Prevent path traversal or unsafe local paths.
    if (
        name.startswith("/")
        or "\\" in name
        or any(p in ("", ".", "..") for p in parts)
    ):
        continue

    path = PurePosixPath(name)
    extension = path.suffix.lower()

    if extension not in extensions:
        continue

    # If a subdirectory was specified, only include files under it.
    if subdir and not name.startswith(subdir + "/"):
        continue

    # Exclude any file whose path contains an excluded directory component.
    if exclude_dirs:
        name_parts = [p.casefold() for p in name.split("/")[:-1]]
        if any(ex in name_parts for ex in exclude_dirs):
            continue

    # Exclude any file whose filename contains an excluded string.
    filename = PurePosixPath(name).name.casefold()
    if any(m in filename for m in exclude_match):
        continue

    files.append(entry)

print(f"[INFO] Video files found: {len(files)}", file=sys.stderr)

# Drop .ia.* derivatives only when a non-.ia variant exists for that video.
# Compare by directory + normalised stem (ignoring the .ia suffix itself).
ia_stems = set()
for entry in files:
    p = PurePosixPath(entry["name"])
    if p.stem.endswith(".ia"):
        # The real stem is everything before the trailing .ia
        ia_stems.add((str(p.parent).casefold(), p.stem[:-3].casefold()))

non_ia_stems = set()
for entry in files:
    p = PurePosixPath(entry["name"])
    if not p.stem.endswith(".ia"):
        non_ia_stems.add((str(p.parent).casefold(), p.stem.casefold()))

files = [
    e for e in files
    if not (
        PurePosixPath(e["name"]).stem.endswith(".ia")
        and (
            str(PurePosixPath(e["name"]).parent).casefold(),
            PurePosixPath(e["name"]).stem[:-3].casefold()
        ) in non_ia_stems
    )
]

# Build groups from the filtered list for one_per_video selection and multi count.
groups = defaultdict(list)
for entry in files:
    groups[identity(entry["name"])].append(entry)

multi_groups = sum(1 for g in groups.values() if len(g) > 1)

with open(multi_count_file, "w") as fh:
    fh.write(str(multi_groups))

# Pick only one file from each matching group.
if one_per_video:
    selected = [
        min(group, key=preference)
        for group in groups.values()
    ]
else:
    selected = files

selected.sort(key=lambda x: x["name"].casefold())

print(
    f"[INFO] Selected video files: {len(selected)}",
    file=sys.stderr
)

# Check local files for existing alternative formats.
# Limit checks to directories containing selected files.
existing = defaultdict(list)

if skip_existing:
    directories = {
        str(PurePosixPath(e["name"]).parent)
        for e in selected
    }

    for rel_dir in directories:
        local_dir = os.path.join(output_dir, rel_dir)

        if not os.path.isdir(local_dir):
            continue

        for filename in os.listdir(local_dir):
            local_path = os.path.join(local_dir, filename)

            if not os.path.isfile(local_path):
                continue

            if Path(filename).suffix.lower() not in extensions:
                continue

            if os.path.getsize(local_path) <= 0:
                continue

            relative = str(PurePosixPath(rel_dir) / filename)
            existing[identity(relative)].append(relative)

download_count = 0
skipped_count = 0

for entry in selected:
    name = entry["name"]
    key = identity(name)

    alternatives = [
        item for item in existing.get(key, [])
        if item.casefold() != name.casefold()
    ]

    if skip_existing and alternatives:
        print(
            f"[SKIP] {name} - existing variant: "
            f"{alternatives[0]}",
            file=sys.stderr
        )
        skipped_count += 1
        continue

    url = (
        "https://archive.org/download/"
        + identifier
        + "/"
        + quote(name, safe="/")
    )

    # Strip subdir prefix from local path so files land directly in output_dir.
    local_name = name[len(subdir):].lstrip("/") if subdir else name

    size = str(entry.get("size", ""))
    md5  = str(entry.get("md5",  ""))
    sha1 = str(entry.get("sha1", ""))

    for value in (url, local_name, size, md5, sha1):
        sys.stdout.buffer.write(
            value.encode("utf-8") + b"\0"
        )

    download_count += 1

print(
    f"[INFO] Queued: {download_count}, "
    f"existing variants skipped: {skipped_count}",
    file=sys.stderr
)
PY

build_manifest() {
    python3 "$TMP_DIR/manifest.py" \
        "$TMP_DIR/metadata.json" \
        "$ENCODED_ID" \
        "$OUTPUT_DIR" \
        "$ONE_PER_VIDEO" \
        "$SKIP_EXISTING_VARIANT" \
        "$PREFER" \
        "$TMP_DIR/multi_count" \
        "$SUBDIR" \
        "${EXCLUDE[@]:-}" \
        "--match" \
        "${EXCLUDE_MATCH[@]:-}" \
        > "$TMP_DIR/manifest.bin"
}

build_manifest

# If a subdirectory was detected, ask whether to use it or download the whole item.
if [[ -n "$SUBDIR" ]]; then
    echo
    echo "[INFO] URL contains subdirectory: $SUBDIR"
    printf "       Download this subdirectory only? [Y/n] "
    read -r REPLY </dev/tty

    if [[ "$REPLY" =~ ^[Nn]$ ]]; then
        SUBDIR=""
        echo "[INFO] Downloading entire item"
        build_manifest
    fi
fi

# If --one-per-video wasn't set and multiple formats exist, prompt.
if [[ "$ONE_PER_VIDEO" -eq 0 && -f "$TMP_DIR/multi_count" ]]; then
    MULTI_COUNT="$(cat "$TMP_DIR/multi_count")"

    if [[ "$MULTI_COUNT" =~ ^[0-9]+$ && "$MULTI_COUNT" -gt 0 ]]; then
        echo
        echo "[INFO] $MULTI_COUNT video(s) have multiple formats available."
        printf "       Enable --one-per-video to download only the preferred format? [Y/n] "
        read -r REPLY </dev/tty

        if [[ ! "$REPLY" =~ ^[Nn]$ ]]; then
            ONE_PER_VIDEO=1
            echo "[INFO] One-per-video enabled (preference: $PREFER)"
            build_manifest
        fi
    fi
fi

TOTAL=0
SUCCESS=0
FAILED_FIRST=0
RETRIED_OK=0
FAILED_FINAL=0
SKIPPED=0

: > "$TMP_DIR/retry.bin"

# Fast pre-check: verify already-downloaded files in Python and remove them
# from the manifest so the download loop only sees files that need work.
python3 - "$TMP_DIR/manifest.bin" "$OUTPUT_DIR" "$TMP_DIR/precheck.txt" <<'PY'
import sys
import os
import hashlib
from concurrent.futures import ThreadPoolExecutor, as_completed

manifest_path, output_dir, count_file = sys.argv[1], sys.argv[2], sys.argv[3]

with open(manifest_path, "rb") as fh:
    data = fh.read()

fields = [e.decode("utf-8") for e in data.split(b"\0") if e]
records = [fields[i:i+5] for i in range(0, len(fields), 5)]
records = [r for r in records if len(r) == 5]

def check(record):
    url, name, size, md5, sha1 = record
    dest = os.path.join(output_dir, name)

    if not os.path.isfile(dest):
        return record, False
    try:
        local_size = os.path.getsize(dest)
    except OSError:
        return record, False
    if size and local_size != int(size):
        return record, False

    if sha1:
        h = hashlib.sha1()
        with open(dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return record, h.hexdigest() == sha1
    elif md5:
        h = hashlib.md5()
        with open(dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return record, h.hexdigest() == md5
    return record, True

total = len(records)
completed = 0
results = {}

with ThreadPoolExecutor(max_workers=8) as pool:
    futures = {pool.submit(check, r): r for r in records}
    for future in as_completed(futures):
        completed += 1
        record, ok = future.result()
        results[id(futures[future])] = (record, ok)
        print(f"[INFO] Checking {completed}/{total}", file=sys.stderr, end="\r")

keep    = [r for r, ok in results.values() if not ok]
skipped = sum(1 for _, ok in results.values() if ok)

# Preserve original manifest order for keep list
record_ids = {id(r): r for r in records}
keep = [r for r in records if not results[id(r)][1]]

print(f"\n[INFO] Pre-check: {skipped} already complete, {len(keep)} to download", file=sys.stderr)

with open(manifest_path, "wb") as fh:
    for record in keep:
        for field in record:
            fh.write(field.encode("utf-8") + b"\0")

with open(count_file, "w") as fh:
    fh.write(str(skipped))
PY

SKIPPED=$(cat "$TMP_DIR/precheck.txt")
TOTAL=0
SUCCESS=0
FAILED_FIRST=0
RETRIED_OK=0
FAILED_FINAL=0

: > "$TMP_DIR/retry.bin"

download_file() {
    local URL="$1" NAME="$2" SIZE="$3" MD5="$4" SHA1="$5"
    local DEST="$OUTPUT_DIR/$NAME"
    mkdir -p "$(dirname "$DEST")"

    if wget \
        --continue \
        --tries=5 \
        --timeout=60 \
        --waitretry=5 \
        --progress=bar:force \
        --output-document="$DEST" \
        "$URL"; then

        local PASS=1

        if [[ "$SIZE" =~ ^[0-9]+$ ]] &&
           [[ "$(stat -c %s "$DEST")" -ne "$SIZE" ]]; then
            echo "[ERROR] Size mismatch"
            PASS=0
        elif [[ -n "$SHA1" ]] && command -v sha1sum >/dev/null 2>&1; then
            echo "$SHA1  $DEST" | sha1sum -c --status || { echo "[ERROR] SHA1 mismatch"; PASS=0; }
        elif [[ -n "$MD5" ]] && command -v md5sum >/dev/null 2>&1; then
            echo "$MD5  $DEST" | md5sum -c --status || { echo "[ERROR] MD5 mismatch"; PASS=0; }
        fi

        [[ "$PASS" -eq 1 ]] && return 0 || return 1
    else
        echo "[ERROR] Download failed"
        return 1
    fi
}

while IFS= read -r -d '' URL &&
      IFS= read -r -d '' NAME &&
      IFS= read -r -d '' SIZE &&
      IFS= read -r -d '' MD5 &&
      IFS= read -r -d '' SHA1; do

    ((TOTAL+=1))
    echo
    echo "[$TOTAL] $NAME"

    download_file "$URL" "$NAME" "$SIZE" "$MD5" "$SHA1" || RC=$?
    RC=${RC:-0}

    if [[ $RC -eq 0 ]]; then
        ((SUCCESS+=1))
    else
        ((FAILED_FIRST+=1))
        for value in "$URL" "$NAME" "$SIZE" "$MD5" "$SHA1"; do
            printf '%s\0' "$value"
        done >> "$TMP_DIR/retry.bin"
    fi

    sleep $(( RANDOM % 4 + 2 ))

done < "$TMP_DIR/manifest.bin"

# Retry pass
if [[ "$FAILED_FIRST" -gt 0 ]]; then
    echo
    echo "======================================"
    echo " Retrying $FAILED_FIRST failed file(s)"
    echo "======================================"
    sleep 10

    while IFS= read -r -d '' URL &&
          IFS= read -r -d '' NAME &&
          IFS= read -r -d '' SIZE &&
          IFS= read -r -d '' MD5 &&
          IFS= read -r -d '' SHA1; do

        echo
        echo "[RETRY] $NAME"

        download_file "$URL" "$NAME" "$SIZE" "$MD5" "$SHA1" || RC=$?
        RC=${RC:-0}

        if [[ $RC -eq 0 ]]; then
            ((RETRIED_OK+=1))
        else
            ((FAILED_FINAL+=1))
        fi

        sleep $(( RANDOM % 4 + 2 ))

    done < "$TMP_DIR/retry.bin"
fi

echo
echo "======================================"
echo " Download summary"
echo "======================================"
echo "Queued:             $TOTAL"
echo "Downloaded:         $SUCCESS"
echo "Already complete:   $SKIPPED"
echo "Failed (first pass):$FAILED_FIRST"
echo "Retried OK:         $RETRIED_OK"
echo "Failed (final):     $FAILED_FINAL"
echo "Location:           $OUTPUT_DIR"

[[ "$FAILED_FINAL" -eq 0 ]]
