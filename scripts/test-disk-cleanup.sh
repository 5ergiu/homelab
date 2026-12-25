#!/bin/zsh

set -eu

SCRIPT_DIR=${0:A:h}
SOURCE_SCRIPT=${1:-"$SCRIPT_DIR/disk-cleanup.sh"}
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/mac-disk-cleanup-test.XXXXXX")
TEST_DIR=${TEST_DIR:A}
trap 'rm -rf -- "$TEST_DIR"' EXIT

export TEST_BIN="$TEST_DIR/bin"
export HOME="$TEST_DIR/home"
export TEST_ROOT="$TEST_DIR/host"
export HOMELAB_REPOSITORY="$TEST_ROOT"
mkdir -p "$TEST_BIN" "$HOME" "$TEST_ROOT/scripts"

cat >"$TEST_BIN/df" <<'MOCK'
#!/bin/zsh
print 'Filesystem 1024-blocks Used Available Capacity Mounted'
print 'fixture 10000000 0 9000000 0% /'
MOCK
cat >"$TEST_BIN/pgrep" <<'MOCK'
#!/bin/zsh
exit 1
MOCK
chmod +x "$TEST_BIN/"*

sed 's|^export PATH=.*|export PATH="$TEST_BIN:/usr/bin:/bin:/usr/sbin:/sbin"|' \
  "$SOURCE_SCRIPT" >"$TEST_ROOT/scripts/disk-cleanup.sh"
chmod +x "$TEST_ROOT/scripts/disk-cleanup.sh"
cat >"$TEST_ROOT/.env" <<'ENV'
DISK_CLEANUP_VOLUME="$HOME"
DISK_CLEANUP_TRIGGER_GB=2
DISK_CLEANUP_TARGET_GB=3
WALLPAPER_KEEP_NEWEST=1
WALLPAPER_MIN_AGE_HOURS=1
XCODE_CLEANUP=off
MOLE_CLEANUP=off
ENV

wallpapers="$HOME/Library/Application Support/com.apple.wallpaper"
videos="$wallpapers/aerials/videos"
mkdir -p "$videos" "$wallpapers/Store"
python3 - "$wallpapers/Store/Index.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as stream:
    plistlib.dump({"Provider": "com.apple.wallpaper.choice.aerials"}, stream)
PY
print -r -- old >"$videos/old.mov"
print -r -- newest >"$videos/newest.mov"
touch -t 202001010000 "$videos/old.mov" "$videos/newest.mov"

output="$TEST_DIR/output.log"
mkdir -p "$HOME/Library/Application Support/Homelab/recovery"
touch "$HOME/Library/Application Support/Homelab/recovery/pending"
zsh "$TEST_ROOT/scripts/disk-cleanup.sh" --scheduled >"$output"
grep -Fq 'Recovery pending; disk cleanup is paused.' "$output"
[[ ! -e "$HOME/Library/Application Support/Homelab/disk-cleanup.state" && -e "$videos/old.mov" ]]
rm "$HOME/Library/Application Support/Homelab/recovery/pending"
print 'PASS: scheduled cleanup pauses before touching files during recovery'

zsh "$TEST_ROOT/scripts/disk-cleanup.sh" --dry-run >"$output" 2>&1 || {
  cat "$output"
  print -u2 'FAIL: disk cleanup dry run returned an error'
  exit 1
}
grep -Fq "Would remove $videos/old.mov" "$output" || {
  cat "$output"
  print -u2 'FAIL: stale wallpaper was not selected for cleanup'
  exit 1
}
[[ -f "$videos/old.mov" && -f "$videos/newest.mov" ]] || {
  print -u2 'FAIL: dry run modified wallpaper data'
  exit 1
}
if grep -Eq 'docker (image|builder) prune' "$TEST_ROOT/scripts/disk-cleanup.sh"; then
  print -u2 'FAIL: host disk cleanup still prunes Docker resources'
  exit 1
fi

print 'PASS: dry run selects stale wallpaper without deleting it or touching Docker/media data'

eval "$(sed -n '/^prune_stale_files() {/,/^}/p' "$SOURCE_SCRIPT")"
cache="$TEST_DIR/cache/tool"
mkdir -p "$cache/stale/nested" "$cache/repo/refs/heads"
print -r -- old >"$cache/stale/nested/old.bin"
print -r -- fresh >"$cache/fresh.bin"
touch -t 202001010000 "$cache/stale/nested/old.bin"
dry_run=0
result=$(prune_stale_files "$cache" 30)
[[ "$result" == "1 4" && ! -e "$cache/stale" && -d "$cache/repo/refs/heads" && -f "$cache/fresh.bin" ]] || {
  print -u2 "FAIL: cache prune removed the wrong paths ($result)"
  exit 1
}

print 'PASS: cache prune keeps pre-existing empty directories'

# A recovered checkout has tracked defaults and no private override file.
mv "$TEST_ROOT/.env" "$TEST_ROOT/scripts/defaults.env"
zsh "$TEST_ROOT/scripts/disk-cleanup.sh" --dry-run >"$output" 2>&1 || { cat "$output"; exit 1; }
print 'PASS: fresh checkout runs with public defaults alone'

# The normal Mac layout has one deliberate symlink above the worktrees.
external_code="$TEST_DIR/Projects/code"
primary="$TEST_DIR/source"
worktree="$external_code/copilot-worktrees/project/old session"
mkdir -p "$primary/apps/web" "${worktree:h}"
ln -s "$external_code" "$HOME/code"
print -r -- "HOMELAB_CODE_ROOT='$external_code'" >>"$TEST_ROOT/scripts/defaults.env"
git -C "$primary" init -q
print -l -- 'target/' 'node_modules/' 'dist/' >"$primary/.gitignore"
touch "$primary/Cargo.toml" "$primary/apps/web/package.json"
mkdir -p "$primary/target/release"
print keep >"$primary/target/release/published"
git -C "$primary" add .
git -C "$primary" add -f target/release/published
git -C "$primary" -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm fixture
git -C "$primary" worktree add -q --detach "$worktree" HEAD
mkdir -p "$worktree/target/debug" "$worktree/apps/web/node_modules" "$worktree/apps/web/dist"
print old >"$worktree/target/debug/output"
print old >"$worktree/apps/web/node_modules/dependency"
touch -t 202001010000 "$worktree/target/debug/output" "$worktree/apps/web/node_modules/dependency"
print recent >"$worktree/apps/web/dist/new"
print private >"$worktree/unpublished.txt"
cat >"$TEST_BIN/lsof" <<'MOCK'
#!/bin/zsh
[[ -n "${BUSY_BUILD:-}" && "${@[-1]}" == "$BUSY_BUILD" ]] || exit 1
print 'fixture holds file open'
MOCK
chmod +x "$TEST_BIN/lsof"

# Give the mock external build a measurable size and a separate device number.
cat >"$TEST_BIN/stat" <<'MOCK'
#!/bin/zsh
if [[ "$1 $2" == '-f %d' && "${@[-1]}" == "$TEST_DIR/Projects/"* ]]; then
  print 999999
else
  exec /usr/bin/stat "$@"
fi
MOCK
cat >"$TEST_BIN/du" <<'MOCK'
#!/bin/zsh
if [[ "$1" == '-sk' && "${@[-1]}" == "$TEST_DIR/Projects/"* ]]; then
  print -r -- "2097152 ${@[-1]}"
else
  exec /usr/bin/du "$@"
fi
MOCK
export TEST_DIR
chmod +x "$TEST_BIN/stat" "$TEST_BIN/du"
zsh "$TEST_ROOT/scripts/disk-cleanup.sh" --dry-run >"$output"
grep -Fq "Would remove inactive build output: $worktree/target/debug" "$output"
grep -Fq "Would remove inactive build output: $worktree/apps/web/node_modules" "$output"
grep -Fq 'projected internal free space about 8 GiB' "$output"
[[ -f "$worktree/target/debug/output" ]]
BUSY_BUILD="$worktree/apps/web/node_modules" zsh "$TEST_ROOT/scripts/disk-cleanup.sh" >"$output"
[[ ! -e "$worktree/target/debug" && -f "$worktree/target/release/published" &&
   -f "$worktree/apps/web/node_modules/dependency" && -f "$worktree/apps/web/dist/new" &&
   -f "$worktree/unpublished.txt" ]]
print 'PASS: scheduled cleanup follows Projects and protects tracked, open, recent and unpublished files'

cat >"$TEST_BIN/find" <<'MOCK'
#!/bin/zsh
if [[ -n "${DENY_SCAN_PATH:-}" && "$1" == "$DENY_SCAN_PATH" ]]; then
  print -u2 "find: $1: Operation not permitted"
  exit 1
fi
exec /usr/bin/find "$@"
MOCK
chmod +x "$TEST_BIN/find"
DENY_SCAN_PATH="$external_code/copilot-worktrees" zsh "$TEST_ROOT/scripts/disk-cleanup.sh" >"$output"
grep -Fq 'macOS denied removable-volume access' "$output"
grep -Fq 'Above the 2 GB trigger' "$output"
print 'PASS: an external-volume privacy denial is reported and internal cleanup finishes'

mv "$external_code" "$TEST_DIR/unexpected"
rm "$HOME/code"
ln -s "$TEST_DIR/unexpected" "$HOME/code"
zsh "$TEST_ROOT/scripts/disk-cleanup.sh" --copilot-builds >"$output"
grep -Fq 'Skipping unexpected code directory link' "$output"
[[ -f "$TEST_DIR/unexpected/copilot-worktrees/project/old session/apps/web/node_modules/dependency" ]]
print 'PASS: an unexpected code-directory link cannot redirect cleanup'

eval "$(sed -n '/^cache_entry_excluded() {/,/^}/p' "$SOURCE_SCRIPT")"
cache_exclude='com.apple.*'
cache_entry_excluded "$HOME/Library/Caches/ms-playwright"
cache_entry_excluded "$HOME/Library/Caches/ms-playwright-mcp"
print 'PASS: Playwright runtime files are preserved as complete installations'

state_dir="$HOME/Library/Application Support/Homelab"
prior_state=$(<"$state_dir/disk-cleanup.state")
zmodload zsh/system
zsystem flock -t 0 -f fixture_lock "$state_dir/disk-cleanup.flock"
if zsh "$TEST_ROOT/scripts/disk-cleanup.sh" >"$output" 2>&1; then
  print -u2 'FAIL: a second cleanup acquired the same lock'
  exit 1
fi
grep -Fq 'Another disk cleanup is already running' "$output"
[[ "$(<"$state_dir/disk-cleanup.state")" == "$prior_state" ]]
zsystem flock -u "$fixture_lock"
print 'PASS: concurrent cleanup cannot overwrite the running job state'
