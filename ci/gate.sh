#!/usr/bin/env bash
# ci/gate.sh — the CI gate, runnable anywhere.
#
#   ci/gate.sh [REPO_DIR]
#
# Same assertions as .github/workflows/ci.yml, in the same order, with no
# dependency on GitHub Actions and no dependency on `make`. Exit 0 means every
# check passed. It is the payload both of the workflow and of ci/run-gate.sh,
# so a green run here is a green run there.
#
# Must run as a non-root user: install-agent-harnesses.sh refuses root by
# design, and one of the checks asserts exactly that.
set -uo pipefail

ROOT=$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd) || exit 1
cd "$ROOT" || exit 1

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

FAILED=0
STEP=0
SCRIPT=install-agent-harnesses.sh

pass()  { printf '  ok    %s\n' "$1"; }
begin() { STEP=$((STEP + 1)); printf '\n[%d] %s\n' "$STEP" "$1"; }
bad() {
    printf '  FAIL  %s\n' "$1" >&2
    if [ -s "$2" ]; then tail -n 15 "$2" | sed 's/^/        | /' >&2; fi
    FAILED=$((FAILED + 1))
}

if [ "$(id -u)" -eq 0 ]; then
    printf 'gate: run as a normal user, not root (the installer refuses root)\n' >&2
    exit 2
fi

begin "bash -n $SCRIPT"
if bash -n "$SCRIPT" 2>"$WORK/syntax.log"; then
    pass "parses"
else
    bad "syntax error" "$WORK/syntax.log"
fi

begin "shellcheck --severity=warning"
if [ "${AH_GATE_SKIP_SHELLCHECK:-0}" = "1" ]; then
    pass "skipped (AH_GATE_SKIP_SHELLCHECK=1)"
elif ! command -v shellcheck >/dev/null 2>&1; then
    printf '  FAIL  shellcheck is not installed (apt install shellcheck)\n' >&2
    printf '        set AH_GATE_SKIP_SHELLCHECK=1 to run the rest anyway\n' >&2
    FAILED=$((FAILED + 1))
elif shellcheck --severity=warning --format=gcc "$SCRIPT" ci/gate.sh ci/run-gate.sh >"$WORK/shellcheck.log" 2>&1; then
    pass "no warnings"
else
    bad "shellcheck findings" "$WORK/shellcheck.log"
fi

begin "--help documents --backend"
if ./"$SCRIPT" --help >"$WORK/help.log" 2>&1 && grep -q -- '--backend' "$WORK/help.log"; then
    pass "--backend listed"
else
    bad "--help is missing --backend or failed" "$WORK/help.log"
fi

# Both dry runs must complete without touching the network or installing.
# They run in a scrubbed environment (empty HOME, PATH without ~/.local/bin), so
# the plan is the same whether the gate runs on a bare container or on a box
# where every harness is already installed.
CLEAN=(env -i "HOME=$WORK/home" "PATH=/usr/bin:/bin" "SHELL=/bin/bash" "TERM=dumb")

begin "--dry-run --backend vendor"
if ! "${CLEAN[@]}" ./"$SCRIPT" --dry-run >"$WORK/dry-vendor.log" 2>&1; then
    bad "dry run exited non-zero" "$WORK/dry-vendor.log"
elif ! grep -q 'backend: vendor' "$WORK/dry-vendor.log"; then
    bad "header does not report backend: vendor" "$WORK/dry-vendor.log"
elif ! grep -q 'dry run complete' "$WORK/dry-vendor.log"; then
    bad "no 'dry run complete' marker" "$WORK/dry-vendor.log"
elif ! grep -q 'would run install_claude' "$WORK/dry-vendor.log"; then
    bad "vendor plan did not plan the vendor installer" "$WORK/dry-vendor.log"
elif grep -q 'mise use -g' "$WORK/dry-vendor.log"; then
    bad "vendor backend planned a mise call" "$WORK/dry-vendor.log"
else
    pass "planned the vendor installers, nothing installed"
fi

begin "--dry-run --backend mise (no mise required)"
if ! "${CLEAN[@]}" ./"$SCRIPT" --dry-run --backend mise >"$WORK/dry-mise.log" 2>&1; then
    bad "dry run exited non-zero without mise installed" "$WORK/dry-mise.log"
elif ! grep -q 'backend: mise' "$WORK/dry-mise.log"; then
    bad "header does not report backend: mise" "$WORK/dry-mise.log"
elif ! grep -q 'dry run complete' "$WORK/dry-mise.log"; then
    bad "no 'dry run complete' marker" "$WORK/dry-mise.log"
elif [ "$(grep -c 'would run: mise use -g' "$WORK/dry-mise.log")" -ne 6 ]; then
    bad "expected 6 mise plans, got $(grep -c 'would run: mise use -g' "$WORK/dry-mise.log")" "$WORK/dry-mise.log"
elif ! grep -q 'mise use -g npm:@ampcode/cli@latest' "$WORK/dry-mise.log"; then
    bad "amp is not pinned to the npm spec" "$WORK/dry-mise.log"
else
    pass "planned 6 mise specs (amp via npm), nothing installed"
fi

# --- interactive picker -----------------------------------------------------
# The picker reads answers from stdin, so a pipe drives it exactly like a human.
# The point of these checks: the prompt must explain both methods, detect what
# is already installed, honour the choice, and never install during a dry run.

begin "--interactive: quit leaves everything alone"
if ! printf 'q\n' | "${CLEAN[@]}" ./"$SCRIPT" --interactive --dry-run >"$WORK/pick-quit.log" 2>&1; then
    bad "quit path exited non-zero" "$WORK/pick-quit.log"
elif ! grep -q 'nothing was changed' "$WORK/pick-quit.log"; then
    bad "no 'nothing was changed' marker" "$WORK/pick-quit.log"
elif grep -q 'would run' "$WORK/pick-quit.log"; then
    bad "quit path still planned work" "$WORK/pick-quit.log"
elif ! grep -q 'Regular install' "$WORK/pick-quit.log" ||
     ! grep -q 'mise upgrade' "$WORK/pick-quit.log"; then
    bad "picker does not explain both methods" "$WORK/pick-quit.log"
else
    pass "explained both methods, exited without a plan"
fi

begin "--interactive: choice 1 = vendor plan"
if ! printf '1\n' | "${CLEAN[@]}" ./"$SCRIPT" --interactive --dry-run >"$WORK/pick-vendor.log" 2>&1; then
    bad "vendor choice exited non-zero" "$WORK/pick-vendor.log"
elif [ "$(grep -c 'would run install_' "$WORK/pick-vendor.log")" -ne 6 ]; then
    bad "expected 6 vendor plans" "$WORK/pick-vendor.log"
elif grep -q 'would run: mise use -g' "$WORK/pick-vendor.log"; then
    bad "vendor choice planned a mise call" "$WORK/pick-vendor.log"
elif ! grep -q 'claude .*\.local/bin/claude' "$WORK/pick-vendor.log"; then
    bad "claude executable location is not shown" "$WORK/pick-vendor.log"
else
    pass "6 vendor plans + claude location"
fi

# A stub mise on PATH: the picker must not try to bootstrap it, and the plan
# must be mise's, including the one-command upgrade hint.
STUB="$WORK/stub"
mkdir -p "$STUB"
cat >"$STUB/mise" <<'STUBEOF'
#!/bin/sh
case "$1" in
    --version) printf '2026.10.0 linux-x64\n' ;;
    which)     exit 1 ;;
    *)         exit 0 ;;
esac
STUBEOF
chmod +x "$STUB/mise"

begin "--interactive: choice 2 = mise plan"
if ! printf '2\n' | env -i "HOME=$WORK/home" "PATH=$STUB:/usr/bin:/bin" \
        "SHELL=/bin/bash" "TERM=dumb" ./"$SCRIPT" --interactive --dry-run \
        >"$WORK/pick-mise.log" 2>&1; then
    bad "mise choice exited non-zero" "$WORK/pick-mise.log"
elif ! grep -q 'method: mise' "$WORK/pick-mise.log"; then
    bad "picker did not switch to mise" "$WORK/pick-mise.log"
elif [ "$(grep -c 'would run: mise use -g' "$WORK/pick-mise.log")" -ne 6 ]; then
    bad "expected 6 mise plans" "$WORK/pick-mise.log"
elif ! grep -q 'mise upgrade' "$WORK/pick-mise.log"; then
    bad "mise upgrade command is not shown" "$WORK/pick-mise.log"
else
    pass "6 mise plans + upgrade command"
fi

begin "--no-input never prompts"
if ! printf '1\n' | "${CLEAN[@]}" ./"$SCRIPT" --no-input --dry-run >"$WORK/noinput.log" 2>&1; then
    bad "--no-input exited non-zero" "$WORK/noinput.log"
elif grep -q 'Choose 1' "$WORK/noinput.log"; then
    bad "--no-input still prompted" "$WORK/noinput.log"
elif ! grep -q 'backend: vendor' "$WORK/noinput.log"; then
    bad "--no-input did not keep the vendor default" "$WORK/noinput.log"
else
    pass "no prompt, vendor default kept"
fi

begin "--interactive + --backend: the flag wins over the menu"
if ! printf '1\n' | "${CLEAN[@]}" ./"$SCRIPT" --interactive --backend mise --dry-run \
        >"$WORK/pick-flag.log" 2>&1; then
    bad "exited non-zero" "$WORK/pick-flag.log"
elif grep -q 'Choose 1' "$WORK/pick-flag.log"; then
    bad "menu was shown even though --backend was given" "$WORK/pick-flag.log"
elif ! grep -q 'method: mise (from --backend)' "$WORK/pick-flag.log"; then
    bad "--backend mise was not honored" "$WORK/pick-flag.log"
elif ! grep -q 'would run: mise use -g claude@latest' "$WORK/pick-flag.log"; then
    bad "no mise plan after --backend mise" "$WORK/pick-flag.log"
else
    pass "no menu, mise plan kept"
fi

# --- reversibility ----------------------------------------------------------
# --fix-path edits ~/.profile, so it must copy it first and --restore must put
# the original bytes back.
begin "--fix-path backs up, --restore reverts"
RH="$WORK/rhome"
mkdir -p "$RH/bin"
printf '#!/bin/sh\nprintf "1.2.3 (Claude Code)\\n"\n' >"$RH/bin/claude"
chmod +x "$RH/bin/claude"
printf 'ORIGINAL\n' >"$RH/.profile"
if ! env -i "HOME=$RH" "PATH=$RH/bin:/usr/bin:/bin" "SHELL=/bin/bash" \
        ./"$SCRIPT" --check --fix-path --only claude --no-input >"$WORK/fixpath.log" 2>&1; then
    bad "--fix-path run failed" "$WORK/fixpath.log"
elif ! grep -q 'agent-harnesses PATH' "$RH/.profile"; then
    bad "PATH block was not added" "$WORK/fixpath.log"
elif ! grep -rqs '^ORIGINAL$' "$RH/.local/state/agent-harnesses/backups"; then
    bad "no backup of the original profile" "$WORK/fixpath.log"
elif ! env -i "HOME=$RH" "PATH=/usr/bin:/bin" ./"$SCRIPT" --restore >"$WORK/restore.log" 2>&1; then
    bad "--restore failed" "$WORK/restore.log"
elif [ "$(cat "$RH/.profile")" != "ORIGINAL" ]; then
    bad "--restore did not bring back the original profile" "$WORK/restore.log"
else
    pass "backed up, patched, restored byte-for-byte"
fi

# --- regressions found by the audit ------------------------------------------
# Stub curl: records every call; installers it "downloads" are tiny scripts.
CURLSTUB="$WORK/curlstub"
mkdir -p "$CURLSTUB"
cat >"$CURLSTUB/curl" <<STUBEOF
#!/bin/bash
echo "curl \$*" >>"$WORK/curl.log"
out=""
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && { out=\$2; shift; }; shift; done
printf '#!/bin/bash\necho \$\$ >"%s/inst.pid"\nsleep \${AH_STUB_SLEEP:-0}\n' "$WORK" >"\$out"
STUBEOF
chmod +x "$CURLSTUB/curl"

begin "--dry-run never bootstraps mise (picker: mise + yes)"
: >"$WORK/curl.log"
mkdir -p "$WORK/drhome"
if ! printf '2\ny\nn\n' | env -i "HOME=$WORK/drhome" "PATH=$CURLSTUB:/usr/bin:/bin" "SHELL=/bin/bash" \
        ./"$SCRIPT" --interactive --dry-run --only claude >"$WORK/dry-boot.log" 2>&1; then
    bad "dry run exited non-zero" "$WORK/dry-boot.log"
elif [ -s "$WORK/curl.log" ]; then
    bad "dry run downloaded something: $(head -n1 "$WORK/curl.log")" "$WORK/dry-boot.log"
elif [ -e "$WORK/drhome/.local/bin/mise" ]; then
    bad "dry run installed mise" "$WORK/dry-boot.log"
else
    pass "no download, no mise"
fi

begin "--check --upgrade reports an installed harness as ok"
CH="$WORK/chome"
mkdir -p "$CH/bin"
printf '#!/bin/sh\nprintf "9.9.9\\n"\n' >"$CH/bin/claude"
chmod +x "$CH/bin/claude"
if ! env -i "HOME=$CH" "PATH=$CH/bin:/usr/bin:/bin" "SHELL=/bin/bash" \
        ./"$SCRIPT" --check --upgrade --only claude --no-input >"$WORK/check-up.log" 2>&1; then
    bad "--check --upgrade failed for a working harness" "$WORK/check-up.log"
elif grep -q 'is missing' "$WORK/check-up.log"; then
    bad "reported a working harness as missing" "$WORK/check-up.log"
else
    pass "ok, nothing reinstalled"
fi

begin "--only/--skip reject a typo next to a valid name"
./"$SCRIPT" --only claude,clade >"$WORK/typo-only.log" 2>&1
rc1=$?
./"$SCRIPT" --skip gemni >"$WORK/typo-skip.log" 2>&1
rc2=$?
if [ "$rc1" -eq 2 ] && [ "$rc2" -eq 2 ]; then
    pass "both exit 2"
else
    bad "expected exit 2 twice, got $rc1 and $rc2" "$WORK/typo-only.log"
fi

begin "--restore saves a file it deletes (created-by-run files)"
RC="$WORK/rchome"
mkdir -p "$RC/bin"
cp "$RH/bin/claude" "$RC/bin/claude"
if ! env -i "HOME=$RC" "PATH=$RC/bin:/usr/bin:/bin" "SHELL=/bin/bash" \
        ./"$SCRIPT" --check --fix-path --only claude --no-input >"$WORK/rc-fix.log" 2>&1; then
    bad "--fix-path run failed" "$WORK/rc-fix.log"
else
    printf 'LATER_EDIT\n' >>"$RC/.profile"
    env -i "HOME=$RC" "PATH=/usr/bin:/bin" ./"$SCRIPT" --restore >"$WORK/rc-restore.log" 2>&1
    if [ -e "$RC/.profile" ]; then
        bad "created-by-run .profile was not removed" "$WORK/rc-restore.log"
    elif ! grep -rqs '^LATER_EDIT$' "$RC/.local/state/agent-harnesses/backups"; then
        bad "the deleted file's content was not saved first" "$WORK/rc-restore.log"
    else
        pass "removed, with its latest content saved under backups/"
    fi
fi

begin "a stop signal kills the running installer and exits"
SH="$WORK/sighome"
mkdir -p "$SH"
env -i "HOME=$SH" "TMPDIR=$WORK" "PATH=$CURLSTUB:/usr/bin:/bin" "SHELL=/bin/bash" "AH_STUB_SLEEP=47" \
    ./"$SCRIPT" --no-input --only claude >"$WORK/sig.log" 2>&1 &
SIGPID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -s "$WORK/inst.pid" ] && break
    sleep 0.5
done
INSTPID=$(cat "$WORK/inst.pid" 2>/dev/null || echo 0)
kill -TERM "$SIGPID" 2>/dev/null
GONE=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$SIGPID" 2>/dev/null || { GONE=1; break; }
    sleep 0.5
done
wait "$SIGPID" 2>/dev/null
if [ "$GONE" -eq 0 ]; then
    kill -KILL "$SIGPID" 2>/dev/null
    bad "installer script still running 5s after SIGTERM" "$WORK/sig.log"
elif [ "$INSTPID" -gt 0 ] && kill -0 "$INSTPID" 2>/dev/null; then
    kill -KILL -- "-$INSTPID" 2>/dev/null
    bad "the detached installer survived the signal" "$WORK/sig.log"
elif ls "$WORK"/claude-install.*.sh >/dev/null 2>&1; then
    bad "temp installer script was left behind" "$WORK/sig.log"
else
    pass "installer stopped, temp script removed"
fi

begin "mise \"no versions found\" gets an actionable hint"
MH="$WORK/mhome"
MS="$WORK/mstub"
mkdir -p "$MH" "$MS"
cat >"$MS/mise" <<'STUBEOF'
#!/bin/sh
case "$1" in
    --version) printf '2026.10.0 linux-x64\n' ;;
    use)       printf 'mise ERROR Failed to install x: no versions found for x\n'; exit 1 ;;
    *)         exit 0 ;;
esac
STUBEOF
chmod +x "$MS/mise"
env -i "HOME=$MH" "PATH=$MS:/usr/bin:/bin" "SHELL=/bin/bash" \
    ./"$SCRIPT" --no-input --backend mise --only amp >"$WORK/mise-hint.log" 2>&1
if grep -q 'minimum_release_age' "$WORK/mise-hint.log" && grep -q -- '--backend vendor --only amp' "$WORK/mise-hint.log"; then
    pass "explains the cause and both ways out"
else
    bad "no hint after a 'no versions found' failure" "$WORK/mise-hint.log"
fi

# --- tailscale step ---------------------------------------------------------
# Everything runs against stubs: sudo, tailscale, ufw, ss and curl are fakes that
# log into one shared file, so the order of events is checkable. PURE is a PATH of
# the system tools minus the five commands we fake, so "tailscale not installed"
# is true even on a box that has it.
TSB="$WORK/ts"
PURE="$TSB/pure"
mkdir -p "$PURE"
for f in /usr/bin/*; do
    case ${f##*/} in
        tailscale|tailscaled|ufw|sudo|ss|systemctl) ;;
        *) ln -s "$f" "$PURE/${f##*/}" ;;
    esac
done

# ts_stage NAME TS_STATE UFW_STATE [installed] — a fresh fake box in $TSB/NAME.
ts_stage() {
    local d="$TSB/$1" installed=${4:-}
    mkdir -p "$d/bin" "$d/later" "$d/home"
    printf '%s\n' "$2" >"$d/state"
    printf '%s\n' "$3" >"$d/ufwstate"
    : >"$d/calls.log"; : >"$d/rules"
    cat >"$d/bin/sudo" <<'STUBEOF'
#!/bin/bash
echo "sudo $*" >>"$STUB_DIR/calls.log"
if [ "${1:-}" = -n ]; then
    shift
    [ "${STUB_NOSUDO:-0}" = 1 ] && exit 1
fi
case ${1:-} in
    -v|true) [ "${STUB_NOSUDO:-0}" = 1 ] && exit 1; exit 0 ;;
esac
exec "$@"
STUBEOF
    cat >"$d/later/tailscale" <<'STUBEOF'
#!/bin/bash
case "${1:-}" in
    version) echo 1.99.0 ;;
    ip)      echo 100.64.0.7 ;;
    status)  printf '{\n  "BackendState": "%s",\n  "Self": {}\n}\n' "$(cat "$STUB_DIR/state")" ;;
    up)
        echo "tailscale up" >>"$STUB_DIR/calls.log"
        printf '\nTo authenticate, visit:\n\n\thttps://login.tailscale.com/a/TESTLINK123\n\n' >&2
        sleep "${STUB_UP_SLEEP:-2}"
        echo Running >"$STUB_DIR/state"
        echo "tailscale up done" >>"$STUB_DIR/calls.log"
        ;;
esac
STUBEOF
    cat >"$d/bin/ufw" <<'STUBEOF'
#!/bin/bash
case "${1:-}" in
    status)    echo "Status: $(cat "$STUB_DIR/ufwstate")" ;;
    show)      sed 's/^/ufw allow /' "$STUB_DIR/rules" ;;
    allow)     shift; echo "ufw allow $*" >>"$STUB_DIR/calls.log"; echo "$*" >>"$STUB_DIR/rules" ;;
    --force)   echo "ufw enable" >>"$STUB_DIR/calls.log"; echo active >"$STUB_DIR/ufwstate" ;;
esac
STUBEOF
    cat >"$d/bin/ss" <<'STUBEOF'
#!/bin/bash
echo 'LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=1,fd=3))'
STUBEOF
    # The fake install.sh "installs" the tailscale stub into the box.
    cat >"$d/bin/curl" <<STUBEOF
#!/bin/bash
echo "curl \$*" >>"$d/curl.log"
out=""
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && { out=\$2; shift; }; shift; done
printf '#!/bin/sh\ncp "%s/later/tailscale" "%s/bin/tailscale"\n' "$d" "$d" >"\$out"
STUBEOF
    chmod +x "$d/bin/"* "$d/later/tailscale"
    [ "$installed" = installed ] && cp "$d/later/tailscale" "$d/bin/tailscale"
    : >"$d/curl.log"
}

# ts_run NAME [extra env VAR=val ...] -- ARGS... — one run against that fake box.
ts_run() {
    local d="$TSB/$1" extra=(); shift
    while [ $# -gt 0 ] && [ "$1" != -- ]; do extra+=("$1"); shift; done
    shift
    env -i "HOME=$d/home" "TMPDIR=$d" "PATH=$d/bin:$PURE" "SHELL=/bin/bash" "TERM=dumb" \
        "STUB_DIR=$d" "${extra[@]}" ./"$SCRIPT" --skip claude,codex,opencode,gemini,amp,pi "$@"
}

begin "--tailscale --dry-run plans every step and runs nothing"
ts_stage dry NeedsLogin inactive
ts_run dry -- --dry-run --tailscale >"$WORK/ts-dry.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    bad "dry run exited $rc" "$WORK/ts-dry.log"
elif ! grep -q 'would install Tailscale' "$WORK/ts-dry.log" ||
     ! grep -q 'would run: sudo tailscale up' "$WORK/ts-dry.log" ||
     ! grep -q 'sudo ufw allow in on tailscale0' "$WORK/ts-dry.log"; then
    bad "plan is missing the install / login / firewall steps" "$WORK/ts-dry.log"
elif [ -s "$TSB/dry/calls.log" ] || [ -s "$TSB/dry/curl.log" ]; then
    bad "dry run executed something: $(head -n1 "$TSB/dry/calls.log" "$TSB/dry/curl.log")" "$WORK/ts-dry.log"
else
    pass "planned install + login link + ufw rules; no sudo, no download"
fi

begin "--tailscale: install, show the login link, firewall only after connected"
ts_stage full NeedsLogin active
ts_run full -- --no-input --tailscale >"$WORK/ts-full.log" 2>&1
rc=$?
up_done=$(grep -n '^tailscale up done$' "$TSB/full/calls.log" | head -n1 | cut -d: -f1)
first_fw=$(grep -n '^ufw allow' "$TSB/full/calls.log" | head -n1 | cut -d: -f1)
if [ "$rc" -ne 0 ]; then
    bad "exited $rc" "$WORK/ts-full.log"
elif ! grep -q 'https://login.tailscale.com/a/TESTLINK123' "$WORK/ts-full.log"; then
    bad "the login link was never shown to the user" "$WORK/ts-full.log"
elif [ ! -x "$TSB/full/bin/tailscale" ]; then
    bad "the installer was not run" "$WORK/ts-full.log"
elif [ -z "$up_done" ] || [ -z "$first_fw" ] || [ "$first_fw" -le "$up_done" ]; then
    bad "firewall rules were not applied after the connection (up done: ${up_done:-none}, first rule: ${first_fw:-none})" "$WORK/ts-full.log"
elif ! grep -q '^ufw allow in on tailscale0' "$TSB/full/calls.log" ||
     ! grep -q '^ufw allow 41641/udp' "$TSB/full/calls.log"; then
    bad "expected tailscale0 and 41641/udp rules" "$WORK/ts-full.log"
elif grep -q '^ufw enable' "$TSB/full/calls.log"; then
    bad "touched ufw's enabled state although it was already active" "$WORK/ts-full.log"
elif ! grep -q 'tailscale: connected as 100.64.0.7; ufw allows tailscale0' "$WORK/ts-full.log"; then
    bad "no success line" "$WORK/ts-full.log"
else
    pass "link shown, connected, then tailscale0 + 41641/udp opened"
fi

begin "--tailscale: already connected skips install and login"
ts_stage conn Running active installed
ts_run conn -- --no-input --tailscale >"$WORK/ts-conn.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    bad "exited $rc" "$WORK/ts-conn.log"
elif grep -q '^tailscale up$' "$TSB/conn/calls.log" || [ -s "$TSB/conn/curl.log" ]; then
    bad "re-ran the login or the installer on a connected box" "$WORK/ts-conn.log"
elif ! grep -q '^ufw allow in on tailscale0' "$TSB/conn/calls.log"; then
    bad "firewall rule was not (re)applied" "$WORK/ts-conn.log"
else
    pass "no install, no login, rules ensured"
fi

begin "--tailscale: an inactive ufw gets the rules but stays off (--no-input)"
ts_stage off Running inactive installed
ts_run off -- --no-input --tailscale >"$WORK/ts-off.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    bad "exited $rc" "$WORK/ts-off.log"
elif grep -q '^ufw enable' "$TSB/off/calls.log"; then
    bad "enabled a firewall nobody asked to enable" "$WORK/ts-off.log"
elif ! grep -q '^ufw allow in on tailscale0' "$TSB/off/calls.log"; then
    bad "rules were not stored for later" "$WORK/ts-off.log"
else
    pass "rules stored, ufw left off"
fi

begin "--tailscale: enabling ufw (picker: yes) opens SSH first"
ts_stage on Running inactive installed
printf '1\ny\ny\nn\n' | ts_run on -- --interactive >"$WORK/ts-on.log" 2>&1
rc=$?
ssh_line=$(grep -n '^ufw allow 2222/tcp' "$TSB/on/calls.log" | head -n1 | cut -d: -f1)
en_line=$(grep -n '^ufw enable' "$TSB/on/calls.log" | head -n1 | cut -d: -f1)
if [ "$rc" -ne 0 ]; then
    bad "exited $rc" "$WORK/ts-on.log"
elif [ -z "$ssh_line" ] || [ -z "$en_line" ] || [ "$ssh_line" -ge "$en_line" ]; then
    bad "sshd's port was not allowed before ufw was enabled (ssh: ${ssh_line:-none}, enable: ${en_line:-none})" "$WORK/ts-on.log"
else
    pass "2222/tcp allowed, then ufw enabled"
fi

begin "--tailscale without usable sudo explains the manual steps"
ts_stage nosudo NeedsLogin active
ts_run nosudo STUB_NOSUDO=1 -- --no-input --tailscale >"$WORK/ts-nosudo.log" 2>&1
rc=$?
if [ "$rc" -ne 1 ]; then
    bad "expected exit 1, got $rc" "$WORK/ts-nosudo.log"
elif ! grep -q 'sudo ufw allow in on tailscale0' "$WORK/ts-nosudo.log"; then
    bad "manual steps were not printed" "$WORK/ts-nosudo.log"
elif grep -q '^ufw ' "$TSB/nosudo/calls.log" || [ -s "$TSB/nosudo/curl.log" ]; then
    bad "changed something without sudo" "$WORK/ts-nosudo.log"
else
    pass "exit 1, nothing changed, commands printed"
fi

begin "--tailscale: login that never completes leaves the firewall alone"
ts_stage slow NeedsLogin active installed
ts_run slow AH_TAILSCALE_WAIT=4 STUB_UP_SLEEP=20 -- --no-input --tailscale >"$WORK/ts-slow.log" 2>&1
rc=$?
if [ "$rc" -ne 1 ]; then
    bad "expected exit 1 after the wait, got $rc" "$WORK/ts-slow.log"
elif ! grep -q 'TESTLINK123' "$WORK/ts-slow.log"; then
    bad "the link was not shown before giving up" "$WORK/ts-slow.log"
elif ! grep -q 'gave up waiting' "$WORK/ts-slow.log"; then
    bad "no timeout message" "$WORK/ts-slow.log"
elif grep -q '^ufw ' "$TSB/slow/calls.log"; then
    bad "opened the firewall without a connection" "$WORK/ts-slow.log"
else
    pass "timed out with exit 1; firewall untouched"
fi

begin "--check --tailscale is read-only"
ts_stage chk Running active installed
ts_run chk -- --check --tailscale >"$WORK/ts-chk.log" 2>&1
if grep -q '^ufw allow\|^ufw enable\|^tailscale up' "$TSB/chk/calls.log"; then
    bad "--check changed the system" "$WORK/ts-chk.log"
elif ! grep -q 'ufw rule for tailscale0' "$WORK/ts-chk.log"; then
    bad "no report" "$WORK/ts-chk.log"
else
    pass "reports state and rule, changes nothing"
fi

# Rejections: usage errors must exit 2, not install anything.
begin "unknown backend is rejected"
./"$SCRIPT" --backend not-a-backend >"$WORK/backend.log" 2>&1
rc=$?
if [ "$rc" -eq 2 ]; then
    pass "exit 2"
else
    bad "expected exit 2, got $rc" "$WORK/backend.log"
fi

begin "unknown tool is rejected"
./"$SCRIPT" --only not-a-tool >"$WORK/tool.log" 2>&1
rc=$?
if [ "$rc" -eq 2 ]; then
    pass "exit 2"
else
    bad "expected exit 2, got $rc" "$WORK/tool.log"
fi

begin "runs as a one-liner (curl | bash, bash -c \"\$(curl ...)\")"
H=$WORK/oneliner-home; mkdir -p "$H"
cat "$SCRIPT" | HOME=$H bash -s -- --help >"$WORK/pipe.log" 2>&1
rc1=$?
HOME=$H bash -c "$(cat "$SCRIPT")" bash --help >"$WORK/dashc.log" 2>&1
rc2=$?
cat "$SCRIPT" | HOME=$H bash -s -- --only not-a-tool >"$WORK/pipe2.log" 2>&1
rc3=$?
if [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] && grep -q -- '--no-input' "$WORK/dashc.log" &&
   [ "$rc3" -eq 2 ]; then
    pass "help works without a file on disk; bad flags exit 2 from a pipe"
else
    bad "pipe help rc=$rc1, -c help rc=$rc2, pipe bad-flag rc=$rc3 (want 0/0/2)" "$WORK/dashc.log"
fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then
    printf 'gate: PASS (%d checks)\n' "$STEP"
    exit 0
fi
printf 'gate: FAIL (%d of %d checks)\n' "$FAILED" "$STEP" >&2
exit 1
