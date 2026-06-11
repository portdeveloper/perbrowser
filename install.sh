#!/bin/sh
# Recreates the browser-only Mullvad VPN setup documented in README.md.
# Prereq: your own Mullvad WireGuard config at ~/.config/wireproxy/mullvad.conf
# (download from https://mullvad.net/account — it contains your private key).
set -eu

WIREPROXY_VERSION="v1.1.2"
WIREPROXY_SHA256="30c6cd19221f1fc37c6c0ccf4efedb8c727d358846463c8f68b8b9931eefe35a" # darwin_arm64
CONF_DIR="$HOME/.config/wireproxy"
BIN_DIR="$HOME/.local/bin"
FILES="$(cd "$(dirname "$0")/files" && pwd)"

if [ ! -f "$CONF_DIR/mullvad.conf" ]; then
    echo "Missing $CONF_DIR/mullvad.conf"
    echo "Download a WireGuard config from https://mullvad.net/account,"
    echo "place it at that path, chmod 600 it, then re-run."
    exit 1
fi

mkdir -p "$BIN_DIR" "$CONF_DIR" "$HOME/Library/LaunchAgents" "$HOME/Applications"
chmod 700 "$CONF_DIR"
chmod 600 "$CONF_DIR/mullvad.conf"

echo "==> Installing wireproxy $WIREPROXY_VERSION"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -sL -o "$tmp/wireproxy.tar.gz" \
    "https://github.com/windtf/wireproxy/releases/download/$WIREPROXY_VERSION/wireproxy_darwin_arm64.tar.gz"
echo "$WIREPROXY_SHA256  $tmp/wireproxy.tar.gz" | shasum -a 256 -c -
tar xzf "$tmp/wireproxy.tar.gz" -C "$tmp" wireproxy
mv "$tmp/wireproxy" "$BIN_DIR/wireproxy"
chmod +x "$BIN_DIR/wireproxy"

echo "==> Installing configs and launcher"
sed "s|/Users/port|$HOME|g" "$FILES/wireproxy.conf" > "$CONF_DIR/wireproxy.conf"
sed "s|/Users/port|$HOME|g" "$FILES/com.wireproxy.mullvad.plist" \
    > "$HOME/Library/LaunchAgents/com.wireproxy.mullvad.plist"
cp "$FILES/discord-brave" "$BIN_DIR/discord-brave"
chmod +x "$BIN_DIR/discord-brave"

echo "==> Creating Discord Brave.app"
APP="$HOME/Applications/Discord Brave.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$FILES/Info.plist" "$APP/Contents/Info.plist"
printf '#!/bin/sh\nexec "%s/discord-brave"\n' "$BIN_DIR" > "$APP/Contents/MacOS/discord-brave"
chmod +x "$APP/Contents/MacOS/discord-brave"

echo "==> Loading LaunchAgent"
launchctl bootout "gui/$(id -u)/com.wireproxy.mullvad" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.wireproxy.mullvad.plist"

echo "==> Verifying tunnel (should report a Mullvad exit)"
sleep 3
curl -s --max-time 15 --proxy socks5h://127.0.0.1:1080 https://am.i.mullvad.net/json
echo
echo "Done. Launch 'Discord Brave' from Spotlight."
