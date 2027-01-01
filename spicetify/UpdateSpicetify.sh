#!/bin/bash
# UpdateSpicetify.sh — one command to keep spicetify healthy on macOS.
#
# Spotify updates itself silently: every update restores xpui.spa and deletes the
# patched xpui/ folder, taking the theme and every extension with it. Separately,
# spicetify and Marketplace ship new releases that nothing installs for you.
#
#   (no args)   upgrade spicetify + Marketplace if newer, repair the patch if
#               Spotify updated, otherwise do nothing. Spotify is only closed
#               when something actually has to change.
#   --check     offline, report only, silent when healthy (for .zshrc)
#   --force     reapply the patch even if nothing looks wrong (after config edits)
#   --offline   skip the GitHub checks, only repair the patch
#   -h|--help   this text
#
# Downloads use curl with hard timeouts and retries, so a slow GitHub can't hang
# the script the way `spicetify upgrade` does.

set -uo pipefail

SPICE_DIR="$HOME/.spicetify"
SPICETIFY="$SPICE_DIR/spicetify"
CFG_DIR="$HOME/.config/spicetify"
CONFIG="$CFG_DIR/config-xpui.ini"
MP_DIR="$CFG_DIR/CustomApps/marketplace"
APP="/Applications/Spotify.app"
XPUI="$APP/Contents/Resources/Apps/xpui"
PREFS="$HOME/Library/Application Support/Spotify/prefs"
export PATH="$PATH:$SPICE_DIR"

MODE="${1:-}"
case "$MODE" in
    ""|--check|--force|--offline) ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $MODE (try --help)" >&2; exit 2 ;;
esac

# ---------- helpers ----------------------------------------------------------

c_ok=$'\033[32m' c_warn=$'\033[33m' c_err=$'\033[31m' c_b=$'\033[1m' c_0=$'\033[0m'
step() { printf '%s==>%s %s\n' "$c_b" "$c_0" "$*"; }
ok()   { printf '%s ✓%s  %s\n' "$c_ok" "$c_0" "$*"; }
warn() { printf '%s !%s  %s\n' "$c_warn" "$c_0" "$*" >&2; }
die()  { printf '%s ✗%s  %s\n' "$c_err" "$c_0" "$*" >&2; exit 1; }

patched()     { [[ -d "$XPUI" ]]; }
spotify_ver() { defaults read "$APP/Contents/Info.plist" CFBundleVersion 2>/dev/null; }
# [Backup] version is e.g. 1.2.99.317.g9bd8c54d — compare the numeric part only.
backup_ver()  { awk '/^\[Backup\]/{f=1} f&&/^version/{print $3; exit}' "$CONFIG" 2>/dev/null | cut -d. -f1-4; }
# The build Spotify last ran, which can be older than the one installed.
launched_ver() { grep '^app.last-launched-version=' "$PREFS" 2>/dev/null | cut -d'"' -f2 | cut -d. -f1-4; }
spice_ver()   { "$SPICETIFY" -v 2>/dev/null | tr -d '[:space:]'; }
# newer A B → true when A > B (semver-ish)
newer()       { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]; }

gh_latest() {  # repo → tag without leading v, empty on any failure
    curl -fsSL --max-time 10 ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
        "https://api.github.com/repos/$1/releases/latest" 2>/dev/null |
        sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1
}

fetch() {  # url dest — resilient download with a visible progress bar
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 \
         --speed-limit 1024 --speed-time 30 --progress-bar -o "$2" "$1"
}

mp_installed_ver() {
    [[ -f "$MP_DIR/.version" ]] && { cat "$MP_DIR/.version"; return; }
    grep -oE '"[0-9]+\.[0-9]+\.[0-9]+",[A-Za-z_$]+="marketplace"' "$MP_DIR/index.js" 2>/dev/null |
        head -1 | cut -d'"' -f2
}

# ---------- state ------------------------------------------------------------

SV=$(spotify_ver)
BV=$(backup_ver)
outdated() { [[ -n "$BV" && -n "$SV" && "$BV" != "$SV" ]]; }

if [[ "$MODE" == "--check" ]]; then
    [[ -d "$APP" ]] || exit 0   # no Spotify, nothing to patch
    if ! patched; then
        printf '%sspicetify:%s patch is gone — Spotify updated. Run %sUpdateSpicetify.sh%s\n' "$c_warn" "$c_0" "$c_b" "$c_0" >&2
        exit 1
    elif outdated; then
        printf '%sspicetify:%s Spotify is %s, patch built for %s. Run %sUpdateSpicetify.sh%s\n' "$c_warn" "$c_0" "$SV" "$BV" "$c_b" "$c_0" >&2
        exit 1
    fi
    exit 0
fi

[[ -d "$APP" ]]       || die "Spotify not found at $APP"
[[ -x "$SPICETIFY" ]] || die "spicetify not found at $SPICETIFY (install: curl -fsSL https://raw.githubusercontent.com/spicetify/cli/main/install.sh | sh)"

CUR=$(spice_ver)
NEW_SPICE="" NEW_MP=""

if [[ "$MODE" != "--offline" ]]; then
    step "Checking for updates"
    # both lookups in parallel
    tmp_s=$(mktemp) tmp_m=$(mktemp)
    gh_latest spicetify/cli > "$tmp_s" &
    gh_latest spicetify/marketplace > "$tmp_m" &
    wait
    LATEST=$(<"$tmp_s") MP_LATEST=$(<"$tmp_m"); rm -f "$tmp_s" "$tmp_m"

    if [[ -z "$LATEST" ]]; then
        warn "couldn't reach GitHub for spicetify — skipping upgrade"
    elif newer "$LATEST" "$CUR"; then
        NEW_SPICE="$LATEST"; ok "spicetify $CUR → $LATEST available"
    else
        ok "spicetify $CUR is latest"
    fi

    if [[ -d "$MP_DIR" ]]; then
        MP_CUR=$(mp_installed_ver)
        if [[ -z "$MP_LATEST" ]]; then
            warn "couldn't reach GitHub for Marketplace — skipping"
        elif [[ -z "$MP_CUR" ]] || newer "$MP_LATEST" "$MP_CUR"; then
            NEW_MP="$MP_LATEST"; ok "Marketplace ${MP_CUR:-?} → $MP_LATEST available"
        else
            ok "Marketplace $MP_CUR is latest"
        fi
    fi
fi

# What the patch needs:
#   rebuild — Spotify changed build, the patch is missing, or spicetify itself
#             changed (a backup made by another spicetify version is refused)
#   apply   — only config / Marketplace changed, or --force
ACTION=""
if outdated || ! patched || [[ -n "$NEW_SPICE" ]]; then
    ACTION="rebuild"
elif [[ -n "$NEW_MP" || "$MODE" == "--force" ]]; then
    ACTION="apply"
fi

if [[ -z "$ACTION" ]]; then
    ok "Nothing to do — Spotify $SV, spicetify $CUR, patch intact. (--force to reapply)"
    exit 0
fi

# ---------- download first, while Spotify keeps playing ----------------------

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

if [[ -n "$NEW_SPICE" ]]; then
    arch=$(uname -m); [[ "$arch" == "x86_64" ]] && arch=amd64
    step "Downloading spicetify $NEW_SPICE ($arch)"
    url="https://github.com/spicetify/cli/releases/download/v$NEW_SPICE/spicetify-$NEW_SPICE-darwin-$arch.tar.gz"
    if fetch "$url" "$WORK/cli.tgz" && mkdir -p "$WORK/cli" && tar -xzf "$WORK/cli.tgz" -C "$WORK/cli" \
       && [[ "$("$WORK/cli/spicetify" -v 2>/dev/null | tr -d '[:space:]')" == "$NEW_SPICE" ]]; then
        ok "spicetify $NEW_SPICE downloaded and verified"
    else
        warn "spicetify download failed — continuing with $CUR"
        NEW_SPICE=""
        # the rebuild was only for the upgrade? then drop back to what's really needed
        if ! outdated && patched; then
            ACTION=""; [[ -n "$NEW_MP" || "$MODE" == "--force" ]] && ACTION="apply"
        fi
    fi
fi

if [[ -n "$NEW_MP" ]]; then
    step "Downloading Marketplace $NEW_MP"
    if fetch "https://github.com/spicetify/marketplace/releases/download/v$NEW_MP/marketplace.zip" "$WORK/mp.zip" \
       && unzip -qo "$WORK/mp.zip" -d "$WORK/mp" && [[ -f "$WORK/mp/marketplace-dist/index.js" ]]; then
        ok "Marketplace $NEW_MP downloaded"
    else
        warn "Marketplace download failed — keeping current"
        NEW_MP=""
        [[ "$ACTION" == "apply" && "$MODE" != "--force" ]] && ACTION=""
    fi
fi

if [[ -z "$ACTION" ]]; then
    ok "Nothing applied."; exit 0
fi

# ---------- only now is Spotify worth closing --------------------------------

was_running=false
if pgrep -x Spotify >/dev/null; then
    was_running=true
    step "Closing Spotify"
    osascript -e 'quit app "Spotify"' >/dev/null 2>&1 || true
    for _ in {1..20}; do pgrep -x Spotify >/dev/null || break; sleep 0.25; done
    pkill -x Spotify >/dev/null 2>&1 || true
fi

# spicetify stamps [Backup] with the build Spotify last ran. Patch a new build
# before it has been opened and the stamp is wrong: after the next launch
# spicetify refuses to back up, restore or apply.
SV=$(spotify_ver) LV=$(launched_ver)
[[ -z "$LV" || "$LV" == "$SV" ]] || die "Spotify $SV hasn't been opened yet — open it once, then run this again"

S() { "$SPICETIFY" -n "$@"; }   # never let spicetify relaunch Spotify itself

if [[ "$ACTION" == "rebuild" ]]; then
    # Back to stock with the binary that made the backup, then drop the backup.
    # After a Spotify update the app is already stock and the backup is stale,
    # so restoring would be wrong — just clear it.
    if patched && ! outdated; then
        step "Restoring Spotify to stock"
        S restore || die "spicetify restore failed"
    fi
    step "Clearing old backup (${BV:-none})"
    S clear < <(yes) >/dev/null 2>&1 || true
fi

if [[ -n "$NEW_SPICE" ]]; then
    step "Installing spicetify $NEW_SPICE"
    cp -Rf "$WORK/cli/." "$SPICE_DIR/" || die "couldn't write to $SPICE_DIR"
    chmod +x "$SPICETIFY"
    xattr -dr com.apple.quarantine "$SPICE_DIR" 2>/dev/null || true
    ok "spicetify $(spice_ver)"
fi

if [[ -n "$NEW_MP" ]]; then
    step "Installing Marketplace $NEW_MP"
    rm -rf "$MP_DIR" && mv "$WORK/mp/marketplace-dist" "$MP_DIR" && echo "$NEW_MP" > "$MP_DIR/.version" \
        || die "couldn't install Marketplace"
    rm -rf "$CFG_DIR/CustomApps/marketplace-tmp" "$CFG_DIR/CustomApps/marketplace-dist.zip"
    ok "Marketplace $NEW_MP"
fi

if [[ "$ACTION" == "rebuild" ]]; then
    step "Backing up Spotify $SV and applying patch"
    S backup apply < <(yes) || die "spicetify backup apply failed"
else
    step "Applying patch"
    S apply || die "spicetify apply failed"
fi

patched || die "xpui/ still missing after apply"
ok "Patch OK — Spotify $(spotify_ver), spicetify $(spice_ver), backup $(backup_ver)"

$was_running && open -a Spotify
exit 0
