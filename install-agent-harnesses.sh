#!/usr/bin/env bash
# =============================================================================
# install-agent-harnesses.sh
#
# Installs the six terminal coding-agent harnesses from the "Agent" panel:
#
#   claude    Claude Code   Anthropic      https://claude.com/product/claude-code
#   codex     Codex CLI     OpenAI         https://developers.openai.com/codex
#   opencode  OpenCode      Anomaly        https://opencode.ai
#   gemini    Gemini CLI    Google         https://geminicli.com
#   amp       Amp CLI       Sourcegraph    https://ampcode.com
#   pi        Pi            Earendil Works https://pi.dev
#
# DESIGNED FOR A HEADLESS LINUX BOX (no browser, no desktop session):
#
#   * Every upstream installer runs under `setsid -w` with stdin from
#     /dev/null and stdout to a log file. The child has no controlling
#     terminal, so the `[ -t 1 ]` / `/dev/tty` prompt paths inside the
#     installers take their non-interactive branch instead of hanging.
#   * Tailscale and SSH lockdown require sudo. Agent binaries land in $HOME only:
#     ~/.local/bin (claude, codex, amp, pi), ~/.opencode/bin (opencode),
#     npm's user prefix (gemini).
#   * PATH is exported for this process, and persisted only with --fix-path.
#   * Idempotent: already-working harnesses are skipped unless --upgrade.
#   * Prints the exact headless auth recipe per harness (device code, CLI
#     token, or env var) instead of pretending a browser login will work.
#
# Usage:
#   Public TCP 443 for Caddy only. SSH requires Tailscale and keys.
#   First install requires a terminal and sudo. Other inbound services will close.
#   Interactive root installs offer to create a regular user before setup.
#   --only and --skip select agents. --check checks agents only.
#   ./install-agent-harnesses.sh                 interactive on a TTY, else install missing
#   ./install-agent-harnesses.sh --interactive   select harnesses, tweaks and method
#   ./install-agent-harnesses.sh --no-input      never prompt; keep the vendor default
#   ./install-agent-harnesses.sh --backend mise  let mise own versions (non-interactive)
#   ./install-agent-harnesses.sh --upgrade       re-run upstream installers / mise @latest
#   ./install-agent-harnesses.sh --check         verify only, install nothing
#   ./install-agent-harnesses.sh --check --tailscale  also verify tailnet and SSH firewall
#   ./install-agent-harnesses.sh --only claude,pi
#   ./install-agent-harnesses.sh --skip gemini
#   ./install-agent-harnesses.sh --fix-path      persist PATH to profile (backed up)
#   ./install-agent-harnesses.sh --restore       undo the edits of the last run
#   ./install-agent-harnesses.sh --restore-list  show what --restore can undo
#   ./install-agent-harnesses.sh --verbose       print installer logs
#   ./install-agent-harnesses.sh --dry-run       show the plan only
#   ./install-agent-harnesses.sh --help
#
# Every user configuration file this script edits (~/.profile, ~/.zprofile, mise's config.toml) is
# copied to ~/.local/state/agent-harnesses/backups/<run>/ first and recorded in
# manifest.tsv, so --restore puts the previous content back.
#
# Exit codes: 0 all requested harnesses installed+verified, 1 otherwise, 2 usage.
#
# Repo: https://github.com/dazeb/agent-harness-installer   (MIT)
# Note: Gemini has no vendor script for Linux — it installs from npm and treats
#       Homebrew as a last resort. In a container where brew exists but its
#       registry is blocked, prefer:  --skip gemini  (then npm install manually).
# =============================================================================

set -uo pipefail

# ---------------------------------------------------------------------------
# Global configuration
# ---------------------------------------------------------------------------

TOOL_ORDER=(claude codex opencode gemini amp pi)

declare -A TOOL_LABEL=(
    [claude]="Claude Code (Anthropic)"
    [codex]="Codex CLI (OpenAI)"
    [opencode]="OpenCode (Anomaly)"
    [gemini]="Gemini CLI (Google)"
    [amp]="Amp CLI (Sourcegraph)"
    [pi]="Pi (Earendil Works)"
)

# Binary that must exist on PATH afterwards (amp/pi install into their own dir
# and get symlinked into a PATH dir by their installers).
declare -A TOOL_BIN=(
    [claude]=claude
    [codex]=codex
    [opencode]=opencode
    [gemini]=gemini
    [amp]=amp
    [pi]=pi
)

# Local credential files, used only as a "probably logged in" heuristic.
declare -A TOOL_CREDS=(
    [claude]="$HOME/.claude/.credentials.json"
    [codex]="$HOME/.codex/auth.json"
    [opencode]="$HOME/.local/share/opencode/auth.json"
    [gemini]="$HOME/.gemini/oauth_creds.json"
    [amp]="$HOME/.config/amp/settings.json"
    [pi]="$HOME/.pi/agent/auth.json"
)

# Env vars that make a harness usable without any login step at all.
declare -A TOOL_ENV=(
    [claude]="ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN"
    [codex]="OPENAI_API_KEY"
    [opencode]="ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY OPENCODE_API_KEY"
    [gemini]="GEMINI_API_KEY GOOGLE_APPLICATION_CREDENTIALS"
    [amp]="AMP_API_KEY"
    [pi]="ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY OPENROUTER_API_KEY"
)

# mise specs for --backend mise. Short names resolve through mise's registry
# (aqua where available, npm otherwise); amp is npm-only and its short name
# cannot list versions (`mise ls-remote amp` is empty), so it is spelled out.
declare -A MISE_SPEC=(
    [node]=node
    [claude]=claude                    # aqua:anthropics/claude-code
    [codex]=codex                      # aqua:openai/codex
    [opencode]=opencode                # aqua:anomalyco/opencode
    [gemini]=gemini                    # npm:@google/gemini-cli
    [amp]="npm:@ampcode/cli"           # same tarball as @sourcegraph/amp
    [pi]=pi                            # aqua:earendil-works/pi
)


declare -A STATUS=()   # ok | planned | failed | skipped
declare -A VERSION=()  # version string reported by --version
declare -A METHOD=()   # how it was installed
declare -A BACKED_UP=() # files already copied this run (one backup per file)

UPGRADE=0
CHECK_ONLY=0
DRY_RUN=0
FIX_PATH=0
BACKEND="vendor"   # vendor | mise
BACKEND_SET=0      # 1 when --backend was given explicitly
INTERACTIVE=0      # 1 when the picker should run
TAILSCALE=0
TS_WAIT="${AH_TAILSCALE_WAIT:-300}"   # seconds to wait for the browser login
NO_INPUT=0         # 1 when --no-input was given
RESTORE=0          # 1 for --restore
RESTORE_RUN=""     # optional run id for --restore=<run>
RESTORE_LIST=0
VERBOSE="${AH_VERBOSE:-}"
ONLY=""
SKIP=""

# Created lazily by ensure_log_dir with mktemp -d (mode 0700): a predictable name
# in a world-writable /tmp lets another user pre-create it and redirect our
# `>>` log appends through a symlink.
LOG_DIR=""
CHILD_PID=""           # detached installer currently running (for the signal trap)
CLEANUP_FILES=()       # temp installer scripts to remove on exit

# Reversibility bookkeeping: every edit is copied here first.
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/agent-harnesses"
BACKUP_DIR="$STATE_DIR/backups/$RUN_ID"
MANIFEST="$STATE_DIR/manifest.tsv"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

PICKER_SCREEN=0
C_REVERSE=""
if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ "${NO_COLOR:-}" = "" ]; then
    C_REVERSE=$'\033[7m'
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_BLUE=$'\033[36m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""
    C_GREEN=""; C_YELLOW=""; C_RED=""; C_BLUE=""
fi

section() {
    if [[ $1 =~ ^([1-5]/5)[[:space:]]+(.+)$ ]] && [ -n "$C_REVERSE" ]; then
        printf '\n  %s %s %s  %s%s%s\n' "$C_BLUE$C_REVERSE" "${BASH_REMATCH[1]}" "$C_RESET" "$C_BOLD" "${BASH_REMATCH[2]}" "$C_RESET"
    else
        printf '\n%s==> %s%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"
    fi
}
info()    { printf '    %s\n' "$*"; }
ok()      { printf '    %s[ok]%s   %s\n' "$C_GREEN" "$C_RESET" "$*"; }
skipmsg() { printf '    %s[skip]%s %s\n' "$C_DIM" "$C_RESET" "$*"; }
warn()    { printf '    %s[warn]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
failmsg() { printf '    %s[fail]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }

# How this script was started: a file on disk, or `bash -c "$(curl ...)"` /
# `curl ... | bash -s --`, where $0 is just "bash" and there is no file to re-read.
RAW_URL="https://raw.githubusercontent.com/dazeb/agent-harness-installer/main/install-agent-harnesses.sh"
if [ -f "$0" ]; then
    SELF_CMD=$0
else
    SELF_CMD="bash -c \"\$(curl -fsSL $RAW_URL)\" bash"
fi

usage() {
    # Print the "# Usage:" comment block itself, so the text cannot drift.
    local src=""
    if [ -f "$0" ]; then
        src=$(cat "$0")
    elif [ -n "${BASH_EXECUTION_STRING:-}" ]; then
        src=$BASH_EXECUTION_STRING
    else
        printf 'Usage: curl -fsSL %s | bash -s -- [options]\nOptions: see %s\n' \
            "$RAW_URL" "https://github.com/dazeb/agent-harness-installer#usage"
        return 0
    fi
    printf '%s\n' "$src" |
        awk '/^# Usage:/{f=1; next} f && /^#$/{exit} f{sub(/^# ?/, ""); print}'
}


# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------

have() { command -v "$1" >/dev/null 2>&1; }

ensure_log_dir() {
    if [ -z "$LOG_DIR" ] || [ ! -d "$LOG_DIR" ]; then
        LOG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agent-harnesses-$(date +%Y%m%d-%H%M%S).XXXXXX") ||
            { failmsg "could not create a log directory under ${TMPDIR:-/tmp}"; exit 1; }
    fi
}

# Signals: installers run in their own session (setsid), so the terminal's
# Ctrl-C never reaches them. Forward the stop to the child's process group,
# remove temp scripts, and exit like a normal interrupted command.
close_picker() {
    if [ "$PICKER_SCREEN" -eq 1 ]; then
        printf '\033[?25h\033[?1049l'
        PICKER_SCREEN=0
    fi
}

cleanup_files() {
    close_picker
    local f
    for f in "${CLEANUP_FILES[@]}"; do rm -f "$f"; done
    CLEANUP_FILES=()
}

on_signal() {  # on_signal SIGNAL-NUMBER
    trap '' INT TERM
    close_picker
    printf '\n' >&2
    warn "interrupted — stopping the running installer"
    if [ -n "$CHILD_PID" ]; then
        kill -TERM -- "-$CHILD_PID" 2>/dev/null || kill -TERM "$CHILD_PID" 2>/dev/null
        sleep 1
        kill -KILL -- "-$CHILD_PID" 2>/dev/null || kill -KILL "$CHILD_PID" 2>/dev/null
    fi
    cleanup_files
    exit $((128 + $1))
}

trap cleanup_files EXIT
trap 'on_signal 2' INT
trap 'on_signal 15' TERM

# ---------------------------------------------------------------------------
# Reversibility: backups + manifest (--restore)
# ---------------------------------------------------------------------------
# Files this script edits are copied before the edit and recorded in
# manifest.tsv. A restore is a change too, so it snapshots the current file
# first — an undone restore is itself undoable.

manifest_add() {  # KIND ORIGINAL BACKUP
    mkdir -p "$STATE_DIR" || return 1
    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$(date -Is)" "$RUN_ID" "$1" "$2" "$3" >>"$MANIFEST"
}

backup_file() {
    local f=$1 rel b
    # One backup per file per run: a second copy would capture the already
    # patched content and restore nothing useful.
    if [ -n "${BACKED_UP[$f]:-}" ]; then
        return 0
    fi
    # A file that does not exist yet is a change too: restore has to remove it.
    if [ ! -e "$f" ]; then
        manifest_add absent "$f" "" || return 1
        BACKED_UP[$f]=1
        info "noted: $f does not exist (restore will remove it)"
        return 0
    fi
    rel=${f#"$HOME"/}
    b="$BACKUP_DIR/$rel"
    if ! mkdir -p "$(dirname "$b")" || ! cp -p "$f" "$b"; then
        warn "could not back up $f — leaving it untouched"
        return 1
    fi
    manifest_add file "$f" "$b" || return 1
    BACKED_UP[$f]=1
    info "backup: $f -> $b"
}

# Record a symlink target before removing it, so --restore can recreate it.
backup_symlink() {
    local l=$1 t
    [ -L "$l" ] || return 0
    t=$(readlink "$l") || return 0
    manifest_add symlink "$l" "$t" || return 0
}

restore_list() {
    local run
    section "Restore points"
    if [ ! -s "$MANIFEST" ]; then
        info "nothing recorded yet (manifest: $MANIFEST)"
        return 0
    fi
    for run in $(awk -F'\t' '{print $2}' "$MANIFEST" | sort -ru | head -n 10); do
        printf '    %s\n' "$run"
        awk -F'\t' -v r="$run" '$2==r {printf "      %-8s %s\n", $3, $4}' "$MANIFEST"
    done
    info "newest: --restore      specific run: --restore=<run>"
}

restore_run() {  # restore_run [RUN_ID] — default: newest run in the manifest
    local wanted=${1:-} run kind orig bak n=0 snapshot
    if [ ! -s "$MANIFEST" ]; then
        failmsg "nothing to restore (no $MANIFEST)"
        return 1
    fi
    run=$wanted
    if [ -z "$run" ]; then
        run=$(awk -F'\t' 'END{print $2}' "$MANIFEST")
    fi
    section "Restore $run"

    # 1) snapshot what is on disk now, so this restore can be undone too
    while IFS=$'\t' read -r _ r kind orig bak; do
        [ "$r" = "$run" ] || continue
        # "absent" entries are files the run created; restore deletes them, so
        # whatever is there now (possibly edited since) must be saved first.
        [ "$kind" = "file" ] || [ "$kind" = "absent" ] || continue
        [ -f "$orig" ] || continue
        snapshot="$BACKUP_DIR/${orig#"$HOME"/}"
        mkdir -p "$(dirname "$snapshot")" && cp -p "$orig" "$snapshot" &&
            manifest_add file "$orig" "$snapshot"
    done < <(awk -F'\t' -v r="$run" '$2==r' "$MANIFEST")

    # 2) put the recorded content back
    while IFS=$'\t' read -r _ r kind orig bak; do
        [ "$r" = "$run" ] || continue
        case $kind in
            file)
                if mkdir -p "$(dirname "$orig")" && cp -p "$bak" "$orig" 2>/dev/null; then
                    ok "restored $orig"
                    n=$((n + 1))
                else
                    warn "could not restore $orig from $bak"
                fi
                ;;
            symlink)
                if ln -sfn "$bak" "$orig" 2>/dev/null; then
                    ok "recreated symlink $orig -> $bak"
                    n=$((n + 1))
                fi
                ;;
            absent)
                if rm -f "$orig" 2>/dev/null; then
                    ok "removed $orig (it did not exist before this run)"
                    n=$((n + 1))
                fi
                ;;
        esac
    done < <(awk -F'\t' -v r="$run" '$2==r' "$MANIFEST")

    if [ "$n" -eq 0 ]; then
        warn "run $run had nothing restorable (see --restore-list)"
        return 1
    fi
    ok "$n item(s) restored — back to the pre-run state"
    info "files were restored whole: edits made to them after the run are gone,"
    info "but their previous content is saved in $BACKUP_DIR (undo: --restore)"
    info "installed binaries are additive and stay in place; to remove them too:"
    info "  rm -rf ~/.local/bin/<tool> ~/.local/share/claude ~/.opencode/bin ..."
    info "  mise uninstall <tool>            (if mise owned the version)"
}

# Prune a stale symlink left behind by an older npm/git install. Left in place,
# these break `command -v` lookups and make installers pick a different bin dir.
prune_dangling() {
    local p=$1
    if [ -L "$p" ] && [ ! -e "$p" ]; then
        backup_symlink "$p"
        rm -f "$p" && info "removed stale symlink $p (undo: --restore)"
    fi
}

# has_creds TOOL -> yes | yes (env VAR) | no
# A file that exists but is empty or `{}` (pi writes that before first login)
# is not a credential.
has_creds() {
    local tool=$1 f=${TOOL_CREDS[$1]:-} v first2
    if [ -n "$f" ] && [ -s "$f" ]; then
        first2=$(head -c 2 "$f" 2>/dev/null)
        if [ "$first2" != "{}" ]; then printf 'yes'; return 0; fi
    fi
    for v in ${TOOL_ENV[$tool]:-}; do
        if [ -n "${!v:-}" ]; then printf 'yes (env %s)' "$v"; return 0; fi
    done
    printf 'no'
}


# version_ge A B  -> true when A >= B (sort -V semantics)
version_ge() {
    [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]
}

node_version() {
    have node || return 0
    node -v 2>/dev/null | sed 's/^v//'
}

# Display helpers: an empty string reads as a bug in the transcript, so say
# "missing" instead of printing nothing.
node_or_missing() {
    local v
    v=$(node_version)
    printf '%s' "${v:-missing}"
}

mise_or_missing() {
    local v=""
    if have mise; then
        v=$(mise --version 2>/dev/null | awk 'NR==1{print $1}')
    fi
    printf '%s' "${v:-missing}"
}

# download URL DEST — curl first, wget fallback, retries included.
download() {
    local url=$1 dest=$2
    if have curl; then
        curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
             --retry 3 --retry-delay 2 --connect-timeout 15 \
             --max-time 900 "$url" -o "$dest" && return 0
    fi
    if have wget; then
        wget -q --https-only --tries=3 --timeout=60 "$url" -O "$dest" && return 0
    fi
    return 1
}

node_ready() {
    local version
    version=$(node_version) && [[ $version =~ ^[0-9]+[.][0-9]+[.][0-9]+ ]] &&
        version_ge "$version" "$1" && npm --version >/dev/null 2>&1
}

# Stage the official Linux distribution beside its destination. Publish only
# after checking the checksum and running both binaries, never over another tree.
install_vendor_node() (
    local arch work file digest base=https://nodejs.org/dist/latest-v24.x
    case $(uname -m) in
        x86_64) arch=x64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) failmsg "Install Node.js 24 and npm manually for $(uname -m)."; return 1 ;;
    esac
    if [ -e "$NODE_HOME" ] || [ -L "$NODE_HOME" ]; then
        failmsg "Existing runtime at $NODE_HOME is unusable. Inspect it before reinstalling."
        return 1
    fi
    mkdir -p "${NODE_HOME%/*}" || return 1
    work=$(mktemp -d "${NODE_HOME%/*}/.node.XXXXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    download "$base/SHASUMS256.txt" "$work/checksums" || return 1
    read -r digest file < <(awk -v arch="$arch" '
        $2 ~ ("^node-v24[.][0-9]+[.][0-9]+-linux-" arch "[.]tar[.]gz$") {
            print $1, $2; exit
        }
    ' "$work/checksums") || return 1
    [[ $digest =~ ^[0-9a-f]{64}$ ]] || return 1
    info "Downloading $file from nodejs.org"
    download "$base/$file" "$work/node.tar.gz" || return 1
    printf '%s  %s\n' "$digest" "$work/node.tar.gz" | sha256sum --check --status || {
        failmsg "Node.js checksum verification failed."
        return 1
    }
    tar -xzf "$work/node.tar.gz" -C "$work" || return 1
    [ -x "$work/${file%.tar.gz}/bin/node" ] && [ -x "$work/${file%.tar.gz}/bin/npm" ] || return 1
    PATH="$work/${file%.tar.gz}/bin:$PATH"
    node_ready 24.0.0 || return 1
    mv -T "$work/${file%.tar.gz}" "$NODE_HOME"
)

prepare_node() {
    local minimum
    if is_selected pi; then
        minimum=22.19.0
    elif is_selected gemini; then
        minimum=20.0.0
    else
        return 0
    fi
    section "Node.js and npm"
    if node_ready "$minimum"; then
        ok "Using Node.js $(node_version) and npm $(npm --version)"
        return 0
    fi
    info "Selected agents need Node.js >= $minimum and npm."
    if ((DRY_RUN)); then
        info "Would install Node.js 24 LTS with npm ($BACKEND)."
        return 0
    fi
    info "Installing Node.js 24 LTS with npm for $(id -un) ($BACKEND)."
    if [ "$BACKEND" = mise ]; then
        install_via_mise node 24 || return 1
    else
        install_vendor_node || return 1
    fi
    refresh_path
    if ! node_ready "$minimum"; then
        if [ "$BACKEND" = mise ]; then
            failmsg "mise installed Node but it is not active. Check 'mise current node' and rerun from your home directory."
        fi
        return 1
    fi
    ok "Node.js $(node_version) and npm $(npm --version) are ready."
    if [ "$BACKEND" = vendor ]; then
        info "For the current shell: export PATH=\"$NODE_HOME/bin:\$PATH\""
    fi
}

# Pick the interpreter the upstream installer asks for (its shebang).
installer_interp() {
    local script=$1 first
    first=$(sed -n '1s/^#![[:space:]]*//p' "$script" 2>/dev/null)
    case "$first" in
        *bash*) printf 'bash' ;;
        *sh*)   printf 'sh' ;;
        *)      printf 'bash' ;;
    esac
}

# run_detached LOGFILE CMD... — run with no controlling terminal.
# This is the core of headless safety: without /dev/tty no prompt can block.
run_detached() {
    local log=$1 rc; shift
    # Backgrounded + `wait` so a trapped signal runs the handler at once instead
    # of after the installer finishes; setsid makes CHILD_PID the group leader.
    if have setsid; then
        setsid -w "$@" </dev/null >>"$log" 2>&1 &
    else
        "$@" </dev/null >>"$log" 2>&1 &
    fi
    CHILD_PID=$!
    wait "$CHILD_PID"
    rc=$?
    CHILD_PID=""
    return "$rc"
}

show_log_tail() {
    local log=$1
    [ -s "$log" ] || return 0
    tail -n 25 "$log" | sed 's/^/    | /' >&2
}

# run_upstream_installer NAME URL [ARGS...]
# Download first, then execute: avoids partial-pipe execution, lets us keep a
# log, and keeps the installer away from the controlling TTY.
run_upstream_installer() {
    local name=$1 url=$2; shift 2
    local script log interp rc
    ensure_log_dir
    log="$LOG_DIR/$name-install.log"
    script=$(mktemp "${TMPDIR:-/tmp}/${name}-install.XXXXXX.sh") || return 1
    CLEANUP_FILES+=("$script")

    info "download $url"
    download "$url" "$script"
    if [ ! -s "$script" ]; then
        failmsg "could not download $url"
        rm -f "$script"
        return 1
    fi

    interp=$(installer_interp "$script")
    info "run installer ($interp, no tty; log: $log)"
    run_detached "$log" "$interp" "$script" "$@"
    rc=$?
    rm -f "$script"

    if [ "$rc" -ne 0 ]; then
        failmsg "$name installer exited $rc"
        show_log_tail "$log"
    elif [ -n "$VERBOSE" ] && [ -s "$log" ]; then
        sed 's/^/    | /' "$log"
    fi
    return "$rc"
}

# npm_global_install PKG [ARGS...] — quiet, non-interactive global install.
npm_global_install() {
    local pkg=$1; shift
    local log slug rc
    ensure_log_dir
    slug=$(printf '%s' "$pkg" | tr '/@' '__')
    log="$LOG_DIR/npm-$slug.log"
    local prefix_args=() gp
    gp=$(npm prefix -g 2>/dev/null)
    if [ -n "$gp" ] && [ ! -w "$gp" ]; then
        # System Node (apt, /usr/local): the global prefix is root-owned. Install
        # into ~/.local instead of failing with EACCES; ~/.local/bin is on PATH.
        prefix_args=(--prefix "$HOME/.local")
        info "npm global prefix $gp is not writable; using $HOME/.local"
    fi
    info "npm install -g $pkg $*"
    run_detached "$log" npm install -g "$pkg" "$@" ${prefix_args[@]+"${prefix_args[@]}"} \
        --no-audit --no-fund --loglevel=error
    rc=$?
    if [ "$rc" -ne 0 ]; then
        failmsg "npm install -g $pkg failed (log: $log)"
        show_log_tail "$log"
    fi
    return "$rc"
}

# ---------------------------------------------------------------------------
# Per-harness installers.
#
# The vendor's own installer is always preferred (it places the binary in a
# predictable user dir and is the supported path); the npm package is the
# documented fallback.
# ---------------------------------------------------------------------------

install_claude() {
    # Native installer -> ~/.local/bin/claude, data in ~/.local/share/claude.
    if run_upstream_installer claude https://claude.ai/install.sh; then
        METHOD[claude]="native installer (~/.local/bin)"
        return 0
    fi
    if ! have npm; then
        failmsg "native installer failed and npm is not available"
        return 1
    fi
    warn "native installer failed, falling back to npm"
    npm_global_install @anthropic-ai/claude-code || return 1
    METHOD[claude]="npm (@anthropic-ai/claude-code)"
}

install_codex() {
    # Standalone installer -> ~/.local/bin/codex, releases in ~/.codex/packages.
    # CODEX_NON_INTERACTIVE is exported globally so it never asks "Start now?".
    if run_upstream_installer codex https://chatgpt.com/codex/install.sh; then
        METHOD[codex]="standalone installer (~/.codex/packages)"
        return 0
    fi
    if ! have npm; then
        failmsg "standalone installer failed and npm is not available"
        return 1
    fi
    warn "standalone installer failed, falling back to npm"
    npm_global_install @openai/codex || return 1
    METHOD[codex]="npm (@openai/codex)"
}

install_opencode() {
    # --no-modify-path: we manage PATH ourselves instead of letting the
    # installer append to ~/.zshrc / ~/.bashrc behind our back.
    # NOTE: this installs OpenCode 1 (`opencode`). OpenCode 2 ships as
    # `opencode2` and cannot take over the default command name.
    if run_upstream_installer opencode https://opencode.ai/install --no-modify-path; then
        METHOD[opencode]="native installer (~/.opencode/bin)"
        return 0
    fi
    if ! have npm; then
        failmsg "native installer failed and npm is not available"
        return 1
    fi
    warn "native installer failed, falling back to npm"
    npm_global_install opencode-ai || return 1
    METHOD[opencode]="npm (opencode-ai)"
}

install_gemini() {
    if npm_global_install @google/gemini-cli; then
        METHOD[gemini]="npm (@google/gemini-cli)"
        return 0
    fi
    if have brew; then
        warn "npm install failed, falling back to Homebrew"
        ensure_log_dir
        if run_detached "$LOG_DIR/gemini-brew.log" brew install gemini-cli; then
            METHOD[gemini]="homebrew (gemini-cli)"
            return 0
        fi
        show_log_tail "$LOG_DIR/gemini-brew.log"
    fi
    failmsg "could not install Gemini CLI (needs Node >= 20 with npm, or brew)"
    return 1
}

install_amp() {
    # Native installer -> ~/.amp/bin/amp, symlinked into ~/.local/bin.
    if run_upstream_installer amp https://ampcode.com/install.sh; then
        METHOD[amp]="native installer (~/.amp/bin)"
        return 0
    fi
    if ! have npm; then
        failmsg "native installer failed and npm is not available"
        return 1
    fi
    warn "native installer failed, falling back to npm"
    npm_global_install @sourcegraph/amp || return 1
    METHOD[amp]="npm (@sourcegraph/amp)"
}

install_pi() {
    # Managed installer -> ~/.pi/agent/install plus a symlink in a PATH dir.
    if run_upstream_installer pi https://pi.dev/install.sh; then
        METHOD[pi]="managed installer (~/.pi/agent)"
        return 0
    fi
    if ! have npm; then
        failmsg "managed installer failed and npm is not available"
        return 1
    fi
    warn "managed installer failed, falling back to npm"
    # --ignore-scripts is what Pi's own docs use for the npm path.
    npm_global_install @earendil-works/pi-coding-agent --ignore-scripts || return 1
    METHOD[pi]="npm (@earendil-works/pi-coding-agent)"
}

# ---------------------------------------------------------------------------
# mise backend (--backend mise) — opt-in
# ---------------------------------------------------------------------------
# When selected, mise owns the version (in ~/.config/mise/config.toml), fetches
# verified artifacts (aqua = signed GitHub releases) and gives one upgrade path
# (`mise upgrade`). It is NOT the default: a bare headless box may have no mise,
# and the vendor installers are the officially supported path per harness.

mise_which() {
    # Resolved binary path. stderr is dropped: mise prints update notices there
    # and they would otherwise be captured as output.
    local bin=$1 p
    p=$(timeout 60 mise which "$bin" 2>/dev/null | tail -n1)
    [ -n "$p" ] && [ -x "$p" ] && printf '%s' "$p"
}

install_via_mise() {
    local tool=$1 spec=${MISE_SPEC[$1]} version=${2:-latest} log rc
    ensure_log_dir
    log="$LOG_DIR/mise-$tool.log"

    if ! have mise; then
        failmsg "mise is not installed (curl https://mise.run | sh), or drop --backend mise"
        return 1
    fi
    # Idempotent: re-running with @latest upgrades, and pins stay editable in
    # config.toml afterwards (mise use -g codex@0.160.0 to roll back).
    # mise rewrites that config file, so snapshot it before handing over.
    if ! backup_file "${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"; then
        failmsg "refusing to let mise edit its config without a backup"
        return 1
    fi
    info "mise use -g $spec@$version"
    run_detached "$log" mise use -g "$spec@$version"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        failmsg "mise failed for $tool (log: $log)"
        show_log_tail "$log"
        if [ "$tool" != node ] && grep -q 'no versions found' "$log" 2>/dev/null; then
            # mise's minimum_release_age hides builds that are too new. Amp ships
            # a new build every few hours, so a default mise can see none of them.
            info "mise found no version old enough to install (minimum_release_age)."
            info "  accept newer builds for this tool:  mise settings set minimum_release_age 0s"
            info "  or install just this one natively:   $SELF_CMD --backend vendor --only $tool"
        fi
        return 1
    fi
    METHOD[$tool]="mise ($spec)"
}

# backend_install TOOL — dispatch on --backend.
backend_install() {
    if [ "$BACKEND" = "mise" ]; then
        install_via_mise "$1"
    else
        "install_$1"
    fi
}

# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------

# verify_bin CMD -> echoes a version string; non-zero when the binary is dead.
verify_bin() {
    local cmd=$1 out flag
    for flag in --version -v; do
        # stderr is dropped on purpose: shims (mise) print warnings there and
        # they would otherwise be mistaken for the version string.
        out=$(timeout 120 "$cmd" "$flag" </dev/null 2>/dev/null | head -n1)
        out=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r')
        if [ -n "${out//[[:space:]]/}" ] &&
           ! printf '%s' "$out" | grep -qiE 'unknown (flag|option)|unrecognized|usage:'; then
            printf '%s' "$out"
            return 0
        fi
    done
    if timeout 60 "$cmd" --help </dev/null >/dev/null 2>&1; then
        printf 'installed (no --version)'
        return 0
    fi
    return 1
}

# installed_ok TOOL — binary present AND actually starts.
installed_ok() {
    local tool=$1 bin=${TOOL_BIN[$1]} cmd
    cmd=$bin
    if ! have "$bin"; then
        # --backend mise installs outside the normal PATH dirs; ask mise where
        # the binary is instead of requiring `mise activate` in this shell.
        [ "$BACKEND" = "mise" ] || return 1
        cmd=$(mise_which "$bin") || return 1
    fi
    timeout 120 "$cmd" --version </dev/null >/dev/null 2>&1
}

# resolve_cmd TOOL — command used for verification. Under --backend mise the
# binary may live outside our PATH dirs, so ask mise before using the bare name.
resolve_cmd() {
    local bin=${TOOL_BIN[$1]}
    if ! have "$bin" && [ "$BACKEND" = "mise" ]; then
        mise_which "$bin" && return 0
    fi
    printf '%s' "$bin"
}

is_selected() {
    local tool=$1
    if [ -n "$ONLY" ]; then
        case ",$ONLY," in *",$tool,"*) ;; *) return 1 ;; esac
    fi
    if [ -n "$SKIP" ]; then
        case ",$SKIP," in *",$tool,"*) return 1 ;; esac
    fi
    return 0
}

# ---------------------------------------------------------------------------
# PATH handling
# ---------------------------------------------------------------------------

NODE_HOME="$HOME/.local/share/agent-harnesses/node"
PATH_DIRS=("$NODE_HOME/bin" "$HOME/.local/bin" "$HOME/.opencode/bin" "$HOME/.amp/bin" "$HOME/.pi/agent/bin")

# npm's global bin dir, when it lives under $HOME (nvm, ~/.npm-global, ...):
# a user-prefix `npm install -g` lands there, not in a fixed PATH_DIRS entry.
npm_user_bin() {
    local gp
    have npm || return 0
    gp=$(npm prefix -g 2>/dev/null) || return 0
    case $gp in "$HOME"/*) printf '%s/bin' "$gp" ;; esac
}

build_path() {
    local d out="" IFS=: nb
    nb=$(npm_user_bin)
    for d in "${PATH_DIRS[@]}" ${nb:+"$nb"} $PATH; do
        [ -n "$d" ] && [ -d "$d" ] || continue
        case ":$out:" in *":$d:"*) continue ;; esac
        out="$out:$d"
    done
    printf '%s' "${out#:}"
}

ensure_bin_dir() { [ -d "$HOME/.local/bin" ] || mkdir -p "$HOME/.local/bin"; }

# Export a deduped PATH with the harness dirs first. Assignment is split from
# the export to keep the tool's return value (and linters) happy.
refresh_path() {
    local p mp
    p=$(build_path)
    if [ "$BACKEND" = "mise" ] && have mise; then
        # bin dirs of the tools mise currently resolves — works without shims.
        mp=$(mise bin-paths 2>/dev/null | awk 'NF { printf "%s%s", sep, $0; sep = ":" }')
        [ -n "$mp" ] && p="$mp${p:+:$p}"
    fi
    export PATH="$p"
}

persist_path() {
    local targets=("$HOME/.profile") t shellname=bash
    # bash login shells read ~/.bash_profile INSTEAD of ~/.profile when it exists.
    if [ -f "$HOME/.bash_profile" ]; then
        targets+=("$HOME/.bash_profile")
    fi
    # zsh login shells read .zprofile, not .profile.
    if [ -n "${ZSH_VERSION:-}" ] || [ "$(basename "${SHELL:-}")" = "zsh" ]; then
        targets+=("${ZDOTDIR:-$HOME}/.zprofile")
    fi
    for t in "${targets[@]}"; do
        mkdir -p "$(dirname "$t")"
        if [ -f "$t" ] && grep -qF '# >>> agent-harnesses PATH >>>' "$t"; then
            info "$t already has the PATH block"
        else
            backup_file "$t" || continue
            cat >>"$t" <<'EOF'

# >>> agent-harnesses PATH >>>
# Added by install-agent-harnesses.sh — keeps user-space agent CLIs on PATH.
for _ah_dir in "$HOME/.local/bin" "$HOME/.opencode/bin" "$HOME/.amp/bin" "$HOME/.pi/agent/bin"; do
    case ":$PATH:" in
        *":$_ah_dir:"*) ;;
        *) [ -d "$_ah_dir" ] && PATH="$_ah_dir:$PATH" ;;
    esac
done
export PATH
unset _ah_dir
# <<< agent-harnesses PATH <<<
EOF
            ok "patched $t (PATH)"
        fi

        if [ "$BACKEND" = vendor ] && [ -x "$NODE_HOME/bin/node" ] &&
           ! grep -qF '# >>> agent-harnesses node >>>' "$t" 2>/dev/null; then
            backup_file "$t" || continue
            cat >>"$t" <<'EOF'

# >>> agent-harnesses node >>>
_ah_node="$HOME/.local/share/agent-harnesses/node/bin"
case ":$PATH:" in
    *":$_ah_node:"*) ;;
    *) [ -x "$_ah_node/node" ] && export PATH="$_ah_node:$PATH" ;;
esac
unset _ah_node
# <<< agent-harnesses node <<<
EOF
            ok "patched $t (Node.js)"
        fi

        # mise installs outside those dirs, so shell activation is what makes
        # its bin dirs reachable in future shells.
        if [ "$BACKEND" = "mise" ] && ! grep -qF '# >>> agent-harnesses mise >>>' "$t" 2>/dev/null; then
            backup_file "$t" || continue
            shellname=bash
            case "$t" in *.zprofile) shellname=zsh ;; esac
            cat >>"$t" <<EOF

# >>> agent-harnesses mise >>>
# Added by install-agent-harnesses.sh --backend mise
command -v mise >/dev/null 2>&1 && eval "\$(mise activate $shellname)"
# <<< agent-harnesses mise <<<
EOF
            ok "patched $t (mise activate $shellname)"
        fi
    done
    info "Open a new login shell to load the updated PATH."
}

# ---------------------------------------------------------------------------
# Interactive picker (default on a TTY, or --interactive)
# ---------------------------------------------------------------------------
is_tty() { [ -t 0 ] && [ -t 1 ]; }

os_pretty() {
    if [ -r /etc/os-release ]; then
        ( . /etc/os-release; printf '%s' "${PRETTY_NAME:-${ID:-linux}}" )
    else
        uname -s
    fi
}

# ask VAR "question" default — reads stdin, so piped answers behave like a human.
# The read goes into `_v`, never into a variable named like the caller's, or
# printf -v would write to this function's own local instead of the target.
ask() {
    local __var=$1 q=$2 def=${3:-} _v=""
    printf '    %s%s%s' "$C_BOLD" "$q" "$C_RESET"
    [ -n "$def" ] && printf ' %s[%s]%s' "$C_BLUE" "$def" "$C_RESET"
    printf ' '
    IFS= read -r _v || { printf '\n'; _v=""; }
    # Piped answers are not echoed by the shell; show what was chosen so the
    # transcript (and the gate log) stays readable.
    if ! [ -t 0 ]; then
        printf '%s\n' "${_v:-$def}"
    fi
    [ -n "$_v" ] || _v=$def
    printf -v "$__var" '%s' "$_v"
}

ask_yes_no() {  # ask_yes_no "question" [y|n]
    local ans
    while :; do
        ask ans "$1" "${2:-n}"
        case ${ans,,} in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *) printf '    please answer y or n\n' ;;
        esac
    done
}

# Absolute path of a harness binary, empty when it is not resolvable.
tool_path() {
    local bin=${TOOL_BIN[$1]} p=""
    p=$(command -v "$bin" 2>/dev/null) || p=""
    if [ -z "$p" ] && have mise; then
        p=$(mise_which "$bin") || p=""
    fi
    printf '%s' "$p"
}

# Keep the warning on screen before the checklist opens its alternate screen.
show_lockdown_notice() {
    local answer
    printf '\n  %s SERVER LOCKDOWN %s  %sUse a clean, dedicated VPS%s\n' \
        "$C_YELLOW$C_REVERSE" "$C_RESET" "$C_BOLD" "$C_RESET"
    if [ "$DRY_RUN" -eq 1 ]; then
        info "PREVIEW ONLY. No firewall or SSH settings will change."
    elif [ "$NO_INPUT" -eq 1 ] || ! is_tty; then
        info "Unattended mode requires these protections to be in place already."
    else
        info "This installer changes access for EVERY user before installing agents."
    fi
    printf '\n  %sWhy lock down this server?%s\n' "$C_BOLD" "$C_RESET"
    info "An agent can start a preview or API without a login. Internet scanners"
    info "can find it if the port is public. The firewall blocks direct access."
    info "It cannot stop an agent from reading your files or sending data out."
    printf '\n  %sAfter lockdown, including after reboot%s\n' "$C_BOLD" "$C_RESET"
    info "PUBLIC    Only TCP 443 for HTTPS. Configure Caddy separately."
    info "SSH       Existing port via Tailscale with an SSH key only."
    info "BLOCKED   Public SSH, SSH passwords, HTTP and other inbound services,"
    info "          including published container ports."
    printf '\n  %sAvoid losing SSH access%s\n' "$C_RED$C_BOLD" "$C_RESET"
    info "Keep this SSH session open and have your provider console ready."
    info "Connect your computer and the VPS to the same Tailscale network."
    info "You will test a second key-only login before confirming any lockdown."
    printf '\n'
    if [ "$NO_INPUT" -eq 0 ] && is_tty; then
        printf '  %sEnter%s to continue    %sq%s to quit  ' \
            "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
        while :; do
            IFS= read -rsn1 answer || answer=q
            case "$answer" in
                '') break ;;
                q|Q|$'\004') printf '\n'; ok "nothing was changed"; exit 0 ;;
            esac
        done
        printf '\n'
    fi
}

# Render the current checklist in one frame. The selection arrays and cursor
# belong to choose_install, so a redraw never changes the user's choices.
draw_picker() {
    local i mark pointer style title vendor row left right
    local mode="INSTALL" on="[x]" off="[ ]" arrow=">" line="-" move="Up/Down"
    local width=64 rows=24 cols=80 rule start=0 end=${#labels[@]} visible
    local -a compact=("Update login PATH" "Upgrade agents" "Show install logs")
    if [ "$PICKER_SCREEN" -eq 1 ]; then
        read -r rows cols < <(stty size 2>/dev/null) || { rows=24; cols=80; }
        ((rows > 0)) || rows=24
        if ((cols > 0 && cols < 69)); then width=$((cols - 4)); fi
        if ((width < 26)); then width=26; fi
        if [[ ${LC_ALL:-${LC_CTYPE:-${LANG:-}}} =~ [Uu][Tt][Ff]-?8 ]]; then
            on="◉"; off="○"; arrow="❯"; line="─"; move="↑↓"
        fi
    fi
    printf -v rule '%*s' "$width" ''
    rule=${rule// /$line}
    [ "$DRY_RUN" -eq 0 ] || mode="PREVIEW"
    printf '  %s%s Agent Harness %s  %s%s%s\n' "$C_BLUE" "$C_REVERSE" "$C_RESET" "$C_BOLD" "$mode" "$C_RESET"
    if ((width >= 56 && rows >= 22)); then
        printf '  %s%s%s\n' "$C_DIM" "$rule" "$C_RESET"
        printf '  %sPublic%s     HTTPS on TCP 443 only    %sCaddy%s\n' "$C_BOLD" "$C_RESET" "$C_DIM" "$C_RESET"
        printf '  %sPrivate%s    SSH over Tailscale       %sKeys only%s\n' "$C_BOLD" "$C_RESET" "$C_DIM" "$C_RESET"
        printf '  %sOther inbound services will be blocked.%s\n\n' "$C_YELLOW" "$C_RESET"
    else
        printf '  HTTPS 443 only\n  SSH via Tailscale + keys\n'
    fi
    printf '  %sHarnesses%s   %s%d of %d selected%s\n' "$C_BOLD" "$C_RESET" "$C_BLUE" "$count" "$n" "$C_RESET"
    # Scroll the choices on short terminals, keeping navigation in view.
    if ((rows < 20)); then
        visible=$((rows - 11))
        ((visible > 0)) || visible=1
        start=$((cursor - visible + 1))
        ((start >= 0)) || start=0
        if ((start + visible < end)); then end=$((start + visible)); fi
    fi
    for ((i=start; i<end; i++)); do
        if ((i == n || (i == start && i > n))); then printf '  %sTweaks%s\n' "$C_BOLD" "$C_RESET"; fi
        title=${labels[i]}
        vendor=""
        if ((i < n)); then
            vendor=${title#* (}
            vendor=${vendor%)}
            title=${title%% (*}
        elif ((width < 44)); then
            title=${compact[i-n]}
        fi
        pointer=" "; style=""; mark=$off
        if ((checked[i])); then mark=$on; style=$C_GREEN; fi
        if ((i == cursor)); then
            pointer=$arrow
            style=$C_REVERSE$C_BOLD
        fi
        if ((width >= 48 && i < n)); then
            printf -v row '%-*s %16s' "$((width - 25))" "$title" "$vendor"
        else
            printf -v row '%-*.*s' "$((width - 8))" "$((width - 8))" "$title"
        fi
        printf '  %s %s %s %s %s\n' "$style" "$pointer" "$mark" "$row" "$C_RESET"
    done
    left=" "; right=" "
    if [ "$BACKEND" = vendor ]; then left="*"; else right="*"; fi
    if ((BACKEND_SET)); then
        printf '  Method  %s%s%s (--backend)\n' "$C_BLUE" "$BACKEND" "$C_RESET"
    elif ((width >= 56 && rows >= 20)); then
        printf '  %sMethod%s   [%s] 1 Regular install    [%s] 2 mise\n' "$C_BOLD" "$C_RESET" "$left" "$right"
        printf '  %sVendor installers or managed versions with mise upgrade%s\n' "$C_DIM" "$C_RESET"
    else
        printf '  [%s] 1 vendor  [%s] 2 mise\n' "$left" "$right"
    fi
    if ((count == 0)); then
        printf '  %sSelect at least one harness%s\n' "$C_YELLOW" "$C_RESET"
    elif ((rows >= 22)); then
        printf '  %s%s%s\n' "$C_DIM" "$rule" "$C_RESET"
    fi
    if ((width >= 52)); then
        printf '  %s or j/k move    Space toggle    a all    n none\n' "$move"
        printf '  %sEnter%s continue   %sq%s quit\n' "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
    else
        printf '  j/k move   Space toggle\n  a all      n none\n  Enter next   q quit\n'
    fi
}

# Use Bash's single-key input so the picker also works on a minimal VPS.
choose_install() {
    local n=${#TOOL_ORDER[@]} cursor=0 i key seq tool count frame
    local -a labels=() checked=() selected=()
    for tool in "${TOOL_ORDER[@]}"; do
        labels+=("${TOOL_LABEL[$tool]}")
        if is_selected "$tool"; then checked+=(1); else checked+=(0); fi
    done
    labels+=("Update login PATH (back up profiles)"
             "Upgrade installed agents"
             "Show install logs")
    checked+=("$FIX_PATH" "$UPGRADE" 0)
    [ -z "$VERBOSE" ] || checked[n+2]=1

    if is_tty && [ "${TERM:-dumb}" != dumb ]; then
        PICKER_SCREEN=1
        printf '\033[?1049h\033[?25l'
    fi
    while :; do
        count=0
        for ((i=0; i<n; i++)); do count=$((count + checked[i])); done
        if [ "$PICKER_SCREEN" -eq 1 ]; then
            frame=$(draw_picker)
            printf '\033[H%s\033[J' "${frame//$'\n'/$'\033[K\n'}"
        else
            draw_picker
        fi

        IFS= read -rsn1 key || key=q
        if [ "$key" = $'\033' ]; then
            IFS= read -rsn2 -t 1 seq || continue
            case "$seq" in '[A'|OA) key=k ;; '[B'|OB) key=j ;; *) continue ;; esac
        fi
        case "$key" in
            k) cursor=$(( (cursor + ${#labels[@]} - 1) % ${#labels[@]} )) ;;
            j) cursor=$(( (cursor + 1) % ${#labels[@]} )) ;;
            ' ') checked[cursor]=$((1 - checked[cursor])) ;;
            a|n)
                for ((i=0; i<n; i++)); do
                    if [ "$key" = a ]; then checked[i]=1; else checked[i]=0; fi
                done ;;
            1) [ "$BACKEND_SET" -eq 1 ] || BACKEND=vendor ;;
            2) [ "$BACKEND_SET" -eq 1 ] || BACKEND=mise ;;
            q|Q|$'\004') close_picker; ok "nothing was changed"; exit 0 ;;
            '') [ "$count" -eq 0 ] || break ;;
        esac
    done
    close_picker
    for i in "${!TOOL_ORDER[@]}"; do
        [ "${checked[i]}" -eq 0 ] || selected+=("${TOOL_ORDER[i]}")
    done
    ONLY=$(IFS=,; printf '%s' "${selected[*]}")
    SKIP=""
    FIX_PATH=${checked[n]}
    UPGRADE=${checked[n+1]}
    VERBOSE=""
    [ "${checked[n+2]}" -eq 0 ] || VERBOSE=1
    info "Selected: $ONLY"
    if is_selected gemini || is_selected pi; then
        info "Node.js and npm will be installed automatically if needed."
    fi
    [ "$FIX_PATH" -eq 0 ] || info "Selected tweak: update PATH in login profiles"
    [ "$UPGRADE" -eq 0 ] || info "Selected tweak: upgrade installed agents"
    [ -z "$VERBOSE" ] || info "Selected tweak: show installer logs"
    if [ "$BACKEND_SET" -eq 1 ]; then
        ok "method: $BACKEND (from --backend)"
    else
        ok "method: $BACKEND"
    fi
}

detect_installed() {
    section "What is already installed"
    local tool path ver
    local installed=0
    for tool in "${TOOL_ORDER[@]}"; do
        if ! is_selected "$tool"; then
            printf '    %-9s %s\n' "$tool" "(deselected)"
            continue
        fi
        if installed_ok "$tool"; then
            path=$(tool_path "$tool")
            ver=$(verify_bin "${path:-${TOOL_BIN[$tool]}}" 2>/dev/null | cut -c1-28)
            [ -n "$ver" ] || ver="installed"
            printf '    %-9s %-29s %s\n' "$tool" "$ver" "${path:-path unknown}"
            installed=$((installed + 1))
        else
            printf '    %-9s %s\n' "$tool" "not installed"
        fi
    done
    if [ "$installed" -eq 0 ]; then
        info "nothing selected is installed yet"
    fi
    return 0
}

# Install mise itself from https://mise.run — user-space, no sudo; the only
# file it adds is ~/.local/bin/mise.
bootstrap_mise() {
    local log script rc
    ensure_log_dir
    log="$LOG_DIR/mise-bootstrap.log"
    # Download first, then execute (same as the harness installers): a pipe would
    # run a truncated script if the connection dropped mid-transfer.
    script=$(mktemp "${TMPDIR:-/tmp}/mise-install.XXXXXX.sh") || return 1
    CLEANUP_FILES+=("$script")
    info "download https://mise.run"
    if ! download https://mise.run "$script" || [ ! -s "$script" ]; then
        rm -f "$script"
        failmsg "could not download https://mise.run (need curl or wget)"
        return 1
    fi
    run_detached "$log" sh "$script"
    rc=$?
    rm -f "$script"
    hash -r 2>/dev/null || true
    refresh_path
    if [ "$rc" -eq 0 ] && have mise; then
        ok "mise $(mise_or_missing) installed"
        METHOD[mise]="https://mise.run"
        return 0
    fi
    failmsg "mise bootstrap failed (log: $log)"
    show_log_tail "$log"
    return 1
}

prepare_backend() {
    if [ "$BACKEND" = "mise" ] && ! have mise; then
        warn "mise is not on PATH"
        if [ "$DRY_RUN" -eq 1 ]; then
            info "dry run: would offer to install mise (https://mise.run); not installing"
        elif ask_yes_no "Install mise now (downloads and runs https://mise.run, user-space)?" y; then
            if ! bootstrap_mise; then
                BACKEND=vendor
                warn "falling back to the regular installers"
            fi
        else
            BACKEND=vendor
            warn "falling back to the regular installers"
        fi
    fi
}

print_upgrade_hint() {
    section "Upgrading later"
    if [ "$BACKEND" = "mise" ]; then
        info "mise upgrade                    all selected tools to newest"
        info "mise use -g claude@latest       just claude"
        info "mise use -g claude@2.1.305      pin or roll back"
        info "mise ls                         what resolves right now"
        info "config: ~/.config/mise/config.toml (backed up before every edit)"
    else
        info "./install-agent-harnesses.sh --upgrade"
        info "  re-runs each upstream installer; whatever upstream ships wins"
    fi
}

# Where the binaries actually live after this run (claude called out by name).
print_locations() {
    local tool path real printed=0 real_claude="" base
    section "Executable locations"
    for tool in "${TOOL_ORDER[@]}"; do
        case "${STATUS[$tool]:-}" in
            ok|planned) ;;
            *) continue ;;
        esac
        path=$(tool_path "$tool")
        if [ -z "$path" ]; then
            if [ "${STATUS[$tool]:-}" = "planned" ]; then
                # Best guess at the install target when nothing is on disk yet.
                if [ "$BACKEND" = "mise" ]; then
                    printf '    %-9s %s\n' "$tool" "mise: ${MISE_SPEC[$tool]}  (after install)"
                    printed=1
                    continue
                fi
                case ${TOOL_BIN[$tool]} in
                    opencode) base="$HOME/.opencode/bin" ;;
                    gemini)   base="$(npm prefix -g 2>/dev/null || printf '%s' "$HOME/.local")/bin" ;;
                    *)        base="$HOME/.local/bin" ;;
                esac
                printf '    %-9s %s\n' "$tool" "$base/${TOOL_BIN[$tool]}  (after install)"
                printed=1
            fi
            continue
        fi
        real=$path
        case $path in /*) real=$(readlink -f "$path" 2>/dev/null) || real=$path ;; esac
        [ "$tool" = "claude" ] && real_claude=$real
        printf '    %-9s %s\n' "$tool" "$real"
        printed=1
    done
    if [ "$printed" -eq 0 ]; then
        info "no harness binary resolved yet"
    fi
    if [ -n "$real_claude" ]; then
        info "claude runs from: $real_claude"
        info "smoke test:       $real_claude --version"
    elif is_selected claude; then
        info "claude not resolvable yet — install it, then: command -v claude"
    fi
}

# ---------------------------------------------------------------------------
# Auth guidance — the part that actually bites on a headless box
# ---------------------------------------------------------------------------

print_auth_guide() {
    section "Headless authentication"
    cat <<'EOF'
  None of these tools can finish a browser login on a box with no browser.
  Use the device-code / token / env-var path for each one.

  claude  (Claude Code)
    1) On a machine WITH a browser:  claude setup-token
       -> one-year OAuth token (Pro/Max/Team/Enterprise plans)
    2) On the headless box:          export CLAUDE_CODE_OAUTH_TOKEN=<token>
       or with a Console key:        export ANTHROPIC_API_KEY=sk-ant-...
    3) Smoke test:                   claude -p "reply with OK"
    Note: `--bare` ignores CLAUDE_CODE_OAUTH_TOKEN; use ANTHROPIC_API_KEY there.

  codex   (Codex CLI)
    Device flow (enable "device code login" in ChatGPT settings first):
                                     codex login --device-auth
    API key instead:                 printenv OPENAI_API_KEY | codex login --with-api-key
    Status:                          codex login status
    Smoke test:                      codex exec "reply with OK"
    Fallback: copy ~/.codex/auth.json from a browser machine (treat as a password).

  opencode (OpenCode)
    Key paste works over SSH, no browser:
                                     opencode auth login --provider anthropic --method api-key
    Or just export a provider key:   export ANTHROPIC_API_KEY=...
                                     (also OPENAI_API_KEY, GEMINI_API_KEY,
                                      OPENROUTER_API_KEY, OPENCODE_API_KEY, ...)
    Status:                          opencode auth list
    Smoke test:                      opencode run "reply with OK"

  gemini  (Gemini CLI)
    API key (simplest headless route):
                                     export GEMINI_API_KEY=...
    or select the auth type in ~/.gemini/settings.json:
      { "security": { "auth": { "selectedType": "gemini-api-key" } } }
    Vertex AI instead:               export GOOGLE_CLOUD_PROJECT=...
                                     GOOGLE_CLOUD_LOCATION=...
                                     GOOGLE_APPLICATION_CREDENTIALS=/path/sa.json
    Smoke test:                      gemini -p "reply with OK"
    Heads-up: Google replaced Gemini CLI with Antigravity CLI for unpaid/Google
    One users (June 2026); the package still works but is no longer the
    recommended path.

  amp     (Amp CLI)
    Browserless auth (use this):     export AMP_API_KEY=<access token>
                                     -> token from ampcode.com/settings/security
                                        (an OAuth session token in AMP_API_KEY expires)
    `amp login` is a browser flow: it opens a URL and expects the callback on
    this machine's localhost — only usable headless with an SSH tunnel
    (ssh -L <port>:localhost:<port> ...) or `amp login` from a desktop box.
    Status:                          amp account list   (no `whoami` subcommand)
    Smoke test:                      echo "reply with OK" | amp -x

  pi      (Pi)
    In the TUI:                      pi   then   /login   (OAuth device flow, or
                                                    paste the redirect URL when the
                                                    local callback cannot be reached)
    Env keys instead:                export ANTHROPIC_API_KEY=... / OPENAI_API_KEY=...
                                     / GEMINI_API_KEY=... / OPENROUTER_API_KEY=...
    Status:                          pi auth check --provider anthropic --json
    Smoke test:                      pi --print "reply with OK"

  Put keys in ~/.config/agent-env.sh (chmod 600) and `source` it from your shell
  profile — never bake them into this script.
EOF
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

print_summary() {
    local tool bin ver status cell creds d
    section "Summary"

    printf '    %-9s %-30s %-8s %s\n' "TOOL" "VERSION" "STATUS" "LOCAL CREDS"
    printf '    %-9s %-30s %-8s %s\n' "----" "-------" "------" "-----------"
    for tool in "${TOOL_ORDER[@]}"; do
        ver=${VERSION[$tool]:-"-"}
        [ ${#ver} -gt 29 ] && ver="${ver:0:29}..."
        status=${STATUS[$tool]:-unknown}
        # Pad the word BEFORE adding colour codes, otherwise printf counts the
        # escape bytes and the columns drift.
        case "$status" in
            ok)      printf -v cell '%s%-8s%s' "$C_GREEN" "ok"      "$C_RESET" ;;
            failed)  printf -v cell '%s%-8s%s' "$C_RED"   "failed"  "$C_RESET" ;;
            planned) printf -v cell '%s%-8s%s' "$C_BLUE"  "planned" "$C_RESET" ;;
            *)       printf -v cell '%s%-8s%s' "$C_DIM"   "skipped" "$C_RESET" ;;
        esac
        creds=$(has_creds "$tool")
        printf '    %-9s %-30s %b%s\n' "$tool" "$ver" "$cell" "$creds"
    done

    local path_missing=0
    for d in "${PATH_DIRS[@]}"; do
        [ -d "$d" ] || continue
        case ":$PATH:" in *":$d:"*) ;; *) path_missing=1 ;; esac
    done
    if [ "$path_missing" -eq 1 ]; then
        section "PATH"
        warn "some install dirs are not on PATH; add this to your profile:"
        info 'export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$HOME/.amp/bin:$PATH"'
        info "or re-run with --fix-path to patch ~/.profile (and ~/.zprofile)"
    fi

    section "Logs"
    info "$LOG_DIR"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

nap() { sleep "$1" & wait $!; }

ts_state() {
    local out st
    out=$(tailscale status --json 2>/dev/null) || { printf 'Unreachable'; return 0; }
    st=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*"BackendState":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
    printf '%s' "${st:-Unreachable}"
}

ts_show_link() {
    printf '\n    %sOpen this link in any browser to log this machine in to Tailscale:%s\n\n' "$C_BOLD" "$C_RESET"
    printf '        %s%s%s\n\n' "$C_BLUE" "$1" "$C_RESET"
    info "Choose your own tailnet and approve this server. Keep this link private."
    info "Waiting up to ${TS_WAIT}s for you to finish (Ctrl-C to stop)."
}

# ts_login — `tailscale up` blocks until the browser step is done, so run it
# in the background, lift the link out of its output, and poll the state.
ts_login() {
    local log url="" state waited=0 noted_auth=0 rc
    ensure_log_dir
    log=$(mktemp "$LOG_DIR/tailscale-up.XXXXXX") || return 1
    CLEANUP_FILES+=("$log")
    info "starting login: sudo tailscale up"
    # shellcheck disable=SC2024  # the log file is ours on purpose, not root's
    sudo tailscale up </dev/null >>"$log" 2>&1 &
    CHILD_PID=$!
    while :; do
        state=$(ts_state)
        [ "$state" = Running ] && break
        if [ -z "$url" ]; then
            # Warnings may contain documentation URLs before the sign-in prompt.
            url=$(awk '
                /To authenticate, visit:/ {login=1}
                $1 ~ /^https:\/\/login[.]tailscale[.]com\/a\// ||
                    (login && $1 ~ /^https:\/\//) {print $1; exit}
            ' "$log")
            [ -n "$url" ] && ts_show_link "$url"
        fi
        if [ "$state" = NeedsMachineAuth ] && [ "$noted_auth" -eq 0 ]; then
            noted_auth=1
            info "logged in, but an admin must approve this machine in the Tailscale admin console"
        fi
        kill -0 "$CHILD_PID" 2>/dev/null || break
        if [ "$waited" -ge "$TS_WAIT" ]; then
            break
        fi
        nap 2
        waited=$((waited + 2))
        if [ -n "$url" ] && [ $((waited % 30)) -eq 0 ]; then
            info "still waiting for the login ($((TS_WAIT - waited))s left)"
        fi
    done
    # `up` exits on its own once connected; give it a moment, then stop it.
    if kill -0 "$CHILD_PID" 2>/dev/null; then
        nap 2
        kill -TERM "$CHILD_PID" 2>/dev/null
    fi
    wait "$CHILD_PID" 2>/dev/null
    rc=$?
    CHILD_PID=""
    state=$(ts_state)
    if [ "$state" = Running ]; then
        rm -f "$log"
        return 0
    fi
    if [ "$waited" -ge "$TS_WAIT" ]; then
        failmsg "gave up waiting for the login after ${TS_WAIT}s (state: $state)"
        info "the link may still work; re-run with --tailscale to pick up where this left off"
    else
        failmsg "tailscale up exited $rc (state: $state)"
        show_log_tail "$log"
    fi
    return 1
}

# Keep the managed table independent of Tailscale and any existing host rules.
# Also block new DNAT forwards, which bypass the host input hook (e.g. Docker).
firewall_table() {
    local port
    cat <<'RULES'
table inet ah_ssh {
    chain input {
        type filter hook input priority -10; policy drop;
        iifname "lo" accept
        ct state established,related accept
        meta l4proto icmp accept
        meta l4proto ipv6-icmp accept
        udp sport 67 udp dport 68 accept
        udp sport 547 udp dport 546 accept
        tcp dport 443 accept
RULES
    for port in "$@"; do
        printf '        iifname "tailscale0" tcp dport %s accept\n' "$port"
    done
    cat <<'RULES'
    }
    chain forward {
        type filter hook forward priority -10; policy accept;
        ct status dnat ct state new drop
    }
}
RULES
}

ssh_guard_active() {
    local rules expected
    systemctl is-enabled --quiet ah-ssh.service &&
        systemctl is-active --quiet ah-ssh.service || return 1
    # Compare the entire policy, including order, so an extra allow cannot pass.
    rules=$(sudo -n nft -sy list table inet ah_ssh 2>/dev/null) || return 1
    expected=$(firewall_table "$@") || return 1
    [[ ${rules//[[:space:]]/} == "${expected//[[:space:]]/}" ]]
}

install_ssh_guard() {
    local rules
    # Replace the old SSH-only policy in a single nftables transaction.
    rules=$'add table inet ah_ssh\ndelete table inet ah_ssh\n'
    rules+=$(firewall_table "$@") || return 1
    sudo nft --check -f - <<<"$rules" || return 1
    sudo tee /etc/ah-ssh.nft >/dev/null <<<"$rules" || return 1
    sudo tee /etc/systemd/system/ah-ssh.service >/dev/null <<'UNIT' || return 1
[Unit]
Description=Allow public HTTPS and Tailscale-only SSH
DefaultDependencies=no
After=local-fs.target nftables.service
Before=network-pre.target ssh.service sshd.service ssh.socket
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/ah-ssh.nft

[Install]
WantedBy=multi-user.target
UNIT
    sudo systemctl daemon-reload &&
        sudo systemctl enable ah-ssh.service &&
        sudo systemctl restart ah-ssh.service &&
        ssh_guard_active "$@"
}

check_https_listener() {
    local listeners line
    listeners=$(sudo -n ss -H -ltnp 'sport = :443') || {
        failmsg "Cannot inspect TCP 443. Check sudo access and install iproute2."
        return 1
    }
    if [ -z "$listeners" ]; then
        info "TCP 443 is unused. Configure Caddy separately to serve your websites."
        return 0
    fi
    while IFS= read -r line; do
        if [[ $line != *'("caddy",'* ]]; then
            failmsg "Another or unidentified service is listening on TCP 443. Reserve it for Caddy before continuing."
            return 1
        fi
    done <<<"$listeners"
    ok "Caddy is listening on TCP 443."
}

tailnet_ready() {
    [ "$(ts_state)" = Running ] &&
        ip -o -4 address show dev tailscale0 | grep -Fq " inet $1/"
}

ssh_keys_only() {
    local config=$1 setting
    for setting in 'pubkeyauthentication yes' 'passwordauthentication no' \
        'kbdinteractiveauthentication no' 'authenticationmethods publickey'; do
        grep -Fxq "$setting" <<<"$config" || return 1
    done
}

authorized_fingerprints() {
    local file="$HOME/.ssh/authorized_keys"
    [ -s "$file" ] || return 0
    ssh-keygen -E sha256 -lf "$file" | awk '{print $2, $NF}' | sort -u
}

# A new user on a key-only VPS cannot bootstrap with ssh-copy-id.
authorize_first_key() {
    local type data _comment fingerprint file="$HOME/.ssh/authorized_keys"
    info "Password login is already off. On your client, run: cat \"\$key.pub\""
    info "Paste one PUBLIC key below. Never paste a private key. Blank cancels."
    printf '    Public key (input hidden): '
    IFS=' ' read -rs type data _comment || return 1
    printf '\n'
    if [[ ! $type =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))$ ]] ||
       ! fingerprint=$(ssh-keygen -E sha256 -lf - <<<"$type $data" 2>/dev/null); then
        failmsg "No valid SSH public key supplied. SSH settings unchanged."
        return 1
    fi
    info "Client key: $fingerprint"
    ask_yes_no "Does this match your client fingerprint? Authorize this key?" n || return 1
    (umask 077; printf '%s %s\n' "$type" "$data" >>"$file") || return 1
}

# A fresh, non-multiplexed SSH login writes its destination into a one-use file.
# Keep the private key on the client. Never ask for key material in the installer.
verify_key_login() {
    local ip=$1 port=$2 config=$3 target before after key host proof client src dst dest fingerprint
    target="$(id -un)@$ip"
    have ssh-keygen || { failmsg "Install openssh-client for ssh-keygen."; return 1; }
    info "Existing server host keys — compare the fingerprint before trusting this server:"
    while read -r key host; do
        [ "$key" = hostkey ] && [ -r "$host.pub" ] || continue
        ssh-keygen -E sha256 -lf "$host.pub" || return 1
    done <<<"$config"
    [ -d "$HOME/.ssh" ] || mkdir -m 700 "$HOME/.ssh" || return 1
    before=$(authorized_fingerprints) || return 1
    info "Previously authorized client keys: ${before:-none}"
    proof=$(mktemp "$HOME/.ssh/ah-login.XXXXXXXX") || return 1
    CLEANUP_FILES+=("$proof")
    info "In a second terminal ON YOUR CLIENT, run these commands. Keep private keys there."
    info "Use an existing key or create an Ed25519 pair if missing. Choose a passphrase."
    info '  key="$HOME/.ssh/id_ed25519"'
    info '  mkdir -p -m 700 "$HOME/.ssh"'
    info '  if [ -f "$key" ]; then echo "Reusing $key"; else ssh-keygen -t ed25519 -f "$key"; fi'
    info '  ssh-keygen -E sha256 -lf "$key.pub"'
    if [ -z "$before" ] && grep -Fxq 'passwordauthentication no' <<<"$config"; then
        authorize_first_key || return 1
    else
        info "  ssh-copy-id -i \"\$key.pub\" -p $port $target"
    fi
    info "Test a new key-only login. A local key passphrase prompt is normal."
    info "  ssh-keygen -E sha256 -lf \"\$key.pub\" | ssh -F /dev/null -S none -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -i \"\$key\" -p $port $target 'read -r bits fp rest && echo \"\$SSH_CONNECTION \$fp\" > .ssh/${proof##*/}'"
    ask_yes_no "Have you completed the key-only test?" n || return 1
    if ! read -r client src dst dest fingerprint <"$proof" || [ "$dst" != "$ip" ] || [ "$dest" != "$port" ]; then
        failmsg "No fresh login to $target on port $port was verified. SSH settings unchanged."
        return 1
    fi
    rm -f "$proof"
    after=$(authorized_fingerprints) && [ -n "$after" ] || {
        failmsg "No readable public keys in ~/.ssh/authorized_keys. SSH settings unchanged."
        return 1
    }
    if ! awk -v fp="$fingerprint" '$1 == fp {found=1} END {exit !found}' <<<"$after"; then
        failmsg "The tested public key is not in authorized_keys. SSH settings unchanged."
        return 1
    fi
    while read -r key; do
        if grep -Fxq "$key" <<<"$before"; then
            info "Already authorized: $key"
        else
            ok "New public key authorized: $key"
        fi
    done <<<"$after"
    ok "Verified SSH from $client (source port $src) with client fingerprint $fingerprint. No private keys were transferred by the installer."
}

disable_ssh_passwords() {
    local file=/etc/ssh/sshd_config.d/00-ah-keys-only.conf service config
    for service in ssh.service sshd.service; do
        systemctl is-active --quiet "$service" && break
    done
    systemctl is-active --quiet "$service" || {
        failmsg "No active OpenSSH service to reload."
        return 1
    }
    # Never overwrite a pre-existing administrator file.
    sudo sh -C -c 'cat > "$1"' sh "$file" <<'POLICY' || return 1
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthenticationMethods publickey
POLICY
    if sudo sshd -t && config=$(sudo sshd -T) && ssh_keys_only "$config" &&
       sudo systemctl reload "$service"; then
        ok "SSH passwords and keyboard-interactive authentication disabled ($file)."
        return 0
    fi
    failmsg "OpenSSH validation or reload failed. Removing $file and restoring previous settings."
    sudo rm -f "$file" && sudo sshd -t && sudo systemctl reload "$service" ||
        failmsg "Rollback failed. Keep this session open and check $file and $service."
    return 1
}

setup_tailscale() {
    if [ "$CHECK_ONLY" -eq 1 ]; then
        section "Checking Tailscale, OpenSSH and firewall policy"
    else
        section "Server protection plan"
        info "1. Join this server and your computer to the same Tailscale network."
        info "2. Check SSH ports and reserve public TCP 443 for Caddy websites."
        info "3. Copy your public key and test a second SSH login over Tailscale."
        info "4. After confirmation, block other inbound services and disable SSH passwords."
        info "5. Install your selected coding agents and apply your tweaks."
        warn "Keep this session open and have provider console access ready."
        warn "HTTP (80), HTTP/3 (UDP 443), other services and published container ports will be blocked."
        info "Configure Caddy and your provider firewall separately. Use https:// links."
        info "With port 80 blocked, use TLS-ALPN on 443 or DNS for certificates."
        if [ "$DRY_RUN" -eq 1 ]; then
            info "Preview only. No server changes will be made."
            return 0
        fi
        section "1/5  Connect to Tailscale"
    fi

    local interactive=0 ip config port script session_port=""
    local -a ports=()
    if [ "$CHECK_ONLY" -eq 0 ] && [ "$NO_INPUT" -eq 0 ] && is_tty; then interactive=1; fi
    if [ "$interactive" -eq 1 ]; then
        info "Server setup uses sudo for Tailscale and the persistent SSH firewall."
        sudo -v || return 1
        if ! have tailscale; then
            info "Installing Tailscale from https://tailscale.com/install.sh"
            script="$LOG_DIR/tailscale.sh"
            CLEANUP_FILES+=("$script")
            download https://tailscale.com/install.sh "$script" && sudo sh "$script" || return 1
        fi
        sudo systemctl enable --now tailscaled || return 1
        if [ "$(ts_state)" != Running ]; then
            info "Starting Tailscale. If sign-in is required, a private link will appear below."
            ts_login || return 1
        else
            ok "Tailscale is already connected. No new sign-in is needed."
        fi
    fi
    if ! ip=$(tailscale ip -4 2>/dev/null) || [ -z "$ip" ] || ! tailnet_ready "$ip"; then
        failmsg "No connected tailscale0 interface. Run interactively to install and sign in."
        return 1
    fi
    ok "Connected to Tailscale at $ip."
    [ "$CHECK_ONLY" -eq 1 ] || section "2/5  Check SSH and HTTPS listeners"
    if ! config=$(sudo -n sshd -T); then
        failmsg "Cannot inspect OpenSSH. Verify sudo access and the sshd configuration."
        return 1
    fi
    # Socket activation can override the port in sshd_config.
    if [ -n "${SSH_CONNECTION:-}" ]; then
        session_port=${SSH_CONNECTION##* }
        [[ $session_port =~ ^[0-9]+$ ]] || return 1
        config+=$'\n'"port $session_port"
    fi
    mapfile -t ports < <(printf '%s\n' "$config" | awk '
        $1 == "port" {print $2}
        $1 == "listenaddress" {sub(/^.*:/, "", $2); print $2}
    ' | sort -nu)
    [ "${#ports[@]}" -gt 0 ] || return 1
    for port in "${ports[@]}"; do
        [[ $port =~ ^[0-9]+$ ]] || return 1
        if [ "$port" = 443 ]; then
            failmsg "SSH is using TCP 443. Move SSH to another port and verify access before reserving 443 for Caddy."
            return 1
        fi
    done
    check_https_listener || return 1
    info "Server Tailscale IP: $ip    OpenSSH ports: ${ports[*]}"
    local guard=0
    ssh_guard_active "${ports[@]}" && guard=1
    if [ "$guard" -eq 0 ] || ! ssh_keys_only "$config"; then
        if [ "$interactive" -ne 1 ]; then
            failmsg "SSH lockdown requires interactive setup first. Unattended verification needs passwordless sudo."
            return 1
        fi
        if [ "$guard" -eq 0 ] && ! sudo test -x /usr/sbin/nft; then
            have apt-get || { failmsg "Install nftables and rerun setup."; return 1; }
            info "Installing nftables for the SSH firewall."
            sudo apt-get install -y nftables || return 1
        fi
        section "3/5  Exchange public keys and test your login"
        warn "All SSH users will need public keys. Ensure other administrators have keys too."
        verify_key_login "$ip" "${session_port:-${ports[0]}}" "$config" || return 1
        section "4/5  Confirm the firewall and SSH changes"
        info "Public websites: TCP 443 only. SSH: port(s) ${ports[*]} over Tailscale only."
        warn "Other inbound services and new container forwards will stop. SSH passwords will be disabled for every user."
        info "Established connections stay open. The rules persist after reboot."
        ask_yes_no "Do the fingerprints match and do you want to apply this lockdown?" n || return 1
        tailnet_ready "$ip" && sudo -v && check_https_listener || return 1
        if [ "$guard" -eq 0 ]; then
            install_ssh_guard "${ports[@]}" || return 1
        fi
        ssh_keys_only "$config" || disable_ssh_passwords || return 1
    elif [ "$CHECK_ONLY" -eq 0 ]; then
        ok "3/5 and 4/5 skipped. The firewall and key-only SSH policy are already active."
    fi
    ok "Firewall verified. The only public service port allowed is TCP 443 for HTTPS."
    ok "OpenSSH requires public keys. Password and keyboard-interactive logins are disabled."
    ok "New SSH connections require Tailscale. Reconnect with ssh -p ${session_port:-${ports[0]}} $(id -un)@$ip"
    if [ "$CHECK_ONLY" -eq 0 ]; then
        info "Test a fresh login before closing your current terminal."
        info "For websites, allow TCP 443 at your provider and check https://your-domain."
    fi
}

# Only account provisioning runs as root. Restart to rebuild all HOME-based
# paths and discard root's environment, including agent tokens and SSH agents.
setup_install_user() {
    local name group home source_text cmd
    if ((NO_INPUT || CHECK_ONLY || RESTORE || RESTORE_LIST)) || ! is_tty; then
        failmsg "Run as a regular user. Account creation requires an interactive install."
        return 2
    fi
    section "Root session detected"
    info "Agents run under a regular account. Setup needs sudo for Tailscale and SSH lockdown."
    info "Keep this root session open until you have tested the new user's SSH login."
    if ! ask_yes_no "Create a new user with sudo access and continue as that user?" n; then
        info "Nothing changed. Run the installer as an existing regular user instead."
        return 0
    fi
    for cmd in sudo runuser useradd passwd usermod getent; do
        have "$cmd" || { failmsg "Install $cmd before creating a user."; return 1; }
    done
    if getent group sudo >/dev/null; then
        group=sudo
    elif getent group wheel >/dev/null; then
        group=wheel
    else
        failmsg "No sudo or wheel group found. Configure a regular admin account first."
        return 1
    fi
    while :; do
        printf '    New username (blank cancels): '
        IFS= read -r name || return 0
        [ -n "$name" ] || return 0
        if [[ ! $name =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
            warn "Use up to 32 lowercase letters, digits, underscores or hyphens. Start with a letter or underscore."
            continue
        fi
        home=/home/$name
        if id -u "$name" >/dev/null 2>&1 || [ -e "$home" ] || [ -L "$home" ]; then
            warn "That account or home already exists. Choose a new name or cancel and log in as that user."
            continue
        fi
        break
    done
    source_text=${BASH_EXECUTION_STRING:-}
    if [ -z "$source_text" ] && [ -f "${BASH_SOURCE[0]:-}" ]; then
        source_text=$(cat -- "${BASH_SOURCE[0]}") || return 1
    fi
    [ -n "$source_text" ] || { failmsg "Download the script and run it from a terminal."; return 1; }
    info "Creating $name with home $home. Set the account password for sudo."
    useradd -m -d "$home" -s /bin/bash "$name" || return 1
    if ! passwd "$name" || ! usermod -aG "$group" "$name"; then
        failmsg "Account $name was created but setup is incomplete. Finish its password and sudo setup before retrying."
        return 1
    fi
    ok "Created $name and added it to $group. Root's keys and credentials were not copied."
    info "Continuing as $name. Quitting later will leave this account in place."
    cd "$home" || return 1
    exec runuser -u "$name" -- env -i HOME="$home" USER="$name" LOGNAME="$name" SHELL=/bin/bash \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        TERM="${TERM:-dumb}" LANG="${LANG:-C}" NO_COLOR="${NO_COLOR:-}" \
        SSH_CONNECTION="${SSH_CONNECTION:-}" AH_TAILSCALE_WAIT="$TS_WAIT" AH_VERBOSE="$VERBOSE" \
        /bin/bash -c "$source_text" bash "$@"
}

main() {
    local -a original_args=("$@")
    while [ $# -gt 0 ]; do
        case "$1" in
            --tailscale)  TAILSCALE=1 ;;
            --upgrade)    UPGRADE=1 ;;
            --check)      CHECK_ONLY=1 ;;
            --dry-run)    DRY_RUN=1 ;;
            --fix-path)   FIX_PATH=1 ;;
            --interactive|-i) INTERACTIVE=1 ;;
            --no-input|--yes|-y) NO_INPUT=1 ;;
            --restore)    RESTORE=1 ;;
            --restore=*)  RESTORE=1; RESTORE_RUN="${1#*=}" ;;
            --restore-list) RESTORE_LIST=1 ;;
            --verbose|-v) VERBOSE=1 ;;
            --only)       ONLY="${2:-}"; shift ;;
            --only=*)     ONLY="${1#*=}" ;;
            --skip)       SKIP="${2:-}"; shift ;;
            --skip=*)     SKIP="${1#*=}" ;;
            --backend)    BACKEND="${2:-}"; BACKEND_SET=1; shift ;;
            --backend=*)  BACKEND="${1#*=}"; BACKEND_SET=1 ;;
            -h|--help)    usage; exit 0 ;;
            *)            failmsg "unknown option: $1 (try --help)"; exit 2 ;;
        esac
        shift
    done

    ONLY=$(printf '%s' "$ONLY" | tr ' ' ',')
    SKIP=$(printf '%s' "$SKIP" | tr ' ' ',')

    case "$BACKEND" in
        vendor|mise) ;;
        *) failmsg "--backend must be 'vendor' or 'mise' (got: ${BACKEND:-empty})"; exit 2 ;;
    esac

    # Reject typos instead of silently ignoring them: every name must be known.
    local list name t known
    for list in ONLY SKIP; do
        for name in $(printf '%s' "${!list}" | tr ',' ' '); do
            known=0
            for t in "${TOOL_ORDER[@]}"; do
                [ "$name" = "$t" ] && known=1
            done
            if [ "$known" -eq 0 ]; then
                failmsg "--${list,,}: unknown harness '$name' (known: ${TOOL_ORDER[*]})"
                exit 2
            fi
        done
    done

    if ((EUID == 0)); then
        if ((DRY_RUN && !CHECK_ONLY && !RESTORE && !RESTORE_LIST)); then
            info "Preview only. An interactive root install offers to create a regular sudo user."
            info "Run the preview as that user to inspect their agent installation plan."
            setup_tailscale
            return $?
        fi
        setup_install_user "${original_args[@]}"
        return $?
    fi

    # Reversibility has to work offline and without curl, so it is handled
    # before any network/tooling preconditions (and before the banner, which is
    # about installing).
    if [ "$RESTORE_LIST" -eq 1 ]; then
        restore_list
        exit 0
    fi
    if [ "$RESTORE" -eq 1 ]; then
        restore_run "$RESTORE_RUN"
        exit $?
    fi

    # Collect choices before creating files, requesting sudo or changing SSH.
    if [ "$NO_INPUT" -eq 1 ] || [ "$CHECK_ONLY" -eq 1 ]; then
        INTERACTIVE=0
    elif [ "$BACKEND_SET" -eq 0 ] && is_tty; then
        INTERACTIVE=1
    fi
    if [ "$CHECK_ONLY" -eq 0 ]; then show_lockdown_notice; fi
    if [ "$INTERACTIVE" -eq 1 ]; then choose_install; fi

    printf '%s\n' "${C_BOLD}agent harness installer${C_RESET} — Tailscale first, then user-space agents"
    info "host:    $(uname -s) $(uname -m) — $(os_pretty)"
    info "user:    $(id -un) (uid $(id -u), shell ${SHELL:-unknown})"
    info "node:    $(node_or_missing)"
    info "npm:     $(npm -v 2>/dev/null || echo missing)"
    ensure_log_dir
    info "log dir: $LOG_DIR"

    if [ "$CHECK_ONLY" -eq 0 ] && ! have curl && ! have wget; then
        failmsg "need curl or wget"
        exit 2
    fi

    if { [ "$CHECK_ONLY" -eq 0 ] || [ "$TAILSCALE" -eq 1 ]; } && ! setup_tailscale; then
        failmsg "Server protection was not verified. Keep this session open and review the error above."
        exit 1
    fi

    [ "$CHECK_ONLY" -eq 1 ] || section "5/5  Selected harnesses and tweaks"
    # Headless/sane defaults for every child process.
    export CI=1
    export DEBIAN_FRONTEND=noninteractive
    export CODEX_NON_INTERACTIVE=1     # codex installer: skip "Start now?"
    export npm_config_yes=true
    export npm_config_fund=false
    export npm_config_audit=false

    # --check is read-only: do not create ~/.local/bin for it.
    if (( !CHECK_ONLY && !DRY_RUN )); then ensure_bin_dir; fi
    refresh_path

    if [ "$INTERACTIVE" -eq 1 ] && [ "$CHECK_ONLY" -eq 0 ]; then
        prepare_backend
        refresh_path
    fi
    info "backend: $BACKEND"
    if [ "$UPGRADE" -eq 1 ]; then
        info "upgrade: re-run installers / re-resolve @latest"
    fi

    local tool bin rc failures=0 node_failed=0
    if [ "$CHECK_ONLY" -eq 0 ] && ! prepare_node; then
        failmsg "Could not prepare Node.js and npm. Check network access or install Node.js 24 LTS and retry."
        node_failed=1
    fi
    if ((INTERACTIVE)); then detect_installed; fi
    for tool in "${TOOL_ORDER[@]}"; do
        if ! is_selected "$tool"; then
            STATUS[$tool]="skipped"
            continue
        fi

        bin=${TOOL_BIN[$tool]}
        section "${TOOL_LABEL[$tool]}"

        if ((node_failed)) && [[ $tool == pi || $tool == gemini ]]; then
            failmsg "Skipping $tool because Node.js setup failed."
            STATUS[$tool]="failed"
            failures=$((failures + 1))
            continue
        fi

        if installed_ok "$tool"; then
            # --check never upgrades: an installed, runnable tool is simply ok.
            if [ "$UPGRADE" -eq 0 ] || [ "$CHECK_ONLY" -eq 1 ]; then
                VERSION[$tool]=$(verify_bin "$(resolve_cmd "$tool")" || printf 'installed')
                ok "$bin — ${VERSION[$tool]} (already installed; --upgrade to refresh)"
                STATUS[$tool]="ok"
                continue
            fi
            if [ "$BACKEND" = "mise" ]; then
                info "upgrading: re-resolving @latest through mise"
            else
                info "upgrading: re-running the upstream installer"
            fi
        elif have "$bin"; then
            warn "$bin exists at $(command -v "$bin") but does not answer --version; reinstalling"
        else
            info "not installed"
        fi

        if [ "$CHECK_ONLY" -eq 1 ]; then
            failmsg "$bin is missing (--check: not installing)"
            STATUS[$tool]="failed"
            failures=$((failures + 1))
            continue
        fi

        if [ "$DRY_RUN" -eq 1 ]; then
            if [ "$BACKEND" = "mise" ]; then
                info "would run: mise use -g ${MISE_SPEC[$tool]}@latest"
            else
                info "would run install_${tool}"
            fi
            STATUS[$tool]="planned"
            continue
        fi

        # Clear leftovers from an older npm/git install of the same tool.
        prune_dangling "$HOME/.local/bin/$bin"
        prune_dangling "$HOME/bin/$bin"

        backend_install "$tool"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            STATUS[$tool]="failed"
            failures=$((failures + 1))
            continue
        fi

        hash -r 2>/dev/null || true
        refresh_path
        if installed_ok "$tool"; then
            VERSION[$tool]=$(verify_bin "$(resolve_cmd "$tool")" || printf 'installed')
            ok "$bin — ${VERSION[$tool]}  [${METHOD[$tool]:-installed}]"
            STATUS[$tool]="ok"
        else
            failmsg "installer reported success but $bin is not runnable"
            failmsg "debug: command -v $bin; echo \$PATH; ls -l \$HOME/.local/bin"
            STATUS[$tool]="failed"
            failures=$((failures + 1))
        fi
    done

    hash -r 2>/dev/null || true

    print_summary
    print_locations

    if [ "$CHECK_ONLY" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
        print_auth_guide
    fi

    if [ "$FIX_PATH" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
        section "Persisting PATH"
        persist_path
    fi

    if [ "$CHECK_ONLY" -eq 0 ]; then
        print_upgrade_hint
    fi

    if [ "$DRY_RUN" -eq 0 ] && [ "$CHECK_ONLY" -eq 0 ]; then
        section "Reversibility"
        info "backups:   $BACKUP_DIR"
        info "manifest:  $MANIFEST"
        info "undo last: ./install-agent-harnesses.sh --restore"
        info "see all:   ./install-agent-harnesses.sh --restore-list"
    fi

    section "Result"
    if [ "$failures" -gt 0 ]; then
        failmsg "$failures harness(es) failed — see $LOG_DIR"
        exit 1
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        ok "dry run complete — nothing was installed"
    else
        ok "all requested harnesses are installed and runnable"
    fi
}

main "$@"
