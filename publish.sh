#!/usr/bin/env bash
#
# Converts a video into fragmented MP4 (CMAF) segments with DASH (.mpd) and
# HLS (.m3u8) manifests, then uploads them to a Cloudflare R2 bucket.
#
# Usage: ./publish.sh [--name URL_SLUG] [--no-upload] [--force] PATH_TO_VIDEO
#
# Works with the bash 3.2 that ships with macOS.

set -euo pipefail

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

SEGMENT_SECONDS=4
X264_PRESET="${X264_PRESET:-medium}"   # slower = smaller files, faster = quicker encodes
AUDIO_BITRATE="128k"

# Encoding ladder: "short side in pixels:video bitrate in kbps".
# Renditions larger than the source are skipped, so nothing gets upscaled.
LADDER=(
  "1080:4500"
  "720:2500"
  "480:1000"
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

die() { echo "Error: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  cat <<EOF
Usage: ./publish.sh [options] PATH_TO_VIDEO

Options:
  --name URL_SLUG   Choose the URL slug yourself (defaults to the filename)
  --no-upload       Transcode only, output stays in out/<slug>/
  --force           Replace a video that already exists in the bucket
  -h, --help        Show this help
EOF
}

# Follows symlinks so the script finds its .env when run from a symlink on PATH.
resolve_path() {
  local p="$1" dir
  while [[ -L "$p" ]]; do
    dir="$(cd "$(dirname "$p")" && pwd)"
    p="$(readlink "$p")"
    [[ "$p" == /* ]] || p="$dir/$p"
  done
  echo "$p"
}

slugify() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

SCRIPT_DIR="$(cd "$(dirname "$(resolve_path "${BASH_SOURCE[0]}")")" && pwd)"

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

INPUT=""
NAME=""
UPLOAD=1
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)
      [[ $# -ge 2 ]] || die "--name needs a value"
      NAME="$2"; shift 2 ;;
    --name=*)
      NAME="${1#--name=}"; shift ;;
    --no-upload)
      UPLOAD=0; shift ;;
    --force)
      FORCE=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    -*)
      die "unknown option: $1 (see --help)" ;;
    *)
      [[ -z "$INPUT" ]] || die "only one video at a time, got '$INPUT' and '$1'"
      INPUT="$1"; shift ;;
  esac
done

[[ -n "$INPUT" ]] || { usage; exit 1; }
[[ -f "$INPUT" ]] || die "file not found: $INPUT"

if [[ -n "$NAME" ]]; then
  SLUG="$(slugify "$NAME")"
else
  filename="$(basename "$INPUT")"
  SLUG="$(slugify "${filename%.*}")"
fi
[[ -n "$SLUG" ]] || die "couldn't make a URL slug from that name, use --name"

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

command -v ffmpeg  >/dev/null || die "ffmpeg not found (brew install ffmpeg / apt install ffmpeg)"
command -v ffprobe >/dev/null || die "ffprobe not found (it comes with ffmpeg)"

if [[ $UPLOAD -eq 1 ]]; then
  command -v rclone >/dev/null || die "rclone not found (brew install rclone / apt install rclone)"

  ENV_FILE="$SCRIPT_DIR/.env"
  [[ -f "$ENV_FILE" ]] || die "missing $ENV_FILE, copy .env.example to .env and fill it in"
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a

  for var in R2_BUCKET PUBLIC_BASE_URL RCLONE_CONFIG_R2_ACCESS_KEY_ID RCLONE_CONFIG_R2_SECRET_ACCESS_KEY RCLONE_CONFIG_R2_ENDPOINT; do
    [[ -n "${!var:-}" ]] || die "$var is not set in .env"
  done

  REMOTE="r2:$R2_BUCKET/$SLUG"
  BASE_URL="${PUBLIC_BASE_URL%/}/$SLUG"

  # Check the slug is free before spending time transcoding.
  # rclone exits with 3 when the folder doesn't exist, which is what we want.
  info "Checking r2:$R2_BUCKET for '$SLUG'"
  EXISTS=0
  if listing="$(rclone lsf --max-depth 1 "$REMOTE/")"; then
    [[ -z "$listing" ]] || EXISTS=1
  else
    status=$?
    [[ $status -eq 3 ]] || die "couldn't list the bucket (rclone exit $status), check your .env"
  fi

  if [[ $EXISTS -eq 1 && $FORCE -eq 0 ]]; then
    die "'$SLUG' already exists in the bucket. Use --name to pick another slug, or --force to replace it"
  fi
fi

# ---------------------------------------------------------------------------
# Probe the source
# ---------------------------------------------------------------------------

dims="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$INPUT" | head -n 1)"
# Match the start only, rotated phone videos add extra fields after the size.
[[ "$dims" =~ ^([0-9]+)x([0-9]+) ]] || die "couldn't find a video stream in $INPUT"
src_w="${BASH_REMATCH[1]}"
src_h="${BASH_REMATCH[2]}"
src_short=$(( src_w < src_h ? src_w : src_h ))

HAS_AUDIO=0
if [[ -n "$(ffprobe -v error -select_streams a:0 -show_entries stream=index -of csv=p=0 "$INPUT")" ]]; then
  HAS_AUDIO=1
fi

# Pick renditions no bigger than the source.
SIZES=()
RATES=()
for rung in "${LADDER[@]}"; do
  size="${rung%%:*}"
  rate="${rung##*:}"
  if [[ $size -le $src_short ]]; then
    SIZES+=("$size")
    RATES+=("$rate")
  fi
done
# Source smaller than every rung: keep its own size with the lowest bitrate.
if [[ ${#SIZES[@]} -eq 0 ]]; then
  SIZES=($(( src_short / 2 * 2 )))
  RATES=("${LADDER[${#LADDER[@]}-1]##*:}")
fi

# ---------------------------------------------------------------------------
# Transcode
# ---------------------------------------------------------------------------

OUT_DIR="$SCRIPT_DIR/out/$SLUG"
TMP_DIR="$SCRIPT_DIR/out/.$SLUG.partial"
rm -rf "$TMP_DIR"
mkdir -p "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

count=${#SIZES[@]}
# Give the source a pixel aspect ratio when it has none, so scale can keep the
# display aspect identical across renditions. Rounding the width to an even
# number changes the pixel ratio slightly (1596x1254 -> 1374x1080), and the DASH
# muxer refuses an adaptation set whose renditions disagree on aspect ratio.
filter="[0:v]setsar='if(gt(sar,0),sar,1)',split=$count"
for (( i = 0; i < count; i++ )); do filter+="[s$i]"; done
for (( i = 0; i < count; i++ )); do
  s="${SIZES[$i]}"
  # Scale the short side, so portrait phone videos are handled correctly.
  filter+=";[s$i]scale=w='if(gte(iw,ih),-2,$s)':h='if(gte(iw,ih),$s,-2)',format=yuv420p[v$i]"
done

args=(-hide_banner -loglevel error -stats -y -i "$INPUT" -filter_complex "$filter")

for (( i = 0; i < count; i++ )); do
  args+=(-map "[v$i]")
done
if [[ $HAS_AUDIO -eq 1 ]]; then
  args+=(-map 0:a:0 -c:a aac -b:a "$AUDIO_BITRATE" -ac 2)
fi

args+=(-c:v libx264 -preset "$X264_PRESET" -profile:v high -sc_threshold 0
       -force_key_frames "expr:gte(t,n_forced*$SEGMENT_SECONDS)")
for (( i = 0; i < count; i++ )); do
  r="${RATES[$i]}"
  args+=(-b:v:$i "${r}k" -maxrate:v:$i "$(( r * 11 / 10 ))k" -bufsize:v:$i "$(( r * 2 ))k")
done

if [[ $HAS_AUDIO -eq 1 ]]; then
  adaptation_sets="id=0,streams=v id=1,streams=a"
else
  adaptation_sets="id=0,streams=v"
fi

# -map_metadata -1 strips metadata such as GPS location from phone videos.
args+=(-map_metadata -1
       -f dash
       -seg_duration "$SEGMENT_SECONDS"
       -use_template 1 -use_timeline 1
       -adaptation_sets "$adaptation_sets"
       -init_seg_name 'init-$RepresentationID$.m4s'
       -media_seg_name 'chunk-$RepresentationID$-$Number%05d$.m4s'
       -hls_playlist 1 -hls_master_name master.m3u8
       "$TMP_DIR/manifest.mpd")

renditions=""
for s in "${SIZES[@]}"; do renditions+="${s}p "; done
info "Transcoding $(basename "$INPUT") (${src_w}x${src_h}) to ${renditions}"
ffmpeg "${args[@]}"

rm -rf "$OUT_DIR"
mv "$TMP_DIR" "$OUT_DIR"
trap - EXIT
info "Output written to out/$SLUG/ ($(du -sh "$OUT_DIR" | cut -f1))"

if [[ $UPLOAD -eq 0 ]]; then
  exit 0
fi

# ---------------------------------------------------------------------------
# Upload
# ---------------------------------------------------------------------------

if [[ $EXISTS -eq 1 ]]; then
  info "Removing the old version of '$SLUG'"
  rclone purge "$REMOTE"
fi

# Segments first and manifests last, so a manifest never points at missing files.
info "Uploading segments"
rclone copy "$OUT_DIR" "$REMOTE" --transfers 16 \
  --exclude "*.mpd" --exclude "*.m3u8" \
  --header-upload "Content-Type: video/mp4" \
  --header-upload "Cache-Control: public, max-age=86400"

info "Uploading manifests"
rclone copy "$OUT_DIR" "$REMOTE" --include "*.m3u8" \
  --header-upload "Content-Type: application/vnd.apple.mpegurl" \
  --header-upload "Cache-Control: public, max-age=300"
rclone copy "$OUT_DIR" "$REMOTE" --include "*.mpd" \
  --header-upload "Content-Type: application/dash+xml" \
  --header-upload "Cache-Control: public, max-age=300"

cat <<EOF

Done! '$SLUG' is live:

  DASH: $BASE_URL/manifest.mpd
  HLS:  $BASE_URL/master.m3u8

Embed with Shaka Player:

<video id="$SLUG" controls width="100%"></video>
<script src="https://cdn.jsdelivr.net/npm/shaka-player/dist/shaka-player.compiled.js"></script>
<script>
  const player = new shaka.Player();
  player.attach(document.getElementById('$SLUG'))
    .then(() => player.load('$BASE_URL/manifest.mpd'));
</script>
EOF

if [[ $EXISTS -eq 1 ]]; then
  echo
  echo "Note: you replaced an existing video. If you serve through a custom domain, purge the Cloudflare cache for it."
fi