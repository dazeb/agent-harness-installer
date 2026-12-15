<p align="center">
  <img src="assets/logo.png" alt="Agent Harness Installer — terminal harness icon" width="112" height="112">
</p>

<h1 align="center">Agent Harness Installer</h1>

<p align="center">
  <strong>Start with a clean VPS. Secure access before installing coding agents.</strong><br>
  Tailscale-only SSH · Public-key login · HTTPS on TCP 443 · Six coding agents to choose from
</p>

<p align="center">
  <a href="https://github.com/dazeb/agent-harness-installer/actions/workflows/ci.yml"><img src="https://github.com/dazeb/agent-harness-installer/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/dazeb/agent-harness-installer/commits/main"><img src="https://img.shields.io/github/checks-status/dazeb/agent-harness-installer/main" alt="Gate status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
</p>

## Dark October 2026

We call it **Dark October**. That month, the attacks came in such waves that they
seemed to be everywhere. It changed how we thought about the first few minutes
of a coding agent’s life on a fresh VPS.

Imagine asking your agent to start a preview while you make coffee. It binds to
`0.0.0.0:3000`. By the time you get back, a stranger scanning the internet could
have seen your unfinished app before you did.

That’s why this script exists. **Secure the server before the first agent runs.**
Put SSH behind Tailscale, require a key and keep previews private until you
choose to publish them through Caddy.

<p align="center">
  <a href="#before-you-start">Before you start</a> ·
  <a href="#install-in-one-command">Install</a> ·
  <a href="#verify-access">Verify access</a> ·
  <a href="#firewall-and-recovery">Recovery</a> ·
  <a href="#supported-agents">Agents</a> ·
  <a href="#usage">CLI reference</a>
</p>

> [!WARNING]
> **Use a freshly provisioned, dedicated Linux VPS.** This installer changes the firewall
> and SSH authentication for the whole machine, including other users. It can interrupt
> existing websites, databases, VPNs and published container ports. If the server already
> runs workloads you depend on, provision a separate VPS for your agents.

## Protection against attacks on coding agents

The firewall blocks direct access to development servers, dashboards and APIs,
even when an agent publishes a port through Docker’s usual port forwarding.
It also blocks public SSH connections and disables SSH password login.

| Traffic | After lockdown |
|---|---|
| Public websites | **TCP 443 only**, intended for Caddy HTTPS |
| SSH | Existing SSH port over **Tailscale only**, with a public key |
| Plain HTTP and HTTP/3 | TCP 80 and UDP 443 blocked |
| Other inbound apps | Blocked on public, LAN and Tailscale interfaces |
| Published containers | New connections through destination NAT blocked |
| Local and outbound traffic | Loopback, established connections and outbound requests remain available |

> [!IMPORTANT]
> **The firewall does not sandbox an agent.** Malicious instructions in a repository,
> webpage or tool response can still trick an agent into running commands, reading files
> or sending secrets out over HTTPS. An agent with administrator access can change the firewall.
> Anything you publish through Caddy on 443 remains reachable.

Keep production data, cloud administrator credentials and unrelated SSH keys off this VPS.
Give each agent only the tokens it needs. Keep command approvals enabled and review requests
for elevated privileges. Use a separate VPS for projects that should never share credentials.
The installer runs the selected tools under the same Linux account.

## Before you start

- **Server:** Start with a clean Linux image with systemd and OpenSSH. Use a regular
  account with sudo for setup. Check the [requirements](#requirements) for your agents.
- **Recovery:** Confirm you can use your VPS provider's console without SSH. Keep your
  original SSH session open until you have tested a second login after lockdown.
- **Client:** Connect your computer to Tailscale. Have a second terminal with a POSIX
  shell, `ssh`, `ssh-keygen` and `ssh-copy-id`. Your tailnet policy must allow the SSH port.
- **Websites:** Reserve TCP 443 for Caddy. You can leave it unused. Configure
  [Caddy, DNS and your provider firewall](#caddy-websites) separately.

### If your provider gives you root access

Run the same command below from an interactive root session. The installer asks
whether to create a regular account with sudo access. **No** is the default and
exits without changes. To use an existing account, log in as that user instead.

1. Choose **yes** and enter an unused username. The installer creates a Bash account
   with a home directory under `/home`. Enter its password at the system `passwd` prompt.
2. The installer adds the user to `sudo` or `wheel` and continues under that account
   with the same installer options. Root’s credentials and SSH keys stay behind.
3. If SSH passwords are already disabled, paste the **public** key from your client
   when prompted and compare fingerprints. Test the new login before closing root’s session.

The account remains if you quit setup later. Root provisioning requires `sudo`,
`runuser`, standard Linux account tools and a group configured for sudo access.
Preview, check, restore and unattended runs never create accounts.

## Install in one command

Run this in a terminal **on the VPS** as your regular user or from the initial root session. The command follows `main`.
To review the script or pin a revision first, [download or clone it](#download-or-clone).

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/dazeb/agent-harness-installer/main/install-agent-harnesses.sh)"
```

After any root account setup, the **Server lockdown** notice appears. Review what will become unreachable
and make sure you have console access. Press **q** to quit or **Enter** to continue
to the [startup checklist](#interactive-walkthrough). Continuing past the notice
does not authorize firewall changes. You confirm those after testing your SSH key.
All six agents start selected. Press **n** to clear them, move with **↑/↓**, then press
**Space** to select only what you need. **Enter** continues and **q** quits.
The security steps apply to every installation, even if you choose only one agent.

### What happens next

1. **Join your tailnet.** The installer installs Tailscale if needed, starts
   `tailscaled` and runs `sudo tailscale up` if the server is offline. Open the private
   sign-in link on your computer or phone, choose your tailnet and approve the VPS.
   The installer waits up to five minutes and verifies the Tailscale IP before touching
   SSH. Already connected servers skip sign-in.
2. **Check the ports.** The installer shows the server's Tailscale IP and SSH ports.
   It stops if SSH or another non-Caddy listener uses TCP 443.
3. **Test your SSH key.** Run the printed commands **on your computer**. They reuse or
   create an Ed25519 key pair. Compare the server fingerprint before accepting it.
   Only the public key is copied to the VPS. The installer checks a fresh connection
   to the Tailscale address and lists newly authorized and existing key fingerprints.
4. **Confirm lockdown.** Check that every administrator has a working key. Confirmation
   applies the IPv4 and IPv6 firewall and disables SSH password and keyboard-interactive
   authentication. Declining stops the process but leaves Tailscale and any copied key in place.
5. **Install the agents.** Selecting Gemini or Pi automatically provisions Node.js and npm
   if needed. The installer installs and verifies your selections, applies
   your tweaks and prints [sign-in instructions](#authentication-headless). Working tools
   are skipped unless you select upgrades.

## Verify access

**Keep the first terminal open.** From a second terminal on your computer, use the exact
SSH command printed by the installer. For example, replace the account, IP and port below
with your own values. This forces a new connection instead of reusing an existing session.

```bash
ssh -S none -o PreferredAuthentications=publickey -p 22 dev@100.64.0.10
```

Once connected, check the firewall and OpenSSH settings on the VPS.

```bash
sudo nft list table inet ah_ssh
sudo sshd -T | grep -E '^(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|authenticationmethods) '
```

In the OpenSSH output, look for `pubkeyauthentication yes`,
`passwordauthentication no`, `kbdinteractiveauthentication no` and `authenticationmethods publickey`.
If the new login fails, use the original session or [provider console](#firewall-and-recovery).
Close the original session only after the new login succeeds.

To check the managed policy and installed agents together, run the following from a local
copy on the VPS. Substitute your selected agent names.

```bash
./install-agent-harnesses.sh --check --tailscale --only claude,codex
```

## Interactive walkthrough

Run `./install-agent-harnesses.sh -i --dry-run` to try the checklist safely.
All six harnesses start selected by default. The three optional tweaks start off.
The highlighted row follows your cursor. Filled circles show which options are enabled.
This example selects Claude and Codex and adds their directories to your login PATH.

```text
   Agent Harness   PREVIEW
  ────────────────────────────────────────────────────────────────
  Public     HTTPS on TCP 443 only    Caddy
  Private    SSH over Tailscale       Keys only
  Other inbound services will be blocked.

  Harnesses   2 of 6 selected
   ❯ ◉ Claude Code                                    Anthropic
     ◉ Codex CLI                                         OpenAI
     ○ OpenCode                                         Anomaly
     ○ Gemini CLI                                        Google
     ○ Amp CLI                                      Sourcegraph
     ○ Pi                                        Earendil Works
  Tweaks
     ◉ Update login PATH (back up profiles)
     ○ Upgrade installed agents
     ○ Show install logs
  Method   [*] 1 Regular install    [ ] 2 mise
  Vendor installers or managed versions with mise upgrade
  ────────────────────────────────────────────────────────────────
  ↑↓ or j/k move    Space toggle    a all    n none
  Enter continue   q quit
```

The checklist uses Bash and adapts to the terminal size. Run
`NO_COLOR=1 ./install-agent-harnesses.sh -i --dry-run` for a monochrome preview.
Terminals without UTF-8 use ASCII markers. Piped output uses plain text.

Use **↑/↓** or **j/k** to move and **Space** to toggle a row. **a** and **n** change
only the harnesses. Select at least one. Press **1** for vendor installers or **2** for
mise. If mise is missing, the installer offers to install it after securing SSH.

**Enter** accepts the selection. **q** or **Ctrl-D** cancels before setup.
`--only`, `--skip`, `--upgrade`, `--fix-path` and `--verbose` set the initial choices.
`--backend` skips the automatic picker. Pair it with `-i` to edit the other choices while
keeping the method fixed. `--no-input` and `--check` bypass the checklist.

## What it installs

| Required server package | Purpose | Installation |
|---|---|---|
| Tailscale | Connect the server to your tailnet before installing agents | [Official Linux installer](https://tailscale.com/install.sh) |
| nftables | Limit public traffic to HTTPS and restrict SSH to `tailscale0` | Existing package or `apt-get install -y nftables` |

`--only` and `--skip` select agents. Both backends require the server setup.
Run interactively once before using unattended commands. Without a terminal or with
`--no-input`, the installer requires an enrolled server, an active and enabled guard, key-only OpenSSH settings,
and non-interactive sudo access to inspect OpenSSH and nftables. It stops if verification fails.
`--dry-run` previews setup, `--check` checks agents only, and restore commands affect user files only.
Use `--check --tailscale` to inspect the tailnet connection, firewall and OpenSSH settings without changes.
The existing `--tailscale` flag remains accepted on installs. Tailscale now runs first by default.
Set `AH_TAILSCALE_WAIT` to change the 300-second login timeout.

### Automatic Node.js setup

Select **Gemini CLI** or **Pi** in the checklist or use `--only gemini,pi`.
The installer reuses working Node.js and npm when they meet the requirements.
Gemini needs Node.js 20 or newer. Pi needs 22.19 or newer, so that minimum applies
when you select both. If necessary, setup installs **Node.js 24 LTS with npm** once
before running the agent installers.

- **Vendor** downloads the official Linux x64 or ARM64 archive from nodejs.org,
  verifies its SHA-256 checksum and extracts it to `~/.local/share/agent-harnesses/node`.
  System packages stay untouched. Select **Update login PATH** or use `--fix-path`
  to make the runtime available in new login shells.
- **mise** runs `mise use -g node@24` after backing up your global mise configuration.
  A project-specific version can override the global setting. Run from your home
  directory if the selected version is unavailable.

`--dry-run` previews setup. `--check` and selections that exclude both agents
never install Node.js.

### Supported agents

| Harness | Command | Vendor | Primary installer | Fallback | Binary lands in |
|---|---|---|---|---|---|
| Claude Code | `claude` | Anthropic | `claude.ai/install.sh` | `@anthropic-ai/claude-code` (npm) | `~/.local/bin/claude` |
| Codex CLI | `codex` | OpenAI | `chatgpt.com/codex/install.sh` | `@openai/codex` (npm) | `~/.local/bin/codex` |
| OpenCode | `opencode` | Anomaly | `opencode.ai/install --no-modify-path` | `opencode-ai` (npm) | `~/.opencode/bin` + symlink |
| Gemini CLI | `gemini` | Google | npm `@google/gemini-cli` | `brew install gemini-cli` | npm global prefix |
| Amp | `amp` | Sourcegraph | `ampcode.com/install.sh` | `@sourcegraph/amp` (npm) | `~/.amp/bin` + symlink |
| Pi | `pi` | Earendil Works | `pi.dev/install.sh` | `@earendil-works/pi-coding-agent` (npm) | `~/.pi/agent` + symlink |

With the vendor backend, native installers are preferred where available; their npm fallback is
used when the installer fails. Gemini starts with npm and can fall back to Homebrew. Already-installed detection uses `--version`. Post-install verification tries `--version`,
`-v`, then `--help`, with time limits on those probes. Installer success alone is not enough.

Passing `--backend mise` swaps the whole table for [mise](https://mise.jdx.dev/) specs instead (see
[Version management](#version-management-vendor-installers-or-mise)).

## Caddy websites

Run Caddy on the host and proxy to apps listening on loopback. Point the website DNS
records at this server and allow inbound TCP 443 at your provider. The installer does
not install Caddy, configure DNS or edit provider firewalls. It checks the current listener.
The firewall filters by port, so a different program that binds 443 later can still be public.

Use `https://` links directly. With TCP 80 blocked, visitors cannot use HTTP redirects
and certificate issuance cannot use HTTP-01. Caddy can use the
[TLS-ALPN challenge](https://caddyserver.com/docs/automatic-https#tls-alpn-challenge)
on TCP 443 when it receives TLS traffic directly, or a configured DNS challenge.
HTTP/3 uses UDP 443 and is blocked. HTTPS over TCP remains available.

## Firewall and recovery

The systemd unit `ah-ssh.service` loads `/etc/ah-ssh.nft` into the dedicated
`inet ah_ssh` table at boot. It allows established connections, related traffic,
loopback, ICMP for IPv4 and IPv6, and DHCP client replies. Unsolicited inbound UDP
is otherwise blocked, so Tailscale may use relays. Existing firewall rules can
still block traffic. Use this policy on a dedicated host. Routers and VPN gateways need different forwarding rules.
The installer checks the full managed table on subsequent runs.

The SSH rules cover the ports reported by `sshd -T` and the current SSH session. Check separate
SSH daemons or custom socket listeners independently. Rerun after changing ports.
Firewall managers that flush the entire ruleset can remove this protection.
Keep Tailscale enrolled and renew expiring device keys before they expire.

The installer uses standard OpenSSH over Tailscale. Use a client with a POSIX shell,
`ssh-keygen`, `ssh-copy-id` and `ssh`. If you use another key, change the printed `key`
assignment to its private key path. Keep the private key on your client. A client key
passphrase and your local sudo password still work after SSH password login is disabled.

The installer writes `/etc/ssh/sshd_config.d/00-ah-keys-only.conf`, checks the syntax and
global settings with `sshd -t` and `sshd -T`, then reloads the service. It removes its new
file if validation or reload fails. Review any custom `Match` rules separately, as they
can override the global policy. The firewall stays in place if the OpenSSH change fails.

### Recover from the provider console

**`--restore` only restores recorded user files.** It leaves Tailscale, authorized keys,
the firewall and OpenSSH policy in place.

If you lose tailnet access, use the provider console to repair
Tailscale or add a replacement public key to the account’s `~/.ssh/authorized_keys`.
To restore the previous authentication policy, remove only the installer-created
`00-ah-keys-only.conf`, run `sudo sshd -t`, then reload `ssh.service` or `sshd.service`.

> [!CAUTION]
> Removing the managed firewall can expose **every listening service** allowed by your
> other firewalls. Restrict inbound access at the provider first. Use these commands from
> the console only if you intend to remove the entire network policy.

```bash
sudo systemctl disable --now ah-ssh.service
sudo nft delete table inet ah_ssh
```

## Common workflows

Use a [local copy](#download-or-clone) for these examples. Complete the first interactive
setup before using unattended installs.

| Goal | Command |
|---|---|
| See what is installed without installing anything | `./install-agent-harnesses.sh --check` |
| Preview an unattended vendor install | `./install-agent-harnesses.sh --no-input --dry-run` |
| Install only Claude and Codex | `./install-agent-harnesses.sh --no-input --only claude,codex` |
| Install all except Gemini | `./install-agent-harnesses.sh --no-input --skip gemini` |
| Upgrade one agent | `./install-agent-harnesses.sh --no-input --only codex --upgrade` |
| Install through an existing mise setup | `./install-agent-harnesses.sh --backend mise` |
| Persist agent directories for future login shells | `./install-agent-harnesses.sh --no-input --fix-path` |
| Show configuration restore points | `./install-agent-harnesses.sh --restore-list` |
| Restore the latest recorded user files | `./install-agent-harnesses.sh --restore` |

### Unattended installs

Use `--no-input` only on a server that has already completed interactive setup.
The account needs non-interactive sudo access for the verification commands. Avoid granting
an agent account unrestricted passwordless sudo just to automate updates.

```bash
curl -fsSL https://raw.githubusercontent.com/dazeb/agent-harness-installer/main/install-agent-harnesses.sh | bash -s -- --no-input --only claude,codex --fix-path
```

`bash -c "$(curl …)"` keeps terminal input available for the picker. The pipe form uses stdin to
read the script and does not open the picker automatically. Avoid `--interactive` with the pipe
form; use the interactive one-liner or a downloaded copy when you want to answer questions.

For automation that must distinguish a download failure from a successful run, download first
and execute only if curl succeeds:

```bash
curl -fsSL https://raw.githubusercontent.com/dazeb/agent-harness-installer/main/install-agent-harnesses.sh -o install-agent-harnesses.sh && bash install-agent-harnesses.sh --no-input
```

### Download or clone

The HTTPS clone needs no GitHub credentials:

```bash
git clone https://github.com/dazeb/agent-harness-installer.git
cd agent-harness-installer
./install-agent-harnesses.sh --check
./install-agent-harnesses.sh --no-input --dry-run
./install-agent-harnesses.sh
```

Or download the single script, inspect it, then run:

```bash
curl -fsSLO https://raw.githubusercontent.com/dazeb/agent-harness-installer/main/install-agent-harnesses.sh
less install-agent-harnesses.sh
bash install-agent-harnesses.sh
```

To use a reviewed revision, replace `main` in the download URL with a full commit SHA. This pins
**the installer script**; vendor installers still fetch their own releases. Use mise's version
management when you need to pin the agents themselves.

## Version management: vendor installers or mise

Default (`--backend vendor`): use each harness's installer with an npm fallback where provided.
Gemini uses npm first, then Homebrew. The wrapper does not schedule updates; rerun with
`--upgrade` to refresh working installs.

If the machine already runs [mise](https://mise.jdx.dev/), you can hand version ownership to it:

```bash
./install-agent-harnesses.sh --backend mise            # install/repair through mise
./install-agent-harnesses.sh --backend mise --check    # verify, touch nothing
./install-agent-harnesses.sh --backend mise --upgrade  # re-resolve @latest for each tool
```

Each tool is written to the global `~/.config/mise/config.toml` with `mise use -g <spec>@latest`,
and the result is verified through `mise which` — so nothing depends on `mise activate` being
loaded in the current shell, and a shim that prints warnings on stderr cannot poison the version
string. Short specs resolve through mise's registry, so the backend and package can change as the registry
evolves. Inspect `mise ls -g` after installation to confirm what it selected.

| Harness | mise spec | Backend | Notes |
|---|---|---|---|
| claude | `claude` | mise registry | registry selects the download backend |
| codex | `codex` | mise registry | registry selects the download backend |
| opencode | `opencode` | mise registry | check the resolved package and major version |
| gemini | `gemini` | `npm:@google/gemini-cli` | npm backend needs Node on `PATH` |
| amp | `npm:@ampcode/cli` | explicit npm spec | avoids relying on the `amp` registry short name |
| pi | `pi` | mise registry | registry selects the download backend |

Why you might prefer it:

- **Pin and roll back** — `mise use -g codex@0.160.0` is one line; the vendor installers only ever
  give you "latest". `mise upgrade` then updates everything together, `mise ls -g` is the inventory.
- **Verified artifacts** — mise can use aqua release verification where supported by the selected
  registry entry; the exact checks depend on that backend.
- **User-level installs** keep agent versions in your account. Server protection still requires sudo.

What it costs:

- mise becomes a dependency (`curl https://mise.run | sh`, or apt/brew): a bare box that has none
  fails fast with that hint rather than silently falling back.
- The npm backend uses Node. If you select Amp without Gemini or Pi, provide Node and npm yourself.
- the registry can lag a vendor release, and `ls-remote` is blind for npm-only names like Amp.
- mise's `minimum_release_age` hides builds that are too new. Amp publishes every few hours, so on a
  default mise `--backend mise` can fail for Amp with `no versions found`. The installer says so and
  offers two ways out: `mise settings set minimum_release_age 0s` (you accept fresh builds), or
  `--backend vendor --only amp` (native installer for that one tool).
- OpenCode can differ by backend and registry revision. Check the resolved package and major
  version before switching an existing setup.

**Do not run both.** Two owners per command name is how a box ends up with `codex` 0.163.0 on
`PATH` while mise still pins 0.160.0 — exactly the drift `--check` surfaces. Before switching, inspect
`command -v <tool>` and `mise ls -g`, then remove the old installation using its owning package manager. `mise prune` alone does not switch the configured owner.

`--fix-path` writes the agent PATH block to `~/.profile`, an existing `~/.bash_profile`, and the
zsh login profile when zsh is detected (`${ZDOTDIR:-$HOME}/.zprofile`). With `--backend mise`,
it also adds a guarded `mise activate bash` / `mise activate zsh` block. Open a new login shell
afterward; the installer runs in a child shell and cannot change your current shell's PATH.

## Usage

```
./install-agent-harnesses.sh [options]

  --check          report status only; never install   (exit 1 if something is missing)
  --check --tailscale  also verify Tailscale, the firewall and OpenSSH settings
  --dry-run        preview setup without installing packages or changing SSH
  --backend NAME   vendor (default, each vendor's own installer) or mise
  --interactive    show the harness and tweaks checklist
  --no-input       never prompt; keep the vendor default (alias: --yes)
  --upgrade        re-run the upstream installer even if the tool already works
  --only TOOLS     restrict to a comma/space list: claude,codex,opencode,gemini,amp,pi
  --skip TOOLS     exclude a comma/space list
  --fix-path       persist PATH in applicable login profiles (with backups)
  --restore        restore recorded user files only
  --restore-list   show the recorded restore points
  --verbose        show installer logs
  -h, --help       this help
```

Examples:

```bash
./install-agent-harnesses.sh --only amp,pi         # install just two
./install-agent-harnesses.sh --skip gemini         # everything except Gemini
./install-agent-harnesses.sh --only codex --upgrade
./install-agent-harnesses.sh --backend mise        # let mise own the versions
./install-agent-harnesses.sh -i --dry-run          # try the picker without installing
./install-agent-harnesses.sh --restore             # undo the last profile/mise edits
```

Idempotent: tools that already answer `--version` are skipped (or upgraded with `--upgrade`).

## Requirements

- **Linux server** with systemd, OpenSSH, sudo, Bash 4+ and standard utilities including
  `ssh-keygen`, `timeout`, `ss` and `ip` (iproute2). Install nftables first on distributions without apt. Use kernel-mode Tailscale
  with the `tailscale0` interface and a Tailscale IPv4 address.
- **Downloads:** curl or wget for local-script runs; the one-liner specifically requires curl.
- **Node/npm:** [automatic for Gemini and Pi](#automatic-nodejs-setup). Vendor setup uses
  `tar`, `gzip` and `sha256sum`. Other agents’ npm fallbacks require Node and npm on PATH.
- **mise:** required for explicit `--backend mise` runs. The interactive picker can offer to
  install it; Gemini and Amp use npm-based mise specs and need Node/npm available.
- **Network:** HTTPS access to vendor installers, package registries, and release hosts.
- **Writable user directories:** installations, optional profile edits, and configuration backups
  need space in your home directory.
- Agents run as a regular user. [Root sessions](#if-your-provider-gives-you-root-access) can create one interactively.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | requested operation succeeded; install/check verification passed, or a dry run/help/restore completed |
| `1` | server protection could not be verified, setup stopped, or a requested agent failed verification |
| `2` | usage error (unknown flag, unknown tool name, missing curl/wget, unsupported non-interactive root operation) |

## How headless installs work

Upstream installers can change their behavior when they detect a terminal. The script reduces
interactive prompts with a consistent execution environment:

- each installer is **downloaded to a temp file first**, then executed as
  `setsid -w CMD </dev/null >>log 2>&1` when `setsid` is available — its own session, no
  controlling terminal, stdin at EOF. Without `setsid`, stdin is still closed and output logged;
- `CI=1`, `CODEX_NON_INTERACTIVE=1`, `npm_config_yes=true`, `npm_config_fund/audit=false` and
  `DEBIAN_FRONTEND=noninteractive` are exported for children;
- the installer's `--no-modify-path` / `--prefix` style flags are used where they exist, and PATH is
  rebuilt and re-exported after each install instead of relying on a login shell;
- after server setup, the Node.js and agent installers run without sudo;
- dangling `~/.local/bin/<tool>` and `~/bin/<tool>` symlinks left by an older npm or git install are
  pruned before installing, because they make "installer succeeded" look truthful while
  `command -v` resolves to nothing.

Failure output is the last 25 lines of the log, with the full log kept under
`$TMPDIR/agent-harnesses-<timestamp>.<random>/` (under `/tmp` when `TMPDIR` is unset).
Upstream install processes have no overall timeout; the version and help probes do.

## Authentication (headless)

Installing is the easy half. These agents still need credentials, and none of them can open a
browser for you. The script's built-in **Headless authentication** section prints the exact
commands; the short version:

| Harness | Headless path | Notes |
|---|---|---|
| Claude Code | `claude setup-token` → `export CLAUDE_CODE_OAUTH_TOKEN=…` | long-lived token created from a browser session on another machine; `ANTHROPIC_API_KEY` also works |
| Codex CLI | `codex login --device-auth` | device-code flow: prints a URL + code, paste it into any browser; or use `OPENAI_API_KEY` |
| OpenCode | `opencode auth login` (paste an API key) | providers live in `~/.local/share/opencode/auth.json`; provider env vars also work |
| Gemini CLI | `GEMINI_API_KEY`, or the CLI's authentication settings | use the API-key route for a browserless server |
| Amp | `export AMP_API_KEY=…` | **no device-code flow.** The value must be an access token from `ampcode.com/settings/security`; `amp login` is a browser-callback flow and cannot complete headless. Check with `amp account list` (there is no `whoami`) |
| Pi | `pi` interactive login, or provider env vars | subscriptions (`~/.pi/agent/auth.json`) need a browser/device step; API keys via env are the headless route |

Avoid pasting secrets into shell history. Scope credentials to the session that needs them.
A file with mode `600` is still readable by agents running as its owner. `--check` and the summary look for credential content or a matching environment variable; `{}`
counts as absent. This is a local heuristic, **not a request to the provider**: it cannot prove
that a token is valid, a subscription is active, or the selected model is available. Run a small
agent request after login to verify access (normal provider usage charges may apply).

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Installer seems to hang | read the log in the printed log directory. Version/help probes have timeouts; upstream install processes have no overall timeout. Interrupt with Ctrl-C if needed; the script forwards termination to the active installer |
| `installer reported success but <bin> is not runnable` | usually a dangling shim: `command -v <bin>; ls -l "$(command -v <bin>)"`. Re-run the script — it prunes dangling links before installing |
| Wrong version or unexpected binary | compare `command -v <tool>` with `mise ls -g` and the executable locations printed by the installer. Remove the duplicate through its owning installer |
| Gemini or Pi fails its Node prerequisite | Check access to nodejs.org, run `node -v` and `npm -v`, and inspect `mise current node` if using mise. Retry from your home directory |
| New shell does not see a tool | rerun with `--fix-path` and the same backend, then open a login shell. Check `command -v <tool>` and the printed executable locations |
| The brew fallback fires in a container | it is the last resort for Gemini only; if Homebrew exists but its registry is unreachable, `--skip gemini` and install via npm |

## Reversibility

User configuration edits are backed up first. For network and SSH changes, see [firewall recovery](#firewall-and-recovery). Before the script appends a PATH block to `~/.profile` / `~/.zprofile`,
lets `mise use -g` rewrite `~/.config/mise/config.toml`, or deletes a dangling symlink, it records
what was there:

```console
==> Reversibility
    backups:   /home/dazeb/.local/state/agent-harnesses/backups/20261021-031500-412927
    manifest:  /home/dazeb/.local/state/agent-harnesses/manifest.tsv
    undo last: ./install-agent-harnesses.sh --restore
    see all:   ./install-agent-harnesses.sh --restore-list
```

- `~/.local/state/agent-harnesses/backups/<run>/…` holds a byte copy of every edited file, mirroring
  its `$HOME` path; `manifest.tsv` is the append-only ledger (`timestamp`, `run`, `file|symlink`,
  original, backup or link target).
- `--restore-list` prints the ten most recent runs and what each one touched.
- `--restore` restores the newest run; `--restore=<run>` a specific one. A restore snapshots the
  current file first, so **undoing a restore is itself undoable**. A file the run *created* (e.g. a
  `~/.profile` that was absent, or a fresh `~/.config/mise/config.toml`) is removed again — its
  current content is snapshotted first — and a pruned dangling symlink is recreated. Files are
  restored whole, so edits made after the run are replaced (they stay recoverable from the snapshot).
- Only files are reverted. Installed binaries are additive and left alone — see
  [Uninstall](#uninstall) for those, or `mise uninstall <tool>` when mise owned the version.
- If a file cannot be copied (read-only `$HOME`, full disk), the script skips the edit instead of
  proceeding unbacked.

## Uninstall

Use the package manager or installer that owns each command. Inspect its location first:

```bash
command -v claude codex opencode gemini amp pi
npm list -g --depth=0
mise ls -g
```

For npm installs, use `npm uninstall -g <package>` with the package from the
[supported-agent table](#supported-agents). For mise installs, remove the tool from the global configuration
and use `mise uninstall <tool>` for the versions you no longer need.
For native installs, follow the owning tool's uninstall instructions and use the printed
executable location to identify its files.

The vendor Node.js directory can also contain globally installed npm packages. Check `npm prefix -g` and `npm list -g` before removing it.

Agent directories can contain credentials, settings, and history as well as program files.
Back up anything you need before deleting them. `--restore` only restores the configuration
files recorded by this installer; it does not uninstall agents.

To undo profile changes manually, remove the `agent-harnesses PATH` and, when present,
`agent-harnesses mise` blocks from the affected login profiles.

## Development

```bash
make lint      # bash -n + shellcheck --severity=warning (all scripts)
make test      # lint, --help, both --backends, unknown tool/backend rejection
make gate      # = ./ci/gate.sh — the canonical gate, used by CI and by ci/run-gate.sh
```

`ci/gate.sh` is the single source of truth: `.github/workflows/ci.yml` is a thin job that runs it, and
`ci/run-gate.sh` runs the same file on a VM when GitHub cannot schedule jobs. It also works on a box
where nothing is installed — the dry runs execute with a scrubbed `HOME`/`PATH`, so the plan is the
same there as on a fully provisioned laptop. It covers the picker too: piped `q` / `1` / `2` answers
must not install anything, `--no-input` must not prompt, and `--fix-path` → `--restore` must return
the original `~/.profile` byte-for-byte. There is no build step; runtime prerequisites are
listed in [Requirements](#requirements). A stub `mise` on `PATH` lets the gate prove the mise
plan without downloading it.

Adding a harness means five things: an entry in `TOOL_ORDER` / `TOOL_LABEL` / `TOOL_BIN`, its
credential path in `TOOL_CREDS` (or env var in `TOOL_ENV`), its `MISE_SPEC` (registry short name,
or an explicit `npm:`/`aqua:` spec), an `install_<tool>()` function that prefers the vendor
installer with an npm fallback, and a row in the table inside `print_auth_guide()`.

The optional external commit-status runner is documented in [CI deployment](docs/ci.md),
including Docker, systemd, and token setup when GitHub Actions cannot schedule jobs.

## License

MIT — see [LICENSE](LICENSE).
