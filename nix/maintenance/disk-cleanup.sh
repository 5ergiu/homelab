#!/bin/zsh

set -eu

export PATH="/etc/profiles/per-user/$USER/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

SCRIPT_DIR=${0:A:h}
ROOT_DIR=${HOMELAB_REPOSITORY:-$HOME/homelab}
ENV_FILE="$ROOT_DIR/.env"
STATE_DIR="$HOME/Library/Application Support/Homelab"
STATE_FILE="$STATE_DIR/disk-cleanup.state"
LOCK_FILE="$STATE_DIR/disk-cleanup.flock"

# macOS keeps every aerial wallpaper it has ever shown as a downloaded video.
# Each 4K asset is 300 MB to 1.3 GB, the set is re-downloaded whenever the
# wallpaper or a shuffle rotation changes, and nothing ever removes the old
# files — they reached 13 GB on this Mac and filled the internal disk. They are
# a pure cache: deleting one costs a re-download only if that wallpaper is
# selected. While the wallpaper store selects an aerial, keeping the newest file
# protects the one in use; once no aerial is selected, none is kept. Every run
# prunes the rest, whatever the free space.
#
# Each entry is a directory that holds only wallpaper video assets; the
# manifest, thumbnails, and preference files beside them are never touched.
wallpaper_cache_dirs=(
  "$HOME/Library/Application Support/com.apple.wallpaper/aerials/videos"
  "$HOME/Library/Application Support/com.apple.idleassetsd/Customer"
  "/Library/Application Support/com.apple.idleassetsd/Customer"
)

# Second stage, and only when the wallpaper cache could not bring the disk back
# above the trigger: the macOS cache directory. Only files untouched for
# CACHE_CLEANUP_MIN_AGE_DAYS are removed, so a cache in daily use keeps
# everything hot and only cold leftovers disappear. ~/.cache is deliberately
# not cleaned: tools such as Nix keep Git repositories and databases there that
# break when files are pruned underneath them.
cache_dirs=(
  "$HOME/Library/Caches"
)

failure=false
lock_acquired=false
cleanup_succeeded=false
# Numeric, not a boolean string: `(( dry_run ))` would otherwise treat the
# value as a parameter name to expand and abort on `true: parameter not set`.
dry_run=0
copilot_only=0
scheduled=0

for argument in "$@"; do
  case "$argument" in
    --dry-run) dry_run=1 ;;
    --copilot-builds) copilot_only=1 ;;
    --scheduled) scheduled=1 ;;
    *) print -u2 "Usage: ${0:t} [--dry-run] [--copilot-builds] [--scheduled]"; exit 2 ;;
  esac
done

if (( scheduled )) && [[ -e "$STATE_DIR/recovery/pending" ]]; then
  print "Recovery pending; disk cleanup is paused."
  exit 0
fi

log() {
  print "$(date -u +%Y-%m-%dT%H:%M:%SZ) $1"
}

notify() {
  local title=$1
  local priority=$2
  local message=$3
  python3 -B "$SCRIPT_DIR/discord-notify.py" \
    --title "$title" \
    --severity "$priority" \
    --message "$message" >/dev/null 2>&1 ||
    log "Failed to publish Discord alert."
}

write_state() {
  local temporary="$STATE_FILE.$$"
  print -r -- "$1|$(date +%s)" >"$temporary"
  mv "$temporary" "$STATE_FILE"
}

# Free space in KiB on a volume, or an empty string when it cannot be read.
free_kb_on() {
  df -Pk "$1" 2>/dev/null | awk 'NR == 2 {print $4}' || true
}

human_bytes() {
  awk -v bytes="$1" 'BEGIN {
    if (bytes >= 1073741824) printf "%.2f GB", bytes / 1073741824
    else if (bytes >= 1048576) printf "%.0f MB", bytes / 1048576
    else if (bytes >= 1024) printf "%.0f KB", bytes / 1024
    else printf "%d B", bytes
  }'
}

# "90.6MB" as printed by mole → bytes. Anything unrecognised is 0, so a
# summary line that changes shape can never inflate the reported total.
size_to_bytes() {
  local value=${1// /}
  [[ -n "$value" ]] || { print 0; return 0 }
  awk -v v="$value" 'BEGIN {
    unit = substr(v, length(v) - 1)
    n = substr(v, 1, length(v) - 2) + 0
    if (unit == "KB") printf "%d", n * 1024
    else if (unit == "MB") printf "%d", n * 1048576
    else if (unit == "GB") printf "%d", n * 1073741824
    else if (unit == "TB") printf "%d", n * 1099511627776
    else printf "%d", n
  }'
}

# Runs "$@" with stdin closed and kills it once it outlives the watchdog.
# Mole asks no questions without a terminal, but a sudo prompt on a machine that
# still requires a password would hang this job forever; 124 means "killed".
run_bounded() {
  local timeout_seconds=$1
  local output_file=$2
  shift 2
  local rc=0

  rm -f "$output_file"
  "$@" < /dev/null > "$output_file" 2>&1 &
  local command_pid=$!
  local deadline=$(( SECONDS + timeout_seconds ))
  while kill -0 $command_pid 2>/dev/null; do
    if (( SECONDS >= deadline )); then
      kill -9 $command_pid 2>/dev/null
      wait $command_pid 2>/dev/null
      return 124
    fi
    sleep 1
  done
  wait $command_pid || rc=$?
  return $rc
}

# Removes files under $1 that have not been modified for $2 days, then removes
# only the directories that this run emptied. Prints "<files> <bytes>" for the
# caller to total. Directories that were already empty are left alone: tools
# such as Git require empty layout directories (`refs/heads`), and removing them
# made Nix's tarball cache unreadable. $1 itself is never removed.
prune_stale_files() {
  local target=$1
  local age_days=$2
  local stale=()
  local file_bytes=0
  local removed_files=0
  local removed_bytes=0
  local dir
  local -A emptied=()

  stale=("${(@f)$(find "$target" -type f -mtime +$age_days -print 2>/dev/null || true)}")
  for file in "${stale[@]}"; do
    [[ -n "$file" && -f "$file" ]] || continue
    file_bytes=$(stat -f %z "$file" 2>/dev/null || true)
    [[ "$file_bytes" == <-> ]] || file_bytes=0
    if (( dry_run )); then
      removed_files=$(( removed_files + 1 ))
      removed_bytes=$(( removed_bytes + file_bytes ))
      continue
    fi
    rm -f -- "$file" 2>/dev/null || continue
    emptied[${file:h}]=1
    removed_files=$(( removed_files + 1 ))
    removed_bytes=$(( removed_bytes + file_bytes ))
  done

  for dir in ${(k)emptied}; do
    while [[ "$dir" == "$target"/* ]] && rmdir -- "$dir" 2>/dev/null; do
      dir=${dir:h}
    done
  done
  print -r -- "$removed_files $removed_bytes"
}

cache_entry_excluded() {
  local name=${1:t}
  local pattern
  # Playwright installs whole browser runtimes here. Pruning individual files breaks them.
  [[ "$name" == ms-playwright* ]] && return 0
  for pattern in ${=cache_exclude}; do
    [[ "$name" == ${~pattern} ]] && return 0
  done
  return 1
}

cleanup_below_target() {
  (( free_estimate_kb < target_kb ))
}

cleanup_measure_stage() {
  local before_kb=$1
  local after_kb
  after_kb=$(free_kb_on "$internal_volume")
  [[ "$after_kb" == <-> ]] || return 1
  if (( after_kb > before_kb )); then
    extra_bytes=$(( extra_bytes + (after_kb - before_kb) * 1024 ))
    extra_actions=$(( extra_actions + 1 ))
  fi
  free_estimate_kb=$after_kb
}

cleanup_tool_stage() {
  local label=$1
  shift
  local before_kb
  local report
  before_kb=$(free_kb_on "$internal_volume")
  [[ "$before_kb" == <-> ]] || return 1
  if report=$("$@" 2>&1); then
    log "$label: $(print -r -- "$report" | tail -3)"
    if (( ! dry_run )); then
      cleanup_measure_stage "$before_kb"
    fi
  else
    log "$label failed: $(print -r -- "$report" | tail -3)"
    return 1
  fi
}

cleanup_worktree_artifacts() {
  local age_days=${BUILD_CLEANUP_MIN_AGE_DAYS:-1}
  local target
  local recent
  local open_files
  local bytes
  local root
  local relative
  local tracked
  local ignore_status
  local code_root="$HOME/code"
  local configured_root=${HOMELAB_CODE_ROOT:-}
  local worktrees
  local worktree
  local worktree_paths
  local checkout
  local manifest_paths manifest package_dir output
  local roots=()
  local targets=()
  if [[ -L "$code_root" ]]; then
    if [[ "${code_root:A}" == "$configured_root" ]]; then
      code_root=$configured_root
    else
      log "Skipping unexpected code directory link: $code_root."
      code_root=""
    fi
  fi
  if (( copilot_only )); then
    age_days=0
  else
    (( age_days > 0 )) || return 0
  fi
  command -v lsof >/dev/null || { log "Skipping build cleanup: lsof unavailable."; return 0; }
  if pgrep -x 'cargo|rustc' >/dev/null; then
    log "Skipping build cleanup: a Rust build is running."
    return 0
  fi

  worktrees="$code_root/copilot-worktrees"
  if [[ -n "$code_root" && -d "$worktrees" ]]; then
    if [[ "$worktrees" != "${worktrees:A}" ]]; then
      log "Skipping symlinked Copilot worktrees root: $worktrees."
      return 0
    fi
    if worktree_paths=$(LC_ALL=C find "$worktrees" -mindepth 2 -maxdepth 2 -type d -print0 2>&1); then
      for worktree in "${(@0)worktree_paths}"; do
        [[ -n "$worktree" && "$worktree" == "${worktree:A}" &&
           -f "$worktree/.git" && ! -L "$worktree/.git" ]] || continue
        if ! checkout=$(git -C "$worktree" rev-parse --show-toplevel); then
          log "Cannot inspect Copilot worktree; leaving it untouched: $worktree."
          failure=true
          continue
        fi
        [[ "$checkout" == "$worktree" ]] || continue
        if [[ -f "$worktree/Cargo.toml" && ! -L "$worktree/Cargo.toml" ]]; then
          for output in "$worktree/target/debug" "$worktree/target/release"; do
            [[ -d "$output" ]] || continue
            roots+=("$worktree")
            targets+=("$output")
          done
        fi
        if ! manifest_paths=$(git -C "$worktree" ls-files -z -- ':(top)package.json' ':(glob)**/package.json'); then
          log "Could not list packages in $worktree."
          failure=true
          continue
        fi
        for manifest in "${(@0)manifest_paths}"; do
          [[ -n "$manifest" && -f "$worktree/$manifest" && ! -L "$worktree/$manifest" ]] || continue
          manifest="$worktree/$manifest"
          package_dir=${manifest:h}
          for output in "$package_dir/node_modules" "$package_dir/dist"; do
            [[ -d "$output" ]] || continue
            roots+=("$worktree")
            targets+=("$output")
          done
        done
      done
    elif [[ "$code_root" == "$configured_root" && "$worktree_paths" == *"Operation not permitted"* ]]; then
      log "Skipped external worktrees: macOS denied removable-volume access to the cleanup job. Continuing internal cleanup."
    else
      log "Could not enumerate Copilot worktrees: $worktrees."
      failure=true
    fi
  fi

  local index
  for (( index = 1; index <= ${#targets}; index++ )); do
    target=${targets[index]}
    root=${roots[index]}
    [[ -d "$target" && -e "$root/.git" ]] || continue
    [[ "$target" == "${target:A}" ]] || { log "Skipping symlinked build path: $target."; continue; }
    relative=${target#"$root/"}
    ignore_status=0
    git -C "$root" check-ignore --no-index -q -- "$relative" || ignore_status=$?
    if (( ignore_status == 1 )); then
      log "Keeping non-ignored build output: $target."
      continue
    elif (( ignore_status != 0 )); then
      log "Could not inspect ignore rules for build output: $target."
      failure=true
      continue
    fi
    if ! tracked=$(git -C "$root" ls-files -- "$relative/"); then
      log "Could not inspect tracked build output: $target."
      failure=true
      continue
    fi
    [[ -z "$tracked" ]] || { log "Keeping tracked build output: $target."; continue; }
    if ! recent=$(find "$target" \( -name .git -o \( -type f -mtime "-$age_days" \) \) -print -quit 2>&1); then
      log "Skipping unreadable build path: $target."
      continue
    fi
    if [[ -n "$recent" ]]; then
      if [[ "${recent:t}" == .git ]]; then
        log "Keeping nested Git checkout in build output: $target."
      else
        log "Keeping recent build output: $target."
      fi
      continue
    fi
    open_files=$(lsof +D "$target" 2>&1) || true
    [[ -z "$open_files" ]] || { log "Keeping open build output: $target."; continue; }
    open_files=$(lsof -a -d cwd +D "$root" 2>&1) || true
    [[ -z "$open_files" ]] || { log "Keeping build output for an active checkout: $target."; continue; }
    bytes=$(du -sk "$target" 2>/dev/null | awk '{printf "%.0f", $1 * 1024}')
    [[ "$bytes" == <-> ]] || { log "Skipping build output with unreadable size: $target."; continue; }
    if (( dry_run )); then
      log "Would remove inactive build output: $target ($(human_bytes "$bytes"))."
      if [[ "$(stat -f %d "$target")" == "$(stat -f %d "$internal_volume")" ]]; then
        free_estimate_kb=$(( free_estimate_kb + bytes / 1024 ))
      fi
    else
      rm -rf -- "$target" || return 1
      log "Removed inactive build output: $target ($(human_bytes "$bytes"))."
      free_estimate_kb=$(free_kb_on "$internal_volume")
      [[ "$free_estimate_kb" == <-> ]] || return 1
    fi
    extra_actions=$(( extra_actions + 1 ))
    extra_bytes=$(( extra_bytes + bytes ))
  done

}

cleanup_temp_builds() {
  local target
  local open_files
  local bytes
  local targets=()

  cleanup_below_target || return 0
  command -v lsof >/dev/null || { log "Skipping temporary build cleanup: lsof unavailable."; return 0; }
  if pgrep -f '(^|/)(xcodebuild|swift-frontend|swift-build|xctest|bun)( |$)' >/dev/null; then
    log "Skipping temporary build cleanup: an Xcode, Swift, test, or Bun build is running."
    return 0
  fi

  targets=("${(@f)$(find /private/tmp -mindepth 1 -maxdepth 1 -name bun \( -type d -o -type f \) -print 2>/dev/null || true)}")
  for target in "${targets[@]}"; do
    [[ -n "$target" ]] || continue
    [[ "$target" == /private/tmp/bun && "$target" == "${target:A}" && ! -L "$target" ]] || {
      log "Skipping unexpected temporary build path: $target."
      continue
    }

    if [[ -d "$target" ]]; then
      open_files=$(lsof +D "$target" 2>&1) || true
    else
      open_files=$(lsof "$target" 2>&1) || true
    fi
    [[ -z "$open_files" ]] || { log "Keeping in-use temporary build output: $target."; continue; }

    if [[ -d "$target" ]]; then
      bytes=$(du -sk "$target" 2>/dev/null | awk '{printf "%.0f", $1 * 1024}')
    else
      bytes=$(stat -f %z "$target" 2>/dev/null || true)
    fi
    [[ "$bytes" == <-> ]] || continue
    if (( dry_run )); then
      log "Would remove temporary build output: $target ($(human_bytes "$bytes"))."
      free_estimate_kb=$(( free_estimate_kb + bytes / 1024 ))
    else
      rm -rf -- "$target" || { log "Could not remove temporary build output: $target."; return 1; }
      log "Removed temporary build output: $target ($(human_bytes "$bytes"))."
      free_estimate_kb=$(free_kb_on "$internal_volume")
      [[ "$free_estimate_kb" == <-> ]] || return 1
    fi
    extra_actions=$(( extra_actions + 1 ))
    extra_bytes=$(( extra_bytes + bytes ))
    cleanup_below_target || break
  done
}

# Prints simulator inventory as tab-separated rows so zsh never parses JSON:
#   runtimes -> identifier, version, busy|idle, size bytes (deletable iOS only)
#   devices  -> udid, state, data path (default set)
#   testing  -> udid, state, data path (the set Xcode clones tests into)
simctl_rows() {
  python3 - "$1" <<'PY'
import json, subprocess, sys

def load(*args):
    out = subprocess.run(["xcrun", "simctl", *args], check=True, capture_output=True, text=True).stdout
    return json.loads(out)

mode = sys.argv[1]
if mode == "runtimes":
    busy = {runtime for runtime, devices in load("list", "devices", "-j")["devices"].items()
            if any(d.get("state") != "Shutdown" for d in devices)}
    for image in load("runtime", "list", "-j").values():
        if image.get("platformIdentifier") != "com.apple.platform.iphonesimulator" or not image.get("deletable"):
            continue
        state = "busy" if image.get("runtimeIdentifier") in busy else "idle"
        print("\t".join([image["identifier"], image.get("version", ""), state, str(image.get("sizeBytes", 0))]))
else:
    prefix = ["--set", "testing"] if mode == "testing" else []
    for devices in load(*prefix, "list", "devices", "-j")["devices"].values():
        for d in devices:
            print("\t".join([d["udid"], d.get("state", ""), d.get("dataPath", "")]))
PY
}

# Prints the SnapshotCache.cachedb folders of a booted simulator's poster store
# that are safe to delete: none of their files is open or changed in the last
# hour. PosterBoard rebuilds a missing cache on demand without restarting
# (verified 2026-11-06 on a booted iOS 27 simulator).
idle_poster_caches() {
  local poster=$1 cache
  local open_files
  open_files=$(lsof -Fn 2>/dev/null | grep -F "n$poster/" || true)
  find "$poster" -type d -name SnapshotCache.cachedb -prune -print 2>/dev/null | while IFS= read -r cache; do
    [[ "$open_files" == *"n$cache/"* ]] && continue
    [[ -n "$(find "$cache" -mmin -60 -print -quit 2>/dev/null)" ]] && continue
    print -r -- "$cache"
  done
}

# Prints in-use when the wallpaper store selects an aerial anywhere (any display,
# space, or the idle/screen-saver slot), unused when it is readable and selects
# none, and unknown otherwise, so an unreadable store keeps the newest video.
aerial_wallpaper_state() {
  local store="$HOME/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
  [[ -f "$store" ]] && command -v python3 >/dev/null || { print unknown; return 0; }
  python3 - "$store" <<'PY' 2>/dev/null || print unknown
import plistlib, sys

def aerial(value):
    if isinstance(value, dict):
        provider = value.get("Provider")
        if isinstance(provider, str) and "aerial" in provider.lower():
            return True
        return any(aerial(item) for item in value.values())
    if isinstance(value, list):
        return any(aerial(item) for item in value)
    if isinstance(value, bytes) and value.startswith(b"bplist"):
        try:
            return aerial(plistlib.loads(value))
        except Exception:
            return False
    return False

with open(sys.argv[1], "rb") as stream:
    print("in-use" if aerial(plistlib.load(stream)) else "unused")
PY
}

xcode_tests_running() {
  pgrep -f '(^|/)(xcodebuild|xctest)( |$)|-Runner\.app/' >/dev/null
}

# Xcode never removes what this stage targets, and none of it is needed to
# build or test: simulator runtimes older than XCODE_MIN_IOS_RUNTIME (iOS 27),
# simulators left without a runtime, parallel-testing clones in XCTestDevices
# that a finished or aborted run left behind, and the simulator lock-screen
# poster store, which grows without bound (15 GB on one simulator) and is copied
# into every clone. A shut-down simulator's store is reset and rebuilt at the
# next boot; a running one only loses its idle snapshot caches, which are rebuilt
# on demand. Everything is skipped while a build or test runs.
cleanup_xcode() {
  local floor=${XCODE_MIN_IOS_RUNTIME:-27}
  local clone_age_minutes=$(( ${XCODE_TEST_CLONE_MIN_AGE_HOURS:-2} * 60 ))
  local poster_max_kb=$(( ${XCODE_SIM_POSTER_MAX_MB:-1024} * 1024 ))
  local clones_dir="$HOME/Library/Developer/XCTestDevices"
  local before_kb after_kb rows row id version state size udid data_path poster kb recent
  local -a fields caches

  command -v xcrun >/dev/null && command -v python3 >/dev/null || { log "Skipping Xcode cleanup: xcrun or python3 unavailable."; return 0; }
  if xcode_tests_running; then
    log "Skipping Xcode cleanup: an Xcode build or test is running."
    return 0
  fi
  before_kb=$(free_kb_on "$internal_volume")

  if [[ "$floor" != <-> ]]; then
    log "Skipping simulator runtime cleanup: XCODE_MIN_IOS_RUNTIME must be a major version number."
  elif rows=$(simctl_rows runtimes); then
    for row in "${(@f)rows}"; do
      [[ -n "$row" ]] || continue
      fields=("${(@ps:\t:)row}")
      id=${fields[1]} version=${fields[2]} state=${fields[3]} size=${fields[4]}
      [[ "${version%%.*}" == <-> ]] && (( ${version%%.*} < floor )) || continue
      if [[ "$state" == busy ]]; then
        log "Keeping iOS $version simulator runtime: a simulator on it is running."
      elif (( dry_run )); then
        log "Would delete iOS $version simulator runtime (older than iOS $floor, $(human_bytes $size))."
        xcode_actions=$(( xcode_actions + 1 ))
        xcode_bytes=$(( xcode_bytes + size ))
      elif xcrun simctl runtime delete "$id" >/dev/null 2>&1; then
        log "Deleted iOS $version simulator runtime (older than iOS $floor, $(human_bytes $size))."
        xcode_actions=$(( xcode_actions + 1 ))
      else
        log "Could not delete iOS $version simulator runtime $id."
        failure=true
      fi
    done
  else
    log "Skipping simulator runtime cleanup: simctl runtime list failed."
  fi

  if (( dry_run )); then
    log "Would delete simulators whose runtime is no longer installed."
  else
    xcrun simctl delete unavailable >/dev/null 2>&1 || log "Could not delete unavailable simulators."
  fi

  if [[ -d "$clones_dir" ]] && rows=$(simctl_rows testing); then
    recent=$(find "$clones_dir" -mindepth 1 -maxdepth 1 -mmin "-$clone_age_minutes" -print -quit 2>/dev/null || true)
    if [[ "$rows" == *$'\tBooted\t'* || "$rows" == *$'\tBooting\t'* ]]; then
      log "Keeping Xcode test clones: one is booted."
    elif [[ -n "$recent" ]]; then
      log "Keeping Xcode test clones: used within ${XCODE_TEST_CLONE_MIN_AGE_HOURS:-2}h."
    elif [[ -n "$(find "$clones_dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
      kb=$(du -sk "$clones_dir" 2>/dev/null | awk '{print $1}')
      [[ "$kb" == <-> ]] || kb=0
      if (( dry_run )); then
        log "Would delete Xcode test clones in $clones_dir (up to $(human_bytes $(( kb * 1024 ))))."
        xcode_bytes=$(( xcode_bytes + kb * 1024 ))
      else
        xcrun simctl --set testing delete all >/dev/null 2>&1 || log "simctl could not delete every test clone."
        # A clone whose device.plist is gone is invisible to simctl.
        find "$clones_dir" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -exec rm -rf {} + 2>/dev/null || true
        log "Deleted Xcode test clones (up to $(human_bytes $(( kb * 1024 ))))."
      fi
      xcode_actions=$(( xcode_actions + 1 ))
    fi
  fi

  if rows=$(simctl_rows devices); then
    for row in "${(@f)rows}"; do
      [[ -n "$row" ]] || continue
      fields=("${(@ps:\t:)row}")
      udid=${fields[1]} state=${fields[2]} data_path=${fields[3]}
      [[ -n "$data_path" ]] || continue
      poster="$data_path/Library/Application Support/PRBPosterExtensionDataStore"
      [[ -d "$poster" && ! -L "$poster" ]] || continue
      kb=$(du -sk "$poster" 2>/dev/null | awk '{print $1}')
      [[ "$kb" == <-> ]] && (( kb > poster_max_kb )) || continue
      if [[ "$state" == Booted ]]; then
        caches=("${(@f)$(idle_poster_caches "$poster")}")
        caches=(${caches:#})
        (( ${#caches} )) || continue
        kb=$(du -sk "${caches[@]}" 2>/dev/null | awk '{s+=$1} END{print s+0}')
        if (( dry_run )); then
          log "Would trim ${#caches} snapshot caches from the poster store of running simulator $udid ($(human_bytes $(( kb * 1024 )))."
          xcode_bytes=$(( xcode_bytes + kb * 1024 ))
        else
          rm -rf -- "${caches[@]}" || { log "Could not trim the poster store of simulator $udid."; continue; }
          log "Trimmed ${#caches} snapshot caches from the poster store of running simulator $udid ($(human_bytes $(( kb * 1024 )))."
        fi
        xcode_actions=$(( xcode_actions + 1 ))
        continue
      fi
      [[ "$state" == Shutdown ]] || continue
      if (( dry_run )); then
        log "Would reset the poster store of simulator $udid ($(human_bytes $(( kb * 1024 )))."
        xcode_bytes=$(( xcode_bytes + kb * 1024 ))
      else
        # Re-check right before deleting: the simulator may have been booted since.
        [[ "$(xcrun simctl list devices 2>/dev/null | grep -F "($udid)")" == *"(Shutdown)"* ]] || continue
        rm -rf -- "$poster" || { log "Could not reset the poster store of simulator $udid."; continue; }
        log "Reset the poster store of simulator $udid ($(human_bytes $(( kb * 1024 )))."
      fi
      xcode_actions=$(( xcode_actions + 1 ))
    done
  fi

  if (( ! dry_run )) && [[ "$before_kb" == <-> ]]; then
    # Measured rather than summed: clones share blocks, so du overstates them.
    # Runtime deletion is asynchronous and may free its space after this point.
    after_kb=$(free_kb_on "$internal_volume")
    if [[ "$after_kb" == <-> ]] && (( after_kb > before_kb )); then
      xcode_bytes=$(( (after_kb - before_kb) * 1024 ))
    fi
  fi
  return 0
}

status_of() {
  local state_file=$1
  local state_line=""
  [[ -f "$state_file" ]] && state_line=$(<"$state_file")
  print -r -- "${state_line%%|*}"
}

cleanup() {
  local exit_code=$?
  trap - EXIT
  if (( exit_code != 0 && ! dry_run )) && [[ "$lock_acquired" == true && "$cleanup_succeeded" == false ]]; then
    write_state failure
  fi
  exit "$exit_code"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

set -a
[[ ! -f "$SCRIPT_DIR/defaults.env" ]] || source "$SCRIPT_DIR/defaults.env"
[[ ! -f "$ENV_FILE" ]] || source "$ENV_FILE"
set +a

internal_volume=${DISK_CLEANUP_VOLUME:-/System/Volumes/Data}
trigger_gb=${DISK_CLEANUP_TRIGGER_GB:-60}
target_gb=${DISK_CLEANUP_TARGET_GB:-70}
keep_newest=${WALLPAPER_KEEP_NEWEST:-1}
min_age_hours=${WALLPAPER_MIN_AGE_HOURS:-1}
# 0 disables the cache stage. The default is a month, which is long enough that
# nothing in active use is ever touched. Excluded entries are matched against
# the name of each top-level directory: macOS maintains its own caches and
# Tailscale keeps connection state.
cache_age_days=${CACHE_CLEANUP_MIN_AGE_DAYS:-30}
cache_exclude=${CACHE_CLEANUP_EXCLUDE:-"com.apple.* io.tailscale.ipn.macsys"}
# mole is the deep cleaner that complements the two stages above. See the stage
# comment for why its whitelist, not its defaults, is what bounds it.
mole_cleanup=${MOLE_CLEANUP:-on}
mole_timeout_seconds=${MOLE_CLEANUP_TIMEOUT_SECONDS:-900}
xcode_cleanup=${XCODE_CLEANUP:-on}

if (( trigger_gb > 0 )) && (( target_gb < trigger_gb )); then
  target_gb=$trigger_gb
fi

[[ -d "$internal_volume" ]] || { print -u2 "Missing internal volume: $internal_volume"; exit 1; }
command -v curl >/dev/null || { print -u2 "curl is not installed."; exit 1; }

mkdir -p "$STATE_DIR"
zmodload zsh/system
touch "$LOCK_FILE"
zsystem flock -t 0 -f lock_fd "$LOCK_FILE" || { print -u2 "Another disk cleanup is already running."; exit 1; }
lock_acquired=true

# Read the previous status before this run overwrites it, so a second day below
# the trigger does not repeat yesterday's notification. A dry run reports only;
# it must not publish a state that reads as a job in progress.
previous_status=$(status_of "$STATE_FILE")
(( dry_run )) || write_state running

if (( copilot_only )); then
  extra_actions=0
  extra_bytes=0
  free_estimate_kb=$(free_kb_on "$internal_volume")
  [[ "$free_estimate_kb" == <-> ]] || { log "Cannot read free space on $internal_volume."; exit 1; }
  cleanup_worktree_artifacts || failure=true
  [[ "$failure" == false ]] || { log "Copilot build cleanup failed; see the stage output above."; exit 1; }
  if (( dry_run )); then
    log "Would reclaim $(human_bytes "$extra_bytes") from $extra_actions inactive Copilot build cache(s); no checkouts removed."
  else
    (( extra_actions > 0 )) && write_state pruned || write_state ok
    log "Reclaimed $(human_bytes "$extra_bytes") from $extra_actions inactive Copilot build cache(s); no checkouts removed."
  fi
  cleanup_succeeded=true
  exit 0
fi

# Xcode waste is never worth keeping, so this stage runs whatever the free space.
xcode_actions=0
xcode_bytes=0
extra_actions=0
extra_bytes=0
[[ "$xcode_cleanup" == off ]] || cleanup_xcode
if (( xcode_actions > 0 )); then
  log "Xcode: $xcode_actions action(s), $( (( dry_run )) && print "about " )$(human_bytes $xcode_bytes)."
fi

free_before_kb=$(free_kb_on "$internal_volume")
[[ "$free_before_kb" == <-> ]] || { print -u2 "Cannot read free space on $internal_volume."; exit 1; }
free_before_gb=$(( free_before_kb / 1024 / 1024 ))
log "Internal disk free: ${free_before_gb} GB on $internal_volume."

# Collection of the candidate assets. Only wallpaper video directories are
# scanned, so the manifest, thumbnails, and wallpaper preferences stay.
candidates=()
for dir in "${wallpaper_cache_dirs[@]}"; do
  [[ -d "$dir" ]] || continue
  found=("${(@f)$(find "$dir" -type f -name '*.mov' -print 2>/dev/null || true)}")
  for file in "${found[@]}"; do
    [[ -n "$file" ]] || continue
    candidates+=("$file")
  done
done

entries=()
cache_bytes=0
for file in "${candidates[@]}"; do
  [[ -f "$file" ]] || continue
  mtime=$(stat -f %m "$file" 2>/dev/null || true)
  bytes=$(stat -f %z "$file" 2>/dev/null || true)
  [[ "$mtime" == <-> && "$bytes" == <-> ]] || continue
  entries+=("$(printf '%s\t%s\t%s' "$mtime" "$bytes" "$file")")
  cache_bytes=$(( cache_bytes + bytes ))
done

if (( ${#entries} == 0 )); then
  log "No wallpaper video cache to reclaim from."
fi

aerial_state=$(aerial_wallpaper_state)
if [[ "$aerial_state" == unused ]] && (( keep_newest > 0 && ${#entries} > 0 )); then
  log "No aerial wallpaper is selected; no wallpaper video is kept."
  keep_newest=0
fi

# Oldest first. The mtime field is a fixed-width epoch, so a lexical sort is
# also a chronological one, and paths with spaces survive the tab separator.
sorted=("${(@on)entries}")
kept_bytes=0
if (( keep_newest > 0 )); then
  first_kept=$(( ${#sorted} - keep_newest + 1 ))
  (( first_kept < 1 )) && first_kept=1
  for (( i = first_kept; i <= ${#sorted}; i++ )); do
    entry=${sorted[i]}
    IFS=$'\t' read -r _mtime bytes _file <<<"$entry"
    kept_bytes=$(( kept_bytes + bytes ))
  done
fi
log "Wallpaper cache: ${#entries} files, $(human_bytes $cache_bytes); keeping the newest $keep_newest ($(human_bytes $kept_bytes))."

now=$(date +%s)
min_age_seconds=$(( min_age_hours * 3600 ))
target_kb=$(( target_gb * 1024 * 1024 ))
free_estimate_kb=$free_before_kb
prunable=$(( ${#entries} - keep_newest ))
(( prunable < 0 )) && prunable=0
freed_files=0
freed_bytes=0
skipped_recent=0

# Old aerial videos are pruned on every run, whatever the free space: they are
# never reused once the wallpaper has moved on, and they pile up by the GB.
for (( i = 1; i <= prunable; i++ )); do
  entry=${sorted[i]}
  IFS=$'\t' read -r mtime bytes file <<<"$entry"

  if (( now - mtime < min_age_seconds )); then
    skipped_recent=$(( skipped_recent + 1 ))
    continue
  fi

  if (( dry_run )); then
    log "Would remove $file ($(human_bytes $bytes))."
  elif ! rm -f -- "$file"; then
    log "Could not remove $file."
    continue
  fi

  freed_files=$(( freed_files + 1 ))
  freed_bytes=$(( freed_bytes + bytes ))
  free_estimate_kb=$(( free_estimate_kb + bytes / 1024 ))
done

if (( skipped_recent > 0 )); then
  log "Left $skipped_recent file(s) alone: modified in the last ${min_age_hours}h."
fi

# Cold Copilot builds accumulate independently of disk pressure. The shared
# guards limit deletion to ignored, idle build output in registered worktrees.
cleanup_worktree_artifacts || failure=true

if (( ! dry_run && trigger_gb > 0 && free_before_gb >= trigger_gb )); then
  (( freed_files > 0 )) && log "Removed $freed_files old aerial wallpaper video(s), freeing $(human_bytes $freed_bytes)."
  [[ "$failure" == false ]] || { log "Copilot build cleanup failed; see the stage output above."; exit 1; }
  (( extra_actions == 0 )) || log "Reclaimed $(human_bytes "$extra_bytes") from $extra_actions inactive Copilot build cache(s)."
  log "Above the ${trigger_gb} GB trigger; leaving the caches alone."
  write_state ok
  cleanup_succeeded=true
  exit 0
fi

cache_files=0
cache_bytes=0
if (( cache_age_days > 0 )) && (( ! dry_run )) && (( free_estimate_kb >= target_kb )); then
  log "Wallpaper cache reached the ${target_gb} GB target; leaving the caches alone."
elif (( cache_age_days > 0 )); then
  for cache_dir in "${cache_dirs[@]}"; do
    [[ -d "$cache_dir" ]] || continue
    (( free_estimate_kb < target_kb )) || break
    cache_entries=("${(@f)$(find "$cache_dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null || true)}")
    for entry in "${cache_entries[@]}"; do
      [[ -n "$entry" && -d "$entry" ]] || continue
      (( free_estimate_kb < target_kb )) || break

      cache_entry_excluded "$entry" && continue

      result=$(prune_stale_files "$entry" "$cache_age_days")
      entry_files=${result%% *}
      entry_bytes=${result##* }
      (( entry_files > 0 )) || continue

      cache_files=$(( cache_files + entry_files ))
      cache_bytes=$(( cache_bytes + entry_bytes ))
      free_estimate_kb=$(( free_estimate_kb + entry_bytes / 1024 ))
      entry_label=$(human_bytes $entry_bytes)
      if (( dry_run )); then
        log "Would remove $entry_files cache file(s) ($entry_label) from $entry."
      else
        log "Removed $entry_files cache file(s) ($entry_label) from $entry."
      fi
    done
  done
fi

cleanup_temp_builds

# Final stage - mole (https://mole.fit). Its `clean` confirms on /dev/tty and,
# with no terminal to read, proceeds on its own default selections: verified
# 2026-09-18 by running it with no controlling terminal, which deleted files
# without ever asking. `~/.config/mole/whitelist` is therefore the only thing
# bounding this stage, which is why Home Manager merges `nix/mole-whitelist`
# rather than leaving this to interactive setup. It never gets
# sudo here, so system caches are skipped, and it keeps an audit trail in
# ~/Library/Logs/mole/operations.log.
mole_items=0
mole_bytes=0
if [[ "$mole_cleanup" == "on" ]] && (( free_estimate_kb < target_kb )) && command -v mole >/dev/null; then
  if (: </dev/tty) 2>/dev/null; then
    # Mole stops at "Enter your credentials" for its sudo system-cache pass
    # whenever it can open a terminal: an unexplained password prompt in a manual
    # run, and a hang in a scheduled one that happens to inherit a terminal.
    # Verified 2026-09-18. The test opens /dev/tty rather than checking it is
    # readable, because `[[ -r /dev/tty ]]` succeeds even with no controlling
    # terminal — the failure is at open time, not at the permission check.
    log "Skipping mole: a terminal is attached, and mole asks for sudo credentials on it. Run 'mole clean' yourself, or let the scheduled job run it without a terminal."
  else
    mole_output="${TMPDIR:-/tmp}/disk-cleanup-mole.$$"
  mole_rc=0
  if (( dry_run )); then
    run_bounded "$mole_timeout_seconds" "$mole_output" mole clean --dry-run || mole_rc=$?
  else
    run_bounded "$mole_timeout_seconds" "$mole_output" mole clean || mole_rc=$?
  fi

  if (( mole_rc == 124 )); then
    log "mole did not finish within ${mole_timeout_seconds}s and was killed."
  else
    # Mole colours its report; strip the escapes before reading the totals.
    mole_report=$(sed $'s/\033\\[[0-9;]*m//g' "$mole_output" 2>/dev/null | tr -d '\r' || true)
    if (( dry_run )); then
      mole_summary=$(print -r -- "$mole_report" | grep -a 'Potential space:' | tail -1)
      log "mole dry run: ${mole_summary:-no summary line}"
    else
      mole_summary=$(print -r -- "$mole_report" | grep -a 'Tracked cleanup:' | tail -1)
      mole_items=$(print -r -- "$mole_summary" | sed -n 's/.*Items cleaned: *\([0-9]*\).*/\1/p')
      [[ "$mole_items" == <-> ]] || mole_items=0
      mole_bytes=$(size_to_bytes "$(print -r -- "$mole_summary" | sed -n 's/.*Tracked cleanup: *\([0-9.]* *[KMGT]*B\).*/\1/p')")
      free_estimate_kb=$(( free_estimate_kb + mole_bytes / 1024 ))
      log "mole: ${mole_summary:-no summary line}"
    fi
    print -r -- "$mole_report" | grep -aE 'Nothing to clean|Refused|skipped' | head -3 | while IFS= read -r line; do log "mole: $line"; done
  fi
    rm -f "$mole_output"
  fi
fi

free_after_kb=$(free_kb_on "$internal_volume")
[[ "$free_after_kb" == <-> ]] || free_after_kb=$free_estimate_kb
# A dry run has not reclaimed anything, so report the projection instead of the
# unchanged measurement.
(( dry_run )) && free_after_kb=$free_estimate_kb
free_after_gb=$(( free_after_kb / 1024 / 1024 ))
reclaimed_bytes=$(( freed_bytes + cache_bytes + extra_bytes + mole_bytes + xcode_bytes ))
reclaimed_label=$(human_bytes $reclaimed_bytes)

removed_parts=()
(( xcode_actions > 0 )) && removed_parts+=("$xcode_actions Xcode cleanup action(s)")
(( freed_files > 0 )) && removed_parts+=("$freed_files aerial wallpaper video(s)")
(( cache_files > 0 )) && removed_parts+=("$cache_files stale cache file(s)")
(( extra_actions > 0 )) && removed_parts+=("$extra_actions development cleanup action(s)")
(( mole_items > 0 )) && removed_parts+=("$mole_items mole item(s)")
removed_summary="${(j:, :)removed_parts}"
removed_total=$(( freed_files + cache_files + extra_actions + mole_items + xcode_actions ))

if [[ "$failure" == true ]]; then
  log "One or more cleanup stages failed; see the stage output above."
  notify "Homelab disk cleanup failed" "urgent" \
    "One or more disk cleanup stages failed. Inspect the cleanup log before retrying."
  exit 1
fi

if (( dry_run )); then
  log "Dry run: estimated $reclaimed_label across $removed_total items/actions; projected internal free space about ${free_after_gb} GiB."
  cleanup_succeeded=true
  exit 0
fi

if (( removed_total > 0 )); then
  log "Removed $removed_summary, freeing $reclaimed_label; internal disk free: ${free_after_gb} GB."
fi

if (( trigger_gb > 0 )) && (( free_after_gb < trigger_gb )); then
  write_state critical
  log "Internal disk is still below the ${trigger_gb} GB trigger (${free_after_gb} GB free)."
  if [[ "$previous_status" != "critical" ]]; then
    notify "Mac mini internal disk still low" "urgent" \
      "Removed $reclaimed_label from the cleanup stages, but only ${free_after_gb} GB is free. Remaining data may be protected, recent, active, or not reclaimable."
  fi
  cleanup_succeeded=true
  exit 0
fi

if (( removed_total > 0 )); then
  write_state pruned
  notify "Mac mini disk cleanup" "default" \
    "Removed $removed_summary, freeing $reclaimed_label. Internal disk free: ${free_after_gb} GB."
else
  write_state ok
  log "Nothing to reclaim; internal disk free: ${free_after_gb} GB."
fi

cleanup_succeeded=true
log "Disk cleanup completed."
