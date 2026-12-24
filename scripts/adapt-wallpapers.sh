#!/usr/bin/env bash
# Seamless borderless multi-monitor & aspect-ratio wallpaper adapter for Omarchy / Hyprland.
# Stormtrooper — defaults to #181A1C.
#
# Dynamically inspects all active outputs via `hyprctl monitors -j` (respecting
# resolution and rotation transform), leaves monitors matching the wallpaper's
# native aspect ratio untouched, and caches sharp, seamless edge-blended canvases in
# "$HOME/.cache/omarchy-bg-adapted/<theme>/<WxH>/" for mismatched aspect ratios
# (16:9, 21:9 5K2K, 32:9 ultrawide, portrait, etc.) with zero borders, zero lines,
# and zero cropping.
#
# Supports Omarchy 4.6+ per-monitor Background plugin (`per-monitor-backgrounds.json`
# + `omarchy-shell background reloadPerMonitorMap`), stock `omarchy-shell`, `swww`,
# `hyprpaper`, and `swaybg`.

set -euo pipefail

CACHE_ROOT="$HOME/.cache/omarchy-bg-adapted"
STATE_DIR="$HOME/.local/state/omarchy"
PER_MONITOR_MAP="$STATE_DIR/per-monitor-backgrounds.json"
LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/omarchy-adapt-wallpapers.lock"
BG_PRECACHE_LOCK_PREFIX="${XDG_RUNTIME_DIR:-/tmp}/omarchy-adapt-precache"
DEFAULT_BG_COLOR="#181A1C"
ASPECT_TOLERANCE="0.02"
ADAPT_MODE="seamless-edge-v2-lanczos"

VERBOSE=0
WATCH=0
ALL_PLATES=0
NO_BG_PRECACHE=0
IMAGE_ARG=""

usage() {
  cat <<'EOF'
Usage: adapt-wallpapers.sh [OPTIONS]

Options:
  --image <path>    Adapt a specific wallpaper image instead of the active background
  --all             Adapt all wallpapers in the active theme synchronously
  --no-precache     Skip background pre-caching of remaining wallpapers in the active theme
  --watch           Listen to Hyprland IPC monitor hotplug events (.socket2.sock)
  -v, --verbose     Print per-monitor adaptation details
  -h, --help        Show this help message
EOF
}

log() {
  if (( VERBOSE )); then
    printf '[adapt-wallpapers] %s\n' "$*"
  fi
}

warn() {
  printf '[adapt-wallpapers] %s\n' "$*" >&2
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    warn "Required dependency '$1' not found in PATH."
    return 1
  fi
}

is_video_path() {
  local lower="${1,,}"
  [[ "$lower" =~ \.(mp4|m4v|mov|webm|mkv|avi)$ ]]
}

is_image_path() {
  local lower="${1,,}"
  [[ "$lower" =~ \.(png|jpg|jpeg|webp|bmp)$ ]]
}

resolve_active_theme() {
  local name=""
  if [[ -f "$STATE_DIR/current/theme.name" ]]; then
    name="$(tr -d '\r\n' <"$STATE_DIR/current/theme.name")"
  fi
  printf '%s\n' "${name:-default}"
}

resolve_current_wallpaper() {
  local candidate=""
  if [[ -n "$IMAGE_ARG" ]]; then
    candidate="$(realpath -e -- "$IMAGE_ARG" 2>/dev/null || true)"
  else
    local link
    for link in \
      "$STATE_DIR/current/background" \
      "$HOME/.config/omarchy/current/background"; do
      if [[ -e "$link" ]]; then
        candidate="$(realpath -e -- "$link" 2>/dev/null || true)"
        [[ -n "$candidate" ]] && break
      fi
    done
  fi

  [[ -f "$candidate" ]] || return 1
  [[ "$candidate" == *"/background-transitions/"* ]] && return 1
  printf '%s\n' "$candidate"
}

sample_edge_color() {
  local src="$1"
  local sampled
  sampled="$(magick "$src" -format '%[pixel:p{2,2}]' info: 2>/dev/null || true)"
  if [[ -n "$sampled" ]]; then
    printf '%s\n' "$sampled"
  else
    printf '%s\n' "$DEFAULT_BG_COLOR"
  fi
}

adapt_image() {
  local theme_slug="$1"
  local src="$2"
  local target_w="$3"
  local target_h="$4"

  local mon_cache_dir="$CACHE_ROOT/$theme_slug/${target_w}x${target_h}"
  mkdir -p "$mon_cache_dir"

  local base cached_path sig_file expected_sig current_sig
  base="$(basename -- "$src")"
  cached_path="$mon_cache_dir/$base"
  sig_file="$mon_cache_dir/.${base}.sig"

  expected_sig="$(stat -Lc '%Y:%s' -- "$src" 2>/dev/null || echo '0:0')|${target_w}x${target_h}|${ADAPT_MODE}"
  current_sig="$(cat "$sig_file" 2>/dev/null || true)"

  if [[ -f "$cached_path" && "$current_sig" == "$expected_sig" ]]; then
    ADAPT_RESULT="$cached_path"
    ADAPT_GENERATED=0
    return 0
  fi

  local canvas_w canvas_h viewport tmp_path ext
  canvas_w=$(( target_w / 4 ))
  canvas_h=$(( target_h / 4 ))
  (( canvas_w < 1 )) && canvas_w=1
  (( canvas_h < 1 )) && canvas_h=1
  viewport="${canvas_w}x${canvas_h}-%[fx:floor((${canvas_w}-w)/2)]-%[fx:floor((${canvas_h}-h)/2)]"

  tmp_path="$mon_cache_dir/.tmp.$$.${base}"
  ext="${src##*.}"
  ext="${ext,,}"

  local -a quality_args=()
  if [[ "$ext" == "jpg" || "$ext" == "jpeg" ]]; then
    quality_args=(-sampling-factor 4:4:4 -quality 94)
  elif [[ "$ext" == "webp" ]]; then
    quality_args=(-quality 86)
  fi

  if ! magick "$src" \
    -filter Lanczos -resize "${target_w}x${target_h}" \
    -unsharp 0x0.6+0.5+0.02 \
    -write mpr:art \
    -scale "${canvas_w}x${canvas_h}" \
    -set option:distort:viewport "$viewport" \
    -virtual-pixel Edge -distort SRT 0 +repage \
    -blur 0x4 -resize "${target_w}x${target_h}!" \
    mpr:art -gravity center -composite \
    -strip "${quality_args[@]}" \
    "$tmp_path" 2>/dev/null; then
    local edge_color
    edge_color="$(sample_edge_color "$src")"
    if ! magick "$src" \
      -filter Lanczos -resize "${target_w}x${target_h}" \
      -unsharp 0x0.6+0.5+0.02 \
      -background "$edge_color" \
      -gravity center \
      -extent "${target_w}x${target_h}" \
      -strip "${quality_args[@]}" \
      "$tmp_path"; then
      rm -f "$tmp_path"
      return 1
    fi
  fi

  mv -f "$tmp_path" "$cached_path"
  printf '%s\n' "$expected_sig" >"$sig_file"
  ADAPT_RESULT="$cached_path"
  ADAPT_GENERATED=1
  return 0
}

restore_cinque_per_monitor_map() {
  local cinque_cache="$HOME/.cache/omarchy-cinque/wallpapers"
  [[ -d "$cinque_cache" ]] || return 1

  local monitors_json monitors_obj="{}" files_json="[]"
  monitors_json="$(hyprctl monitors -j 2>/dev/null || echo '[]')"

  local mon_name mon_w mon_h mon_transform eff_w eff_h res dir
  while IFS=$'\t' read -r mon_name mon_w mon_h mon_transform; do
    [[ -n "$mon_name" ]] || continue
    eff_w="$mon_w"; eff_h="$mon_h"
    (( mon_transform % 2 == 1 )) && { eff_w="$mon_h"; eff_h="$mon_w"; }
    res="${eff_w}x${eff_h}"
    if [[ -d "$cinque_cache/$res" ]]; then
      dir="$cinque_cache/$res"
    elif [[ -d "$cinque_cache/2560x1440" ]]; then
      dir="$cinque_cache/2560x1440"
    else
      continue
    fi
    monitors_obj="$(jq -cn --argjson obj "$monitors_obj" --arg k "$mon_name" --arg r "$res" --arg d "$dir" \
      '$obj + {($k): {resolution: $r, dir: $d}}')"
  done < <(jq -r '.[] | select(.disabled != true) | [.name, .width, .height, (.transform // 0)] | @tsv' <<<"$monitors_json")

  local first_dir
  first_dir="$(jq -r '.[] | .dir' <<<"$monitors_obj" | head -n 1)"
  if [[ -n "$first_dir" && -d "$first_dir" ]]; then
    files_json="$(find "$first_dir" -maxdepth 1 -type f ! -name '.*' -printf '%f\n' | sort | jq -R . | jq -s .)"
  fi

  mkdir -p "$STATE_DIR"
  local tmp_map="$STATE_DIR/.per-monitor-backgrounds.json.tmp.$$"
  jq -n --arg theme "cinque" --argjson monitors "$monitors_obj" --argjson files "$files_json" \
    '{theme: $theme, monitors: $monitors, files: $files}' >"$tmp_map"
  mv -f "$tmp_map" "$PER_MONITOR_MAP"

  if command -v omarchy-shell >/dev/null 2>&1; then
    omarchy-shell background reloadPerMonitorMap >/dev/null 2>&1 || true
  fi
  log "Restored Cinque native 5K2K per-monitor map."
  return 0
}

write_per_monitor_map() {
  local theme_slug="$1"
  local monitors_obj="$2"
  local files_json="$3"

  mkdir -p "$STATE_DIR"
  local tmp_map="$STATE_DIR/.per-monitor-backgrounds.json.tmp.$$"
  jq -n \
    --arg theme "$theme_slug" \
    --argjson monitors "$monitors_obj" \
    --argjson files "$files_json" \
    '{theme: $theme, monitors: $monitors, files: $files}' >"$tmp_map"
  mv -f "$tmp_map" "$PER_MONITOR_MAP"

  if command -v omarchy-shell >/dev/null 2>&1; then
    omarchy-shell background reloadPerMonitorMap >/dev/null 2>&1 || true
  fi
}

apply_legacy_backends() {
  local src="$1"
  local generated_any="$2"
  shift 2

  local -a pairs=("$@")
  local -a swaybg_args=()
  local overrides_json="{}"

  local i out img
  for (( i = 0; i < ${#pairs[@]}; i += 2 )); do
    out="${pairs[$i]}"
    img="${pairs[$((i + 1))]}"
    swaybg_args+=(-o "$out" -i "$img" -m fill)
    if [[ "$img" != "$src" ]]; then
      overrides_json="$(jq -cn --argjson obj "$overrides_json" --arg k "$out" --arg v "$img" '$obj + {($k): $v}')"
    fi
  done

  if command -v swww >/dev/null 2>&1 && pgrep -x swww-daemon >/dev/null 2>&1; then
    for (( i = 0; i < ${#pairs[@]}; i += 2 )); do
      swww img -o "${pairs[$i]}" "${pairs[$((i + 1))]}" >/dev/null 2>&1 || true
    done
    return 0
  fi

  if command -v hyprpaper >/dev/null 2>&1 && pgrep -x hyprpaper >/dev/null 2>&1; then
    for (( i = 0; i < ${#pairs[@]}; i += 2 )); do
      hyprctl hyprpaper preload "${pairs[$((i + 1))]}" >/dev/null 2>&1 || true
      hyprctl hyprpaper wallpaper "${pairs[$i]},${pairs[$((i + 1))]}" >/dev/null 2>&1 || true
    done
    return 0
  fi

  if command -v swaybg >/dev/null 2>&1 && { pgrep -x swaybg >/dev/null 2>&1 || ! pgrep -f 'quickshell.*/omarchy/shell' >/dev/null 2>&1; }; then
    pkill -x swaybg >/dev/null 2>&1 || true
    nohup swaybg "${swaybg_args[@]}" >/dev/null 2>&1 &
  fi
}

collect_ready_files_json() {
  local theme_slug="$1"
  local monitors_obj="$2"
  local dirs=()
  while IFS= read -r d; do
    [[ -n "$d" && -d "$d" ]] && dirs+=("$d")
  done < <(jq -r '.[].dir' <<<"$monitors_obj" | sort -u)

  if (( ${#dirs[@]} == 0 )); then
    printf '[]\n'
    return
  fi

  # Files present in ALL adapted monitor directories for this theme
  local common
  common="$(find "${dirs[0]}" -maxdepth 1 \( -type f -o -type l \) ! -name '.*' -printf '%f\n' | sort)"
  local idx
  for (( idx = 1; idx < ${#dirs[@]}; idx++ )); do
    local other
    other="$(find "${dirs[$idx]}" -maxdepth 1 \( -type f -o -type l \) ! -name '.*' -printf '%f\n' | sort)"
    common="$(comm -12 <(printf '%s\n' "$common") <(printf '%s\n' "$other"))"
  done

  if [[ -z "$common" ]]; then
    printf '[]\n'
  else
    printf '%s\n' "$common" | sed '/^$/d' | jq -R . | jq -s .
  fi
}

adapt_theme_wallpapers() {
  local theme_slug="$1"
  local monitors_json="$2"
  local target_mode="$3"   # "active" or "all"
  local active_src="$4"

  local bg_dir="$STATE_DIR/current/theme/backgrounds"
  local -a sources=()
  if [[ "$target_mode" == "active" ]]; then
    sources=("$active_src")
  else
    [[ -d "$bg_dir" ]] || return 0
    while IFS= read -r f; do
      is_image_path "$f" && sources+=("$f")
    done < <(find "$bg_dir" -maxdepth 1 -type f ! -name '.*' | sort)
  fi

  (( ${#sources[@]} > 0 )) || return 0

  local monitors_obj="{}"
  local -a active_pairs=()
  local generated_any=0

  local src dims src_w src_h mon_name mon_w mon_h mon_transform eff_w eff_h aspect_matches res mon_dir
  for src in "${sources[@]}"; do
    dims="$(magick identify -ping -format '%w %h' -- "$src" 2>/dev/null || true)"
    read -r src_w src_h <<<"$dims"
    [[ -n "${src_w:-}" && -n "${src_h:-}" && "$src_w" -gt 0 && "$src_h" -gt 0 ]] || continue

    while IFS=$'\t' read -r mon_name mon_w mon_h mon_transform; do
      [[ -n "$mon_name" ]] || continue
      eff_w="$mon_w"; eff_h="$mon_h"
      (( mon_transform % 2 == 1 )) && { eff_w="$mon_h"; eff_h="$mon_w"; }
      (( eff_w > 0 && eff_h > 0 )) || continue
      res="${eff_w}x${eff_h}"
      mon_dir="$CACHE_ROOT/$theme_slug/$res"

      aspect_matches="$(awk -v sw="$src_w" -v sh="$src_h" -v mw="$eff_w" -v mh="$eff_h" -v tol="$ASPECT_TOLERANCE" \
        'BEGIN { d = (mw / mh) - (sw / sh); if (d < 0) d = -d; print (d <= tol) ? 1 : 0 }')"

      if (( aspect_matches )); then
        # Native aspect ratio and >= monitor resolution: symlink original zero-copy
        if (( src_w >= eff_w && src_h >= eff_h )); then
          mkdir -p "$mon_dir"
          ln -sfn "$src" "$mon_dir/$(basename -- "$src")"
          monitors_obj="$(jq -cn --argjson obj "$monitors_obj" --arg k "$mon_name" --arg r "$res" --arg d "$mon_dir" \
            '$obj + {($k): {resolution: $r, dir: $d}}')"
          if [[ "$src" == "$active_src" ]]; then
            active_pairs+=("$mon_name" "$src")
          fi
          continue
        fi
      fi

      ADAPT_RESULT=""
      ADAPT_GENERATED=0
      if adapt_image "$theme_slug" "$src" "$eff_w" "$eff_h"; then
        (( ADAPT_GENERATED )) && generated_any=1
        monitors_obj="$(jq -cn --argjson obj "$monitors_obj" --arg k "$mon_name" --arg r "$res" --arg d "$mon_dir" \
          '$obj + {($k): {resolution: $r, dir: $d}}')"
        if [[ "$src" == "$active_src" ]]; then
          active_pairs+=("$mon_name" "$ADAPT_RESULT")
        fi
        log "$mon_name ($res): $( (( ADAPT_GENERATED )) && echo generated || echo cached ) -> $ADAPT_RESULT"
      elif [[ "$src" == "$active_src" ]]; then
        active_pairs+=("$mon_name" "$src")
      fi
    done < <(jq -r '.[] | select(.disabled != true) | [.name, .width, .height, (.transform // 0)] | @tsv' <<<"$monitors_json")
  done

  # Ensure theme hasn't changed mid-precache before updating per-monitor map
  local current_now
  current_now="$(resolve_active_theme)"
  if [[ "$current_now" == "$theme_slug" ]]; then
    local files_json
    files_json="$(collect_ready_files_json "$theme_slug" "$monitors_obj")"
    write_per_monitor_map "$theme_slug" "$monitors_obj" "$files_json"
    if [[ "$target_mode" == "active" && ${#active_pairs[@]} -gt 0 ]]; then
      apply_legacy_backends "$active_src" "$generated_any" "${active_pairs[@]}"
    fi
  fi
}

sync_once() {
  require_cmd hyprctl || return 1
  require_cmd jq || return 1
  require_cmd magick || return 1

  exec 9>"$LOCK_FILE"
  flock 9

  local theme_slug
  theme_slug="$(resolve_active_theme)"

  # Respect Cinque's dedicated 5K2K telemetry wallpaper pipeline
  if [[ "$theme_slug" == "cinque" ]] && restore_cinque_per_monitor_map; then
    return 0
  fi

  local src
  if ! src="$(resolve_current_wallpaper)"; then
    log "No active still wallpaper found; skipping."
    return 0
  fi

  if is_video_path "$src"; then
    log "Active background is a video ($(basename -- "$src")); skipping adaptation."
    return 0
  fi

  local monitors_json
  monitors_json="$(hyprctl monitors -j 2>/dev/null || echo '[]')"

  if (( ALL_PLATES )); then
    adapt_theme_wallpapers "$theme_slug" "$monitors_json" "all" "$src"
  else
    # 1. Immediately adapt the active wallpaper so both monitors snap crisp in <1s
    adapt_theme_wallpapers "$theme_slug" "$monitors_json" "active" "$src"

    # 2. Pre-cache remaining wallpapers in the background so bg-next cycling is instant
    if (( ! NO_BG_PRECACHE )) && [[ -z "$IMAGE_ARG" ]]; then
      local precache_lock="${BG_PRECACHE_LOCK_PREFIX}-${theme_slug}.lock"
      (
        exec 8>"$precache_lock"
        flock -n 8 || exit 0
        adapt_theme_wallpapers "$theme_slug" "$monitors_json" "all" "$src"
      ) >/dev/null 2>&1 &
      disown || true
    fi
  fi
}

find_hyprland_socket2() {
  local runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
    local sock="$runtime_dir/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock"
    [[ -S "$sock" ]] && { printf '%s\n' "$sock"; return 0; }
  fi
  local latest
  latest="$(find "$runtime_dir/hypr" -maxdepth 2 -name '.socket2.sock' -type s 2>/dev/null | head -n 1 || true)"
  [[ -S "${latest:-}" ]] && { printf '%s\n' "$latest"; return 0; }
  return 1
}

watch_hotplug() {
  sync_once || true
  while true; do
    local sock
    if ! sock="$(find_hyprland_socket2)"; then
      sleep 2
      continue
    fi
    if command -v socat >/dev/null 2>&1; then
      while IFS= read -r line; do
        case "$line" in
          monitoradded\>\>* | monitoraddedv2\>\>* | monitorremoved\>\>* | monitorremovedv2\>\>*)
            sleep 0.3
            sync_once || true
            ;;
        esac
      done < <(socat -U - "UNIX-CONNECT:$sock" 2>/dev/null || true)
    else
      sleep 5
    fi
    sleep 1
  done
}

while (( $# > 0 )); do
  case "$1" in
    --image)
      [[ $# -ge 2 ]] || { warn "--image requires a path"; exit 1; }
      IMAGE_ARG="$2"
      shift 2
      ;;
    --all)
      ALL_PLATES=1
      shift
      ;;
    --no-precache)
      NO_BG_PRECACHE=1
      shift
      ;;
    --watch)
      WATCH=1
      shift
      ;;
    -v | --verbose)
      VERBOSE=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      warn "Unknown option: $1"
      usage >&2
      exit 1
      ;;
  esac
done

if (( WATCH )); then
  watch_hotplug
else
  sync_once
fi
