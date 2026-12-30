# perbrowser

**One VPN per browser.** Give a single browser its own WireGuard exit, with
its own cookie jar, and DNS and WebRTC inside the tunnel. The rest of your
machine, and your other VPNs, stay untouched. Works on **macOS** and **Linux**.
No root, no kernel extensions.

```sh
brew install portdeveloper/tap/perbrowser
perbrowser add sweden ~/Downloads/se-sto-wg-001.conf --browser brave
perbrowser open sweden
```

Works with any WireGuard `.conf` that has a `PrivateKey` and an `Endpoint`:
Mullvad, Proton, IVPN, self-hosted.
This is not a Mullvad tool.

## Why

Per-app VPN split tunneling is still painful on desktop:

- **VPN apps** tunnel your whole machine. On macOS split tunneling is absent
  or exclude-only, and stacking two VPN network extensions (say, Mullvad plus
  Tailscale) makes them fight over routes and DNS.
- **Proxy extensions** leak WebRTC, share your normal browser's cookies, and
  need a proxy endpoint you still have to build yourself.
- **VMs / separate user accounts** work, but are heavyweight and awkward.

perbrowser takes the boring path: a userspace WireGuard client
([wireproxy](https://github.com/windtf/wireproxy)) exposes the tunnel as a
SOCKS5 proxy on loopback. The tunnel is an ordinary user process making
outbound UDP, so your routing table and network interfaces stay untouched.
A dedicated browser profile points at it from the first launch, through
command-line flags that a website can't undo.

## How it works

```
normal apps ─────────────────────────► default route (Tailscale etc. untouched)

sweden ── wireproxy (launchd/systemd) ── SOCKS5 127.0.0.1:1080 ── WireGuard/UDP ─► SE
us     ── wireproxy (launchd/systemd) ── SOCKS5 127.0.0.1:1081 ── WireGuard/UDP ─► US

"perbrowser - Sweden (Brave)" (.app on macOS, .desktop on Linux)
                    →  brave --user-data-dir=…/sweden/profile
                             --proxy-server=socks5://127.0.0.1:1080
                             --host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1"
                             --force-webrtc-ip-handling-policy=disable_non_proxied_udp
```

Each instance is fully independent: its own supervised tunnel process
(`launchd` on macOS, `systemd --user` on Linux; restarts on failure and at
login), its own port, its own browser profile, and its own launcher
(`~/Applications` on macOS, `~/.local/share/applications` on Linux).

These three flags do the leak prevention:

| Flag | What it prevents |
|---|---|
| `--proxy-server=socks5://…` | traffic bypassing the tunnel |
| `--host-resolver-rules="MAP * ~NOTFOUND , …"` | DNS resolving locally, so names resolve *through* the tunnel |
| `--force-webrtc-ip-handling-policy=disable_non_proxied_udp` | WebRTC voice/video exposing your real IP |

## Install

```sh
brew install portdeveloper/tap/perbrowser
```

Or without Homebrew (macOS or Linux), because it's a single POSIX shell script:

```sh
git clone https://github.com/portdeveloper/perbrowser && cd perbrowser
./perbrowser add …
```

The only binary dependency, wireproxy (`v1.1.2`), is downloaded on first `add`
for your OS/arch (`darwin_arm64`, `darwin_amd64`, `linux_arm64`, `linux_amd64`)
and verified against a hardcoded SHA256 before it ever runs.

**Requirements:** macOS (Apple Silicon or Intel) or Linux (`arm64` or `x86_64`
with `systemd --user`), a Chromium-family browser (Brave, Chrome, Edge,
Chromium), and a WireGuard `.conf` from your provider (e.g. Mullvad: account
page -> WireGuard configuration -> download).

## Commands

```
perbrowser add <name> <wg.conf> [--browser brave|chrome|edge|chromium]
perbrowser list [--json]
perbrowser open <name>
perbrowser start|stop|restart <name>
perbrowser logs <name> [-n <lines>] [-f]
perbrowser update-config <name> <new.conf>
perbrowser doctor [name]
perbrowser rm <name> [--keep-profile]
perbrowser version
```

**`add`** builds the whole stack (tunnel daemon, `launchd` agent or `systemd`
user unit, launcher), then proves it works by fetching your exit IP through
the proxy. If real traffic doesn't flow, it fails loudly.

**`list`** shows every instance with a *live* tunnel check (pass `--json` for
scripting):

```
NAME         BROWSER    PORT   AGENT       TUNNEL
sweden       brave      1080   running     185.65.135.1 SE
us           chrome     1081   running     170.62.100.18 US
```

**`open`** launches the instance's isolated browser directly from the terminal
(and refuses to launch if its tunnel service is stopped).

**`start` / `stop` / `restart`** pause or resume an instance's tunnel without
touching its config or browser profile. `start` and `restart` re-verify live
traffic before returning.

**`logs`** prints the tail of an instance's `wireproxy.log` (`-n <lines>`,
`-f` to follow).

**`update-config`** is for key rotation (e.g. you deleted a device on your
provider's dashboard): swap in the new `.conf`, restart, re-verify. The
whole swap takes about 15 seconds.

**`doctor`** checks each instance end to end:
- file permissions (`700` dirs, `600` `wg.conf`)
- installed `wireproxy` binary presence and SHA256 integrity against the recorded pin
- `launchd` plist / `systemd` unit present and running
- port listening and bound strictly to loopback (`127.0.0.1`)
- real traffic and DNS resolution through the tunnel (handshake logs can look healthy when a key is rotated)
- direct-IP vs. tunnel-IP leak check (fails if your proxied exit IP matches your host's direct IP)
- launcher script / `.desktop` entry intact with all three leak-prevention flags

Safe fixes are applied automatically; destructive ones are printed for you to run.

## Security posture

- Your `.conf` (which contains a private key) is stored `chmod 600` in a
  `700` directory. `add` and `update-config` offer to delete the source
  file after copying it; a non-interactive run prints a reminder instead.
- wireproxy is version-pinned and SHA256-verified at install time, and its
  installed binary SHA256 is recorded and re-checked by `doctor`. It is never
  auto-updated silently.
- The SOCKS5 listeners bind loopback only (`127.0.0.1`), verified in both
  `wireproxy.conf` and the live socket table by `doctor`.
- The whole tool is one auditable POSIX shell script, short enough to read
  before you run it.
- It runs entirely as an unprivileged user process and never edits your
  system network config, so Tailscale and corp VPNs keep working.

## Caveats

- **Voice/video calls in the VPN browser won't connect.** WebRTC media is
  UDP, which this path does not carry. The WebRTC flag fails closed by
  design; it never falls back to your real IP. Everything over TCP works
  fine, including streaming video.
- **If your network blocks WireGuard UDP itself**, the tunnel won't come
  up (`add` will tell you). You'd need your provider's obfuscation
  transport, which is out of scope here.
- Providers cap WireGuard keys (Mullvad: 5 devices). Each downloaded conf
  is one device; revoke unused ones on their dashboard.

## FAQ

**Firefox?** Out of scope for now. Firefox configures proxies through
prefs, which needs a different and less tamper-proof mechanism. See [CONTRIBUTING](CONTRIBUTING.md).

**Can I route other apps through a tunnel?** Unofficially, yes: each
instance is an ordinary SOCKS5 proxy on `127.0.0.1:<port>`, and anything
that speaks SOCKS5 can use it: `curl --proxy socks5h://127.0.0.1:1080 …`,
Telegram's proxy setting, and so on. But perbrowser's leak guarantees
(DNS through the tunnel, WebRTC failing closed, isolated state) come from
the browser flags. An app you point at the port yourself may still
resolve DNS outside the tunnel. The guarantees are scoped to the browser,
which is where the flags apply.

**Is my normal browser affected?** No. The VPN instance uses its own
`--user-data-dir`; your regular browser, its cookies, and its traffic are
untouched.

**How do I verify there are no leaks?** Run `perbrowser doctor <name>`, and in
the VPN browser visit [browserleaks.com/ip](https://browserleaks.com/ip). IP,
DNS and WebRTC should all show the VPN exit, never your ISP.

**Why not my VPN app's split tunneling?** On macOS it usually doesn't
exist, or it can only exclude apps from the tunnel. Either way it can't
give the browser an isolated cookie jar.

**Write-up:** [one VPN per browser](https://portdeveloper.github.io/articles/one-vpn-per-browser.html)

## Credit

perbrowser manages instances of
[wireproxy](https://github.com/windtf/wireproxy), which does the actual
WireGuard-in-userspace work. This tool wires it to launchd/systemd and Chromium
correctly, N times.

## License

[MIT](LICENSE)
