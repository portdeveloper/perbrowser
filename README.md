# Browser-only Mullvad VPN alongside Tailscale (macOS)

Mullvad routes **one Brave instance** (for Discord); **everything else** — including
Tailscale and the work VPS — uses the normal connection, untouched.

Set up 2026-06-11 on macOS 26.5.1 (Apple Silicon) with wireproxy v1.1.2,
exiting via Mullvad Stockholm (`se-sto-wg-001`).

## The problem

- Tailscale is the system VPN for work (work VPS access). **Not tailnet admin** —
  can't add machines or exit nodes, so the Tailscale Mullvad add-on is unavailable.
- Discord is blocked on the local network; it needs to go through Mullvad.
- Mullvad must affect *only* one browser, not the system.

Why the obvious routes fail:

- **Mullvad app split tunneling is exclude-only** — it can pull apps *out* of the
  tunnel but deliberately doesn't support "tunnel only these apps"
  ([their docs](https://mullvad.net/en/help/split-tunneling-with-the-mullvad-app)).
- **Running the Mullvad app alongside Tailscale** = two VPN network extensions
  fighting over routes/DNS. The thing most likely to break is work access.

## How it works

[wireproxy](https://github.com/windtf/wireproxy) speaks WireGuard **entirely in
userspace** and exposes the tunnel as a SOCKS5 proxy on `127.0.0.1:1080`
(loopback only — not reachable from the LAN). It creates no network interface,
changes no routes, no DNS, no network extension. To macOS and Tailscale it's just
an ordinary process making outbound UDP.

```
normal apps ──────────────► default route (Tailscale untouched)

"Discord Brave" ──socks5──► wireproxy ──WireGuard/UDP──► Mullvad relay ──► internet
(own profile)   127.0.0.1:1080  (userspace, launchd)      (Stockholm)
```

The dedicated Brave instance proxies **everything including DNS** through the
tunnel and pins WebRTC to proxied transports so it can never leak the real IP.

## File inventory

| Path | What |
|---|---|
| `~/.local/bin/wireproxy` | wireproxy binary (v1.1.2, darwin_arm64, checksum-verified) |
| `~/.config/wireproxy/wireproxy.conf` | wireproxy config (SOCKS5 bind + pointer to WG config) |
| `~/.config/wireproxy/mullvad.conf` | **SECRET** — active Mullvad WireGuard config (chmod 600, NEVER commit) |
| `~/.config/wireproxy/se-configs/` | **SECRET** — all 36 Swedish server configs (same key, different relays) |
| `~/.config/wireproxy/wireproxy.log` | runtime log |
| `~/Library/LaunchAgents/com.wireproxy.mullvad.plist` | launchd agent: starts at login, auto-restarts |
| `~/.local/bin/discord-brave` | launcher script for the proxied Brave instance |
| `~/Applications/Discord Brave.app` | Spotlight-launchable wrapper around the script |
| `~/.brave-mullvad/` | the proxied Brave instance's profile (created on first launch) |

Secret-free copies of the deployed files live in [`files/`](files/) in this repo.

## Fresh install (new machine)

1. Log in at <https://mullvad.net/account> → WireGuard configuration → pick a
   location → download the `.conf`. (Each generated key = 1 of 5 device slots.)
2. Place it at `~/.config/wireproxy/mullvad.conf`, `chmod 600` it.
3. Run [`./install.sh`](install.sh) — it downloads wireproxy (pinned version +
   SHA-256), installs the files from `files/` (rewriting `/Users/port` to your
   `$HOME`), creates the app bundle, loads the LaunchAgent, and runs the
   verification curl.

Intel Mac: change `darwin_arm64` and the checksum in `install.sh`.

## Daily use

- Launch **"Discord Brave"** from Spotlight (or `~/.local/bin/discord-brave`).
- Sign into Discord there. Sanity-check any time: <https://am.i.mullvad.net>
  should say Mullvad in that window, and your real IP in normal Brave.

## Operations

```sh
# Is it running?
launchctl print gui/$(id -u)/com.wireproxy.mullvad | grep -E "state|pid"
tail -20 ~/.config/wireproxy/wireproxy.log

# Verify the tunnel end-to-end
curl -s --proxy socks5h://127.0.0.1:1080 https://am.i.mullvad.net/json

# Switch server (e.g. to Gothenburg)
ls ~/.config/wireproxy/se-configs/
cp ~/.config/wireproxy/se-configs/se-got-wg-001.conf ~/.config/wireproxy/mullvad.conf
launchctl kickstart -k gui/$(id -u)/com.wireproxy.mullvad

# Restart / stop / start
launchctl kickstart -k gui/$(id -u)/com.wireproxy.mullvad
launchctl bootout   gui/$(id -u)/com.wireproxy.mullvad
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wireproxy.mullvad.plist
```

## Uninstall

```sh
launchctl bootout gui/$(id -u)/com.wireproxy.mullvad
rm ~/Library/LaunchAgents/com.wireproxy.mullvad.plist
rm -rf ~/.config/wireproxy ~/.brave-mullvad
rm ~/.local/bin/wireproxy ~/.local/bin/discord-brave
rm -rf ~/Applications/"Discord Brave.app"
# then revoke the device at https://mullvad.net/account
```

## Caveats

- **Discord voice/video won't work.** Voice is WebRTC over UDP, which can't ride
  a SOCKS5 proxy. The launcher pins
  `--force-webrtc-ip-handling-policy=disable_non_proxied_udp`, so Brave will
  *never* fall back to direct UDP (no real-IP leak) — the tradeoff is voice
  simply won't connect. Text, channels, images, media all work. Use the phone
  for voice.
- **If the network ever blocks WireGuard UDP itself**, wireproxy won't connect
  (the log will show endless handshake retries). Options then: Mullvad's
  udp2tcp/Shadowsocks obfuscation (app-only) or a different tool.
- **5-device limit:** each WireGuard key generated on the account page counts as
  a device. Revoke unused ones there.

## Security notes

- `mullvad.conf` contains the WireGuard **private key**. It stays on disk with
  600 perms; it was never pasted into any chat/transcript, and this repo's
  `.gitignore` blocks `mullvad*.conf` and `se-configs/` as a safety net.
- The key is low-stakes and revocable: it can only consume a Mullvad device slot
  and route traffic — no account/billing access. Rotate by revoking the device
  at mullvad.net/account and dropping a fresh config at
  `~/.config/wireproxy/mullvad.conf`.
- The SOCKS5 listener binds loopback only; nothing on the LAN can use the tunnel.
