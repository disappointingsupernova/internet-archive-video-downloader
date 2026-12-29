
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

for cmd in python3 curl; do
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

# Detect directory components with extra data (years, parentheticals) and offer to clean them.
python3 - "$TMP_DIR/manifest.bin" "$TMP_DIR/dirclean.txt" <<'PY'
import sys
import re
from pathlib import PurePosixPath

manifest_path, preview_path = sys.argv[1], sys.argv[2]

with open(manifest_path, "rb") as fh:
    data = fh.read()

fields  = [e.decode("utf-8") for e in data.split(b"\0") if e]
records = [tuple(fields[i:i+5]) for i in range(0, len(fields), 5)]
records = [r for r in records if len(r) == 5]

# Collect unique directory components across all local paths (field index 1)
dirs = set()
for url, name, size, md5, sha1 in records:
    parts = PurePosixPath(name).parts[:-1]  # exclude filename
    for p in parts:
        dirs.add(p)

# A dir is "dirty" if it contains a parenthetical or a standalone 4-digit year
dirty_re = re.compile(r"\s*\(.*?\)|\s+\d{4}(?:-\d{2,4})?$")
renames = {}
for d in sorted(dirs):
    cleaned = dirty_re.sub("", d).strip()
    if cleaned != d:
        renames[d] = cleaned

with open(preview_path, "w", encoding="utf-8") as fh:
    for old, new in sorted(renames.items()):
        fh.write(f"{old}\t{new}\n")
PY

if [[ -s "$TMP_DIR/dirclean.txt" ]]; then
    echo
    echo "[INFO] Directory names with extra data detected:"
    while IFS=$'\t' read -r OLD NEW; do
        echo "       '$OLD'  →  '$NEW'"
    done < "$TMP_DIR/dirclean.txt"
    printf "       Clean directory names? [Y/n] "
    read -r REPLY </dev/tty

    if [[ ! "$REPLY" =~ ^[Nn]$ ]]; then
        # Rewrite manifest with cleaned directory names
        python3 - "$TMP_DIR/manifest.bin" "$TMP_DIR/dirclean.txt" <<'PY'
import sys
import re
from pathlib import PurePosixPath

manifest_path, renames_path = sys.argv[1], sys.argv[2]

renames = {}
with open(renames_path, encoding="utf-8") as fh:
    for line in fh:
        old, new = line.rstrip("\n").split("\t", 1)
        renames[old] = new

def clean_path(name):
    parts = list(PurePosixPath(name).parts)
    parts[:-1] = [renames.get(p, p) for p in parts[:-1]]
    return "/".join(parts)

with open(manifest_path, "rb") as fh:
    data = fh.read()

fields  = [e.decode("utf-8") for e in data.split(b"\0") if e]
records = [tuple(fields[i:i+5]) for i in range(0, len(fields), 5)]
records = [r for r in records if len(r) == 5]

with open(manifest_path, "wb") as fh:
    for url, name, size, md5, sha1 in records:
        cleaned = clean_path(name)
        for value in (url, cleaned, size, md5, sha1):
            fh.write(value.encode("utf-8") + b"\0")
PY
        echo "[INFO] Directory names cleaned"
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
records = [tuple(fields[i:i+5]) for i in range(0, len(fields), 5)]
records = [r for r in records if len(r) == 5]

def check(record):
    url, name, size, md5, sha1 = record
    dest = os.path.join(output_dir, name)

    if not os.path.isfile(dest):
        return record, "missing"
    try:
        local_size = os.path.getsize(dest)
    except OSError:
        return record, "missing"
    if size and local_size != int(size):
        return record, "incomplete"
    if sha1:
        h = hashlib.sha1()
        with open(dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return record, "complete" if h.hexdigest() == sha1 else "incomplete"
    if md5:
        h = hashlib.md5()
        with open(dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return record, "complete" if h.hexdigest() == md5 else "incomplete"
    return record, "complete"

total     = len(records)
completed = 0
results   = {}

with ThreadPoolExecutor(max_workers=8) as pool:
    futures = {pool.submit(check, r): r for r in records}
    for future in as_completed(futures):
        completed += 1
        record, status = future.result()
        results[id(futures[future])] = (record, status)
        print(f"[INFO] Checking {completed}/{total}", file=sys.stderr, end="\r")

complete   = sum(1 for _, s in results.values() if s == "complete")
incomplete = sum(1 for _, s in results.values() if s == "incomplete")
missing    = sum(1 for _, s in results.values() if s == "missing")
keep       = [r for r in records if results[id(r)][1] != "complete"]

print(f"\n[INFO] Pre-check: {complete} complete, {incomplete} incomplete/corrupt, {missing} missing", file=sys.stderr)

with open(manifest_path, "wb") as fh:
    for record in keep:
        for field in record:
            fh.write(field.encode("utf-8") + b"\0")

with open(count_file, "w") as fh:
    fh.write(str(complete))
PY

SKIPPED=$(cat "$TMP_DIR/precheck.txt")

# Parallel download engine with adaptive concurrency and exponential backoff
python3 - "$TMP_DIR/manifest.bin" "$OUTPUT_DIR" "$TMP_DIR/dl_result.txt" <<'PY'
import sys
import os
import hashlib
import subprocess
import threading
import time
import random
from collections import deque
from concurrent.futures import ThreadPoolExecutor, as_completed

manifest_path, output_dir, result_file = sys.argv[1], sys.argv[2], sys.argv[3]

with open(manifest_path, "rb") as fh:
    data = fh.read()

fields = [e.decode("utf-8") for e in data.split(b"\0") if e]
records = [tuple(fields[i:i+5]) for i in range(0, len(fields), 5)]
records = [r for r in records if len(r) == 5]

if not records:
    with open(result_file, "w") as fh:
        fh.write("0 0 0 0")
    sys.exit(0)

lock          = threading.Lock()
workers       = 3
max_workers   = 4
success_run   = 0
scale_after   = 5
backoff       = 0
backoff_until = 0.0
failed        = []
retry_queue   = deque()

# Scrolling log lines and active slot tracking
log_lock     = threading.Lock()
log_lines    = []          # completed lines to print above the live block
active       = {}          # slot_id -> display string
active_lock  = threading.Lock()
stop_display = threading.Event()
total_files  = len(records)
done_count   = 0

import shutil
TERM_WIDTH = shutil.get_terminal_size((120, 24)).columns

def fmt_bar(done, total, width=24):
    if not total:
        return "[" + "-" * width + "]   ?%"
    frac  = min(done / total, 1.0)
    filled = int(frac * width)
    filled = min(filled, width)
    empty  = width - filled
    bar    = "=" * filled + ("" if filled == width else ">") + " " * (empty - (0 if filled == width else 1))
    return f"[{bar}] {frac*100:3.0f}%"

def fmt_size(b):
    if b >= 1_073_741_824: return f"{b/1_073_741_824:.1f}GB"
    if b >= 1_048_576:     return f"{b/1_048_576:.1f}MB"
    if b >= 1024:          return f"{b/1024:.1f}KB"
    return f"{b}B"

def truncate(s, n):
    return s if len(s) <= n else s[:n-1] + "…"

def redraw():
    """Erase live block, flush completed lines, redraw live block."""
    with log_lock:
        new_lines = log_lines[:]
        log_lines.clear()
    with active_lock:
        slots = list(active.items())

    n = getattr(redraw, "_last_lines", 0)
    if n:
        # Move up past live block and erase to end of screen
        sys.stderr.write(f"\033[{n}A\033[J")

    for line in new_lines:
        sys.stderr.write(line + "\n")

    live = [text for _, text in sorted(slots)]
    for line in live:
        sys.stderr.write(truncate(line, TERM_WIDTH) + "\n")

    redraw._last_lines = len(live)
    sys.stderr.flush()

def display_thread():
    while not stop_display.is_set():
        redraw()
        time.sleep(0.5)
    # Flush any remaining log lines and clear live block
    with active_lock:
        active.clear()
    redraw()

def log_done(msg):
    with log_lock:
        log_lines.append(msg)

def verify(dest, size, md5, sha1):
    if size:
        try:
            if os.path.getsize(dest) != int(size):
                return False
        except OSError:
            return False
    if sha1:
        h = hashlib.sha1()
        with open(dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return h.hexdigest() == sha1
    if md5:
        h = hashlib.md5()
        with open(dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return h.hexdigest() == md5
    return True

_slot_counter = 0
_slot_lock    = threading.Lock()

def next_slot():
    global _slot_counter
    with _slot_lock:
        _slot_counter += 1
        return _slot_counter

def download_one(record, attempt=1):
    global workers, success_run, backoff, backoff_until, done_count

    url, name, size, md5, sha1 = record
    dest = os.path.join(output_dir, name)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    label = os.path.basename(name)
    slot  = next_slot()

    wait = backoff_until - time.monotonic()
    if wait > 0:
        with active_lock:
            active[slot] = f"  [WAIT] {label} (backoff {wait:.0f}s)"
        time.sleep(wait)

    time.sleep(random.uniform(2, 5))

    # Progress file curl will append to every ~1s via --write-out with stderr
    # We track progress by polling the dest file size vs expected size
    expected = int(size) if size else 0
    start_size = os.path.getsize(dest) if os.path.isfile(dest) else 0
    start_time = time.monotonic()

    with active_lock:
        active[slot] = f"  [DL]   {label}  starting..."

    poll_stop  = threading.Event()
    def poll():
        samples = []  # (time, bytes) rolling window for speed
        while not poll_stop.is_set():
            try:
                now     = time.monotonic()
                current = os.path.getsize(dest) if os.path.isfile(dest) else start_size
                samples.append((now, current))
                # Keep only last 5 seconds of samples
                samples = [(t, b) for t, b in samples if now - t <= 5]
                if len(samples) >= 2:
                    dt    = samples[-1][0] - samples[0][0]
                    db    = samples[-1][1] - samples[0][1]
                    speed = db / dt if dt > 0 else 0
                else:
                    speed = 0
                bar   = fmt_bar(current, expected)
                eta_s = int((expected - current) / speed) if speed > 0 and expected > current else 0
                eta   = f"ETA {eta_s}s" if eta_s > 0 else ""
                label_w = 40
                with active_lock:
                    active[slot] = (f"  [DL] {truncate(label, label_w):<{label_w}}  "
                                    f"{bar}  "
                                    f"{fmt_size(current)}/{fmt_size(expected)}  "
                                    f"{fmt_size(int(speed))}/s  {eta}")
                if expected and current >= expected:
                    with active_lock:
                        active.pop(slot, None)
                    break
            except OSError:
                pass
            time.sleep(0.5)

    poller = threading.Thread(target=poll, daemon=True)
    poller.start()

    result = subprocess.run(
        [
            "curl",
            "--silent", "--show-error",
            "--location",
            "--continue-at", "-",
            "--retry", "3",
            "--retry-delay", "5",
            "--connect-timeout", "30",
            "--max-time", "3600",
            "--write-out", "%{http_code} %{size_download} %{speed_download} %{time_total}",
            "--output", dest,
            url,
        ],
        capture_output=True,
        text=True,
    )

    poll_stop.set()
    poller.join()
    with active_lock:
        active.pop(slot, None)

    last_line = result.stdout.strip().split("\n")[-1].strip()
    parts     = last_line.split()
    http_code = parts[0] if parts else ""

    with lock:
        done_count += 1
        dc = done_count

    if http_code in ("429", "503") or "rate" in result.stderr.lower():
        with lock:
            backoff = min(backoff * 2 if backoff else 15, 300)
            backoff_until = time.monotonic() + backoff
            if workers > 1:
                workers -= 1
            success_run = 0
        log_done(f"[WARN] Rate limited ({http_code}) — backing off {backoff}s, workers → {workers}")
        return record, "ratelimit"

    if result.returncode != 0 or http_code not in ("", "200", "206"):
        log_done(f"[ERROR] {name} — curl exit {result.returncode}, HTTP {http_code}")
        return record, "fail"

    if not verify(dest, size, md5, sha1):
        log_done(f"[ERROR] {name} — checksum mismatch")
        return record, "fail"

    with lock:
        success_run += 1
        backoff = max(0, backoff - 5)
        if success_run >= scale_after and workers < max_workers:
            workers += 1
            success_run = 0
            log_done(f"[INFO] Scaling up → {workers} workers")

    try:
        size_dl  = int(float(parts[1])) if len(parts) > 1 else 0
        speed    = int(float(parts[2])) if len(parts) > 2 else 0
        elapsed  = float(parts[3])      if len(parts) > 3 else 0
        log_done(f"[OK]  {name} ({fmt_size(size_dl)} @ {fmt_size(speed)}/s in {elapsed:.0f}s)  [{dc}/{total_files}]")
    except (ValueError, IndexError):
        log_done(f"[OK]  {name}  [{dc}/{total_files}]")

    return record, "ok"

# ── Start display thread ──────────────────────────────────────────────────────
dt = threading.Thread(target=display_thread, daemon=True)
dt.start()

log_done(f"[INFO] Starting downloads: {total_files} file(s), {workers} worker(s) initial")

# ── Main pass ─────────────────────────────────────────────────────────────────
remaining = list(records)
while remaining:
    with lock:
        w = workers
    batch, remaining = remaining[:w * 4], remaining[w * 4:]
    with ThreadPoolExecutor(max_workers=w) as pool:
        futures = {pool.submit(download_one, r): r for r in batch}
        for future in as_completed(futures):
            record, status = future.result()
            if status == "ratelimit":
                remaining.insert(0, record)
            elif status != "ok":
                retry_queue.append(record)

# ── Retry pass ────────────────────────────────────────────────────────────────
if retry_queue:
    log_done(f"[INFO] Retrying {len(retry_queue)} failed file(s) after 30s pause")
    time.sleep(30)
    with lock:
        workers = max(1, workers - 1)
    for record in list(retry_queue):
        _, status = download_one(record, attempt=2)
        if status != "ok":
            failed.append(record)
        time.sleep(random.uniform(3, 7))

stop_display.set()
dt.join()

failed_first = len(retry_queue)
retried_ok   = failed_first - len(failed)
failed_final = len(failed)
downloaded   = total_files - failed_first

with open(result_file, "w") as fh:
    fh.write(f"{downloaded} {failed_first} {retried_ok} {failed_final}")

if failed_final:
    sys.stderr.write(f"[WARN] {failed_final} file(s) failed after retry\n")
PY

read -r DL_SUCCESS FAILED_FIRST RETRIED_OK FAILED_FINAL < "$TMP_DIR/dl_result.txt"
TOTAL=$(( DL_SUCCESS + FAILED_FIRST ))

echo
echo "======================================"
echo " Download summary"
echo "======================================"
echo "Queued:             $TOTAL"
echo "Downloaded:         $DL_SUCCESS"
echo "Already complete:   $SKIPPED"
echo "Failed (first pass):$FAILED_FIRST"
echo "Retried OK:         $RETRIED_OK"
echo "Failed (final):     $FAILED_FINAL"
echo "Location:           $OUTPUT_DIR"

[[ "$FAILED_FINAL" -eq 0 ]]
