# perbrowser

**One VPN per browser.** Give a single browser its own WireGuard exit —
cookies, DNS, and WebRTC included — while the rest of your Mac (and your
other VPNs) stays untouched. No root, no kernel extensions.

![Two browser windows side by side, each showing a different country on an IP-check site](assets/hero.png)

```sh
brew install portdeveloper/tap/perbrowser
perbrowser add sweden ~/Downloads/se-sto-wg-001.conf --browser brave
# → launch "perbrowser - Brave through Sweden" from Spotlight. That's it.
```

Works with any WireGuard `.conf` — Mullvad, Proton, IVPN, self-hosted.
This is not a Mullvad tool.

## Why

macOS has no good app-level split tunneling:

- **VPN apps** tunnel your whole machine. Their split tunneling is absent or
  exclude-only on macOS, and two VPN network extensions (say, Mullvad plus
  Tailscale) fight over routes and DNS.
- **Proxy extensions** leak WebRTC, share your normal browser's cookies, and
  need a proxy endpoint you still have to build yourself.
- **VMs / separate user accounts** work, but are heavyweight and awkward.

perbrowser takes the boring, robust path: a userspace WireGuard client
([wireproxy](https://github.com/windtf/wireproxy)) exposes the tunnel as a
SOCKS5 proxy on loopback — no network interface, no route changes, just an
ordinary process making outbound UDP — and a dedicated browser profile is
*born* pointing at it via command-line flags a website can't undo.

## How it works

```
normal apps ─────────────────► default route (Tailscale etc. untouched)

sweden ── wireproxy (launchd) ── SOCKS5 127.0.0.1:1080 ── WireGuard/UDP ─► 🇸🇪
us     ── wireproxy (launchd) ── SOCKS5 127.0.0.1:1081 ── WireGuard/UDP ─► 🇺🇸

"perbrowser - Brave through Sweden".app
                    →  brave --user-data-dir=…/sweden/profile
                             --proxy-server=socks5://127.0.0.1:1080
                             --host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1"
                             --force-webrtc-ip-handling-policy=disable_non_proxied_udp
```

Each instance is fully independent: its own tunnel process (supervised by
launchd, auto-restarts, starts at login), its own port, its own browser
profile, its own Spotlight-launchable app in `~/Applications`.

The three flags are the whole leak story:

| Flag | What it prevents |
|---|---|
| `--proxy-server=socks5://…` | traffic bypassing the tunnel |
| `--host-resolver-rules="MAP * ~NOTFOUND , …"` | DNS resolving locally — names resolve *through* the tunnel |
| `--force-webrtc-ip-handling-policy=disable_non_proxied_udp` | WebRTC voice/video exposing your real IP |

## Install

```sh
brew install portdeveloper/tap/perbrowser
```

Or without Homebrew — it's a single POSIX shell script:

```sh
git clone https://github.com/portdeveloper/perbrowser && cd perbrowser
./perbrowser add …
```

The only binary dependency, wireproxy, is downloaded on first `add` from its
pinned release and verified against a hardcoded SHA256 before it ever runs.

**Requirements:** macOS (Apple Silicon or Intel), a Chromium-family browser
(Brave, Chrome, Edge, Chromium), and a WireGuard `.conf` from your provider
(e.g. Mullvad: account page → WireGuard configuration → download).

## Commands

```
perbrowser add <name> <wg.conf> [--browser brave|chrome|edge|chromium]
perbrowser list
perbrowser update-config <name> <new.conf>
perbrowser doctor [name]
perbrowser rm <name> [--keep-profile]
```

**`add`** builds the whole stack — tunnel daemon, launchd agent, launcher
app — then proves it works by fetching your exit IP through the proxy. If
real traffic doesn't flow, it fails loudly.

**`list`** shows every instance with a *live* tunnel check:

```
NAME         BROWSER    PORT   AGENT       TUNNEL
sweden       brave      1080   running     185.65.135.1 SE
us           chrome     1081   running     170.62.100.18 US
```

**`update-config`** is for key rotation (e.g. you deleted a device on your
provider's dashboard): swap in the new `.conf`, restart, re-verify. One
command, ~15 seconds.

**`doctor`** checks each instance end to end — agent loaded, process
running, port listening, file permissions, real traffic flowing, DNS
through the tunnel, launcher flags intact. Safe fixes are applied
automatically; destructive ones are printed for you to run. It exists
because a rotated/deleted WireGuard key still *logs* handshakes — the only
honest health check is real traffic through the proxy, so that's what
perbrowser always tests.

## Security posture

- Your `.conf` (which contains a private key) is stored `chmod 600` in a
  `700` directory. `add` and `update-config` offer to delete the source
  file from `~/Downloads` every time.
- wireproxy is version-pinned and SHA256-verified; it is never auto-updated
  silently.
- The SOCKS5 listeners bind loopback only; nothing on your LAN can use
  your tunnels.
- The whole tool is one auditable POSIX shell script. Read it before you
  run it — it's short.
- Nothing runs as root. Nothing touches your system network config, so
  Tailscale/corp VPNs keep working untouched.

## Caveats

- **Voice/video calls in the VPN browser won't connect.** WebRTC media is
  UDP, which can't ride a SOCKS5 proxy — and the WebRTC flag deliberately
  *fails closed* rather than falling back to your real IP. Text, streaming
  video, everything TCP works fine.
- **If your network blocks WireGuard UDP itself**, the tunnel won't come
  up (`add` will tell you). You'd need your provider's obfuscation
  transport, which is out of scope here.
- Providers cap WireGuard keys (Mullvad: 5 devices). Each downloaded conf
  is one device; revoke unused ones on their dashboard.

## FAQ

**Firefox?** Out of scope for now — Firefox configures proxies through
prefs, not flags, which needs a different (and less tamper-proof)
mechanism. See [CONTRIBUTING](CONTRIBUTING.md).

**Linux?** Planned — same design with systemd user units instead of
launchd. Also in [CONTRIBUTING](CONTRIBUTING.md).

**Can I route other apps through a tunnel?** Unofficially, yes: each
instance is an ordinary SOCKS5 proxy on `127.0.0.1:<port>`, and anything
that speaks SOCKS5 can use it — `curl --proxy socks5h://127.0.0.1:1080 …`,
Telegram's proxy setting, and so on. But perbrowser's leak guarantees
(DNS through the tunnel, WebRTC failing closed, isolated state) come from
the browser flags — an app you point at the port yourself may still
resolve DNS outside the tunnel. That's why this is *per browser*, not
per app.

**Is my normal browser affected?** No. The VPN instance uses its own
`--user-data-dir`; your regular browser, its cookies, and its traffic are
untouched.

**How do I verify there are no leaks?** In the VPN browser, visit
[browserleaks.com/ip](https://browserleaks.com/ip) — IP, DNS, and WebRTC
should all show the VPN exit, never your ISP.

**Why not my VPN app's split tunneling?** On macOS it usually doesn't
exist, or excludes apps rather than including exactly one, and it can't
give the browser an isolated cookie jar at the same time.

## Credit

perbrowser is a manager, not a fork: the actual WireGuard-in-userspace
magic is [wireproxy](https://github.com/windtf/wireproxy). This tool just
wires it to launchd and Chromium correctly, N times.

## License

[MIT](LICENSE)
