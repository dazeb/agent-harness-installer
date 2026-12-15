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
# Exercise the normal user installation path. Test root provisioning with stubs.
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
    printf 'gate: run as a regular user to test the agent installation path\n' >&2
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

begin "root account creation requires consent and preserves installer arguments"
mkdir -p "$WORK/accounts"
sed '$d' "$SCRIPT" >"$WORK/accounts/functions"
cat >"$WORK/accounts/runuser" <<'STUBEOF'
#!/bin/bash
[[ $1 == -u && $2 == testdev && $3 == -- && $4 == env && $5 == -i &&
   $6 == HOME=/home/testdev && ${@: -2:1} == --only && ${@: -1} == codex ]]
STUBEOF
chmod +x "$WORK/accounts/runuser"
if (
    # shellcheck disable=SC1090
    source "$WORK/accounts/functions"
    PATH="$WORK/accounts:$PATH"
    is_tty() { return 0; }
    have() { return 0; }
    id() { [ "$2" = root ]; }
    getent() { [ "$2" = sudo ]; }
    useradd() { echo "useradd $*" >>"$WORK/accounts/log"; }
    passwd() { echo "passwd $*" >>"$WORK/accounts/log"; }
    usermod() { echo "usermod $*" >>"$WORK/accounts/log"; }
    cd() { [ "$1" = /home/testdev ]; }
    (setup_install_user <<<n) && [ ! -e "$WORK/accounts/log" ] &&
        (setup_install_user --only codex <<<$'y\n-invalid\nroot\ntestdev') &&
        [ "$(cat "$WORK/accounts/log")" = 'useradd -m -d /home/testdev -s /bin/bash testdev
passwd testdev
usermod -aG sudo testdev' ]
) >"$WORK/accounts/output" 2>&1; then
    pass "decline changed nothing, invalid and existing names rejected, new user resumed setup"
else
    bad "unexpected account provisioning flow" "$WORK/accounts/output"
fi

begin "key-only servers can authorize a new account without root keys"
if (
    # shellcheck disable=SC1090
    source "$WORK/accounts/functions"
    export HOME="$WORK/accounts/home"
    mkdir -p "$HOME/.ssh"
    ssh-keygen -q -t ed25519 -N '' -f "$WORK/accounts/client" || exit 1
    pub=$(cat "$WORK/accounts/client.pub")
    ! authorize_first_key <<<'invalid key' &&
        ! authorize_first_key <<<"$pub"$'\nn' &&
        [ ! -e "$HOME/.ssh/authorized_keys" ] &&
        authorize_first_key <<<"$pub"$'\ny' &&
        [ "$(cut -d' ' -f1,2 "$WORK/accounts/client.pub")" = "$(cat "$HOME/.ssh/authorized_keys")" ]
) >"$WORK/accounts/key.log" 2>&1; then
    pass "only the confirmed public key was authorized"
else
    bad "first public key enrollment failed" "$WORK/accounts/key.log"
fi

begin "Node selection respects versions, npm, skips and preview mode"
if (
    # shellcheck disable=SC1090
    source <(sed '$d' "$SCRIPT")
    export ONLY SKIP DRY_RUN BACKEND
    node_version() { printf '%s' "$test_version"; }
    npm() { [ "$test_npm" = yes ] && echo 11; }
    install_vendor_node() { echo install >>"$WORK/node-calls"; test_version=24.0.0; test_npm=yes; }
    refresh_path() { return 0; }
    test_npm=yes
    test_version=20.0.0
    ONLY=gemini
    prepare_node || exit 1
    ONLY=gemini,pi
    SKIP=pi
    prepare_node || exit 1
    SKIP=""
    DRY_RUN=1
    prepare_node || exit 1
    DRY_RUN=0
    [ ! -e "$WORK/node-calls" ] || exit 1
    prepare_node && prepare_node || exit 1
    [ "$(wc -l <"$WORK/node-calls")" -eq 1 ] || exit 1
    test_npm=no
    ONLY=codex
    prepare_node && [ "$(wc -l <"$WORK/node-calls")" -eq 1 ] || exit 1
    ONLY=pi
    prepare_node && [ "$(wc -l <"$WORK/node-calls")" -eq 2 ] || exit 1
    test_version=""
    BACKEND=mise
    install_via_mise() {
        [ "$*" = "node 24" ] || return 1
        test_version=24.0.0
    }
    prepare_node && [ "$test_version" = 24.0.0 ]
) >"$WORK/node-selection.log" 2>&1; then
    pass "Gemini accepts Node 20, Pi upgrades it once, missing npm triggers setup"
else
    bad "unexpected Node setup" "$WORK/node-selection.log"
fi

begin "vendor Node setup rejects corrupt downloads and verifies the installed tools"
if (
    export HOME="$WORK/node-home"
    mkdir -p "$HOME"
    # shellcheck disable=SC1090
    source <(sed '$d' "$SCRIPT")
    uname() { echo x86_64; }
    dist=node-v24.1.0-linux-x64
    mkdir -p "$WORK/$dist/bin"
    printf '#!/bin/sh\necho v24.1.0\n' >"$WORK/$dist/bin/node"
    printf '#!/bin/sh\necho 11.0.0\n' >"$WORK/$dist/bin/npm"
    chmod +x "$WORK/$dist/bin/"*
    tar -czf "$WORK/$dist.tar.gz" -C "$WORK" "$dist" || exit 1
    (cd "$WORK" && sha256sum "$dist.tar.gz" >SHASUMS256.txt) || exit 1
    download() { cp "$WORK/${1##*/}" "$2"; }
    cp "$WORK/$dist.tar.gz" "$WORK/good.tar.gz"
    echo corrupt >>"$WORK/$dist.tar.gz"
    ! install_vendor_node && [ ! -e "$NODE_HOME" ] || exit 1
    mv "$WORK/good.tar.gz" "$WORK/$dist.tar.gz"
    install_vendor_node && refresh_path && node_ready 24.0.0 &&
        [ "$(command -v node)" = "$NODE_HOME/bin/node" ] &&
        [ "$(command -v npm)" = "$NODE_HOME/bin/npm" ]
) >"$WORK/node-vendor.log" 2>&1; then
    pass "verified checksum and user-local Node and npm"
else
    bad "vendor Node installation failed" "$WORK/node-vendor.log"
fi

# --- interactive picker -----------------------------------------------------
# The picker reads answers from stdin, so a pipe drives it exactly like a human.
# The point of these checks: the prompt must explain both methods, detect what
# is already installed, honour the choice, and never install during a dry run.

begin "--interactive: quit leaves everything alone"
if ! printf 'q\n' | "${CLEAN[@]}" ./"$SCRIPT" --interactive --dry-run >"$WORK/pick-quit.log" 2>&1; then
    bad "quit path exited non-zero" "$WORK/pick-quit.log"
elif ! grep -q 'SERVER LOCKDOWN' "$WORK/pick-quit.log" ||
     ! grep -q 'PREVIEW ONLY' "$WORK/pick-quit.log" ||
     ! grep -q 'Only TCP 443' "$WORK/pick-quit.log"; then
    bad "missing lockdown or preview notice" "$WORK/pick-quit.log"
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

begin "checklist selects two agents and all three tweaks"
if ! printf 'n\n \033[B jjjjj j j \n' | "${CLEAN[@]}" ./"$SCRIPT" -i --dry-run >"$WORK/list.log" 2>&1 ||
    ! grep -q 'Select at least one harness' "$WORK/list.log" ||
    ! grep -q 'Selected: claude,codex$' "$WORK/list.log" ||
    [ "$(grep -c 'Selected tweak:' "$WORK/list.log")" -ne 3 ] ||
    [ "$(grep -c 'would run install_' "$WORK/list.log")" -ne 2 ]; then
    bad "checklist choices did not reach the plan" "$WORK/list.log"
else
    pass "empty selection blocked, arrow and space choices applied"
fi

begin "Codex-only plan omits Claude installation advice"
if printf 'n\033[B \n' | "${CLEAN[@]}" ./"$SCRIPT" -i --dry-run >"$WORK/codex-only.log" 2>&1 &&
    grep -q 'would run install_codex' "$WORK/codex-only.log" &&
    ! grep -q 'claude not resolvable' "$WORK/codex-only.log"; then
    pass "installation advice matches the selection"
else
    bad "unexpected Codex-only plan" "$WORK/codex-only.log"
fi

begin "closing the checklist cancels before server setup"
if ! "${CLEAN[@]}" ./"$SCRIPT" -i --only codex,pi --skip pi </dev/null >"$WORK/close.log" 2>&1 ||
    ! grep -q '1 of 6 selected' "$WORK/close.log" ||
    ! grep -q 'nothing was changed' "$WORK/close.log" ||
    grep -q 'SSH lockdown:' "$WORK/close.log"; then
    bad "unexpected selection or setup after EOF" "$WORK/close.log"
else
    pass "flags seed the checklist and EOF cancels"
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
elif grep -q 'Space toggle' "$WORK/noinput.log"; then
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
elif grep -q '1 Regular install' "$WORK/pick-flag.log"; then
    bad "method switch was offered despite --backend" "$WORK/pick-flag.log"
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

# Stand in for an enrolled server. Never run real privileged commands in CI.
SECURITY="$WORK/security"
mkdir -p "$SECURITY"
cat >"$SECURITY/tailscale" <<'STUBEOF'
#!/bin/sh
case "$1" in
    status) echo '"BackendState": "Running"' ;;
    ip) echo 100.64.0.1 ;;
    *) exit 1 ;;
esac
STUBEOF
cat >"$SECURITY/ip" <<'STUBEOF'
#!/bin/sh
echo '1: tailscale0 inet 100.64.0.1/32'
STUBEOF
cat >"$SECURITY/systemctl" <<'STUBEOF'
#!/bin/sh
test -z "$AH_UNLOCKED"
STUBEOF
cat >"$SECURITY/sudo" <<'STUBEOF'
#!/bin/sh
case "$*" in
    '-n sshd -T') echo 'port 22
pubkeyauthentication yes
passwordauthentication no
kbdinteractiveauthentication no
authenticationmethods publickey' ;;
    '-n ss -H -ltnp sport = :443') echo "LISTEN 0 4096 *:443 *:* users:((\"${AH_LISTENER:-caddy}\",pid=42,fd=3))" ;;
    '-n nft -sy list table inet ah_ssh')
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
        iifname "tailscale0" tcp dport 22 accept
    }
    chain forward {
        type filter hook forward priority -10; policy accept;
        ct status dnat ct state new drop
    }
}
RULES
        [ -z "$AH_EXTRA_PORT" ] || echo 'tcp dport 8080 accept' ;;
    *) exit 1 ;;
esac
STUBEOF
chmod +x "$SECURITY"/*

begin "unattended installs stop before agent downloads on an unlocked server"
if env -i "HOME=$WORK/home" "PATH=$SECURITY:$CURLSTUB:/usr/bin:/bin" AH_UNLOCKED=1 \
    ./"$SCRIPT" --no-input --only claude >"$WORK/unlocked.log" 2>&1 ||
    ! grep -q 'SSH lockdown requires interactive setup' "$WORK/unlocked.log" ||
    [ -s "$WORK/curl.log" ]; then
    bad "missing security gate" "$WORK/unlocked.log"
else
    pass "stopped without installing agents"
fi

begin "a non-Caddy listener on 443 or an extra firewall allow prevents a green check"
for scenario in AH_LISTENER=sshd AH_EXTRA_PORT=8080; do
    if env -i "HOME=$WORK/home" "PATH=$SECURITY:/usr/bin:/bin" "$scenario" \
        ./"$SCRIPT" --check --tailscale --skip claude,codex,opencode,gemini,amp,pi \
        >"$WORK/policy-check.log" 2>&1 || ! grep -q 'was not verified' "$WORK/policy-check.log"; then
        bad "unsafe policy accepted for $scenario" "$WORK/policy-check.log"
        break
    fi
done
if [ "$scenario" = AH_EXTRA_PORT=8080 ] && grep -q 'was not verified' "$WORK/policy-check.log"; then
    pass "port conflict and policy drift rejected"
fi

begin "Tailscale enrollment precedes confirmation and SSH lockdown"
if (
    # Load the same functions used by the one-line installer.
    # shellcheck disable=SC1090
    source <(sed '$d' "$SCRIPT")
    is_tty() { return 0; }
    PATH="$SECURITY:$PATH"
    export LOG_DIR=$WORK
    # Simulate a fresh install and a CLI waiting for browser approval.
    have() { [ "$1" != tailscale ] || [ -f "$WORK/installed" ]; }
    download() { [ "$1" = https://tailscale.com/install.sh ] && touch "$2"; }
    tailscale() {
        case "$1" in
            status) [ -f "$WORK/enrolled" ] && echo '"BackendState": "Running"' ;;
            ip) echo 100.64.0.1 ;;
        esac
    }
    sudo() {
        case "$*" in
            '-v'|'-n ss -H -ltnp sport = :443'|'test -x /usr/sbin/nft') return 0 ;;
            "sh $WORK/tailscale.sh") touch "$WORK/installed" ;;
            'systemctl enable --now tailscaled') [ -f "$WORK/installed" ] && touch "$WORK/daemon" ;;
            'tailscale up')
                [ -f "$WORK/daemon" ] || return 1
                echo 'https://tailscale.com/help' >&2
                printf 'To authenticate, visit:\n\n\thttps://login.tailscale.com/a/TESTLINK\n' >&2
                for _ in {1..100}; do
                    if grep -q 'https://login.tailscale.com/a/TESTLINK' "$WORK/enroll.log"; then
                        touch "$WORK/enrolled"
                        return 0
                    fi
                    sleep 0.1
                done
                return 1 ;;
            '-n sshd -T') [ -f "$WORK/enrolled" ] && echo 'port 2222' ;;
            *) return 1 ;;
        esac
    }
    verify_key_login() { [ "$2" = 2222 ]; }
    disable_ssh_passwords() { [ -f "$WORK/locked" ] && touch "$WORK/key-only"; }
    ssh_guard_active() { return 1; }
    install_ssh_guard() { [ "$1" = 2222 ] && touch "$WORK/locked"; }
    ! setup_tailscale <<<n && [ -f "$WORK/enrolled" ] && [ ! -f "$WORK/locked" ] &&
        setup_tailscale <<<y && [ -f "$WORK/key-only" ] &&
        [ "$(grep -c 'starting login: sudo tailscale up' "$WORK/enroll.log")" -eq 1 ] &&
        ! grep -q 'https://tailscale.com/help' "$WORK/enroll.log"
) >"$WORK/enroll.log" 2>&1; then
    pass "fresh install showed the login link, waited for approval and skipped repeat login"
else
    bad "enrollment or confirmation failed" "$WORK/enroll.log"
fi

begin "key-only login requires the correct destination and authorized fingerprint"
if (
    # shellcheck disable=SC1090
    source <(sed '$d' "$SCRIPT")
    export HOME="$WORK/keyhome"
    mkdir -p "$HOME/.ssh" || exit 1
    ssh-keygen -q -t ed25519 -N '' -f "$WORK/client" || exit 1
    fp=$(ssh-keygen -lf "$WORK/client.pub" | awk '{print $2}')
    # Simulate the remote command at the point where the user confirms it.
    ask_yes_no() {
        cat "$WORK/client.pub" >"$HOME/.ssh/authorized_keys"
        echo "100.64.0.2 45678 $test_ip 22 $test_fp" >"${CLEANUP_FILES[-1]}"
    }
    test_ip=192.0.2.1
    test_fp=$fp
    ! verify_key_login 100.64.0.1 22 "" || exit 1
    test_ip=100.64.0.1
    test_fp=SHA256:wrong
    ! verify_key_login 100.64.0.1 22 "" || exit 1
    rm "$HOME/.ssh/authorized_keys"
    test_fp=$fp
    verify_key_login 100.64.0.1 22 "" && verify_key_login 100.64.0.1 22 ""
) >"$WORK/keys.log" 2>&1 && grep -q "New public key authorized: SHA256:" "$WORK/keys.log" &&
    grep -q "Already authorized: SHA256:" "$WORK/keys.log"; then
    pass "rejected a wrong address and key, reported both new and existing keys"
else
    bad "public-key verification failed" "$WORK/keys.log"
fi

begin "invalid OpenSSH policy is removed before service reload"
if (
    # shellcheck disable=SC1090
    source <(sed '$d' "$SCRIPT")
    systemctl() { return 0; }
    sudo() {
        case "$1 $2" in
            'sh -C') cat >"$WORK/policy" ;;
            'sshd -t') return 0 ;;
            'sshd -T') echo 'passwordauthentication yes' ;;
            'rm -f') rm "$WORK/policy" ;;
            'systemctl reload') [ ! -f "$WORK/policy" ] && touch "$WORK/restored" ;;
            *) return 1 ;;
        esac
    }
    ! disable_ssh_passwords && [ -f "$WORK/restored" ]
) >"$WORK/rollback.log" 2>&1; then
    pass "ineffective policy rolled back"
else
    bad "OpenSSH rollback failed" "$WORK/rollback.log"
fi

begin "--check --tailscale verifies the active SSH guard"
if env -i "HOME=$WORK/home" "PATH=$SECURITY:/usr/bin:/bin" ./"$SCRIPT" --check --tailscale \
    --skip claude,codex,opencode,gemini,amp,pi >"$WORK/check-ts.log" 2>&1 &&
    grep -q 'New SSH connections require Tailscale' "$WORK/check-ts.log"; then
    pass "checked the tailnet and firewall without setup"
else
    bad "Tailscale status check failed" "$WORK/check-ts.log"
fi

begin "a stop signal kills the running installer and exits"
SH="$WORK/sighome"
mkdir -p "$SH"
env -i "HOME=$SH" "TMPDIR=$WORK" "PATH=$SECURITY:$CURLSTUB:/usr/bin:/bin" "SHELL=/bin/bash" "AH_STUB_SLEEP=47" \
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
env -i "HOME=$MH" "PATH=$SECURITY:$MS:/usr/bin:/bin" "SHELL=/bin/bash" \
    ./"$SCRIPT" --no-input --backend mise --only amp >"$WORK/mise-hint.log" 2>&1
if grep -q 'minimum_release_age' "$WORK/mise-hint.log" && grep -q -- '--backend vendor --only amp' "$WORK/mise-hint.log"; then
    pass "explains the cause and both ways out"
else
    bad "no hint after a 'no versions found' failure" "$WORK/mise-hint.log"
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
