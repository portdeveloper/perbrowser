#!/usr/bin/env bats
# Tests for perbrowser. Run: bats tests/ < /dev/null
# Everything runs against a fake $HOME with stubbed launchctl/systemctl/curl/
# lsof/ss/open/sleep, so no real services are touched and no network is needed.
# Runs identically on both macOS and Linux CI runners.

file_mode() {
    if [ "$(uname)" = "Darwin" ]; then
        stat -f '%Lp' "$1"
    else
        stat -c '%a' "$1"
    fi
}

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    export XDG_CONFIG_HOME="$HOME/.config"
    export XDG_DATA_HOME="$HOME/.local/share"
    export PERBROWSER_OS="Darwin"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$HOME/.local/bin" "$STUBS"
    PB="$BATS_TEST_DIRNAME/../perbrowser"

    # Fake wireproxy binary so install (network) is skipped.
    printf '#!/bin/sh\nexit 0\n' > "$HOME/.local/bin/wireproxy"
    chmod +x "$HOME/.local/bin/wireproxy"

    # launchctl (macOS): log every call; `print` succeeds only if $HOME/.agent_running
    cat > "$STUBS/launchctl" <<'EOF'
#!/bin/sh
echo "$@" >> "$HOME/launchctl.log"
if [ "$1" = "print" ]; then
    [ -f "$HOME/.agent_running" ] || exit 1
    echo "state = running"
fi
exit 0
EOF

    # systemctl (Linux): log every call; `is-active` prints active if $HOME/.agent_running
    cat > "$STUBS/systemctl" <<'EOF'
#!/bin/sh
echo "$@" >> "$HOME/systemctl.log"
for arg in "$@"; do
    if [ "$arg" = "is-active" ]; then
        if [ -f "$HOME/.agent_running" ]; then
            echo "active"
            exit 0
        fi
        echo "inactive"
        exit 3
    fi
done
exit 0
EOF

    # open (macOS): log every call
    cat > "$STUBS/open" <<'EOF'
#!/bin/sh
echo "$@" >> "$HOME/open.log"
exit 0
EOF

    # brave-browser (Linux stub): log every call
    cat > "$STUBS/brave-browser" <<'EOF'
#!/bin/sh
echo "$@" >> "$HOME/browser.log"
exit 0
EOF

    # curl: proxied requests return SE exit IP (or fail if .curl_dead);
    # direct requests return a distinct US IP (unless .curl_leak is set).
    cat > "$STUBS/curl" <<'EOF'
#!/bin/sh
proxied=0
for arg in "$@"; do
    [ "$arg" = "--proxy" ] && proxied=1
done
if [ "$proxied" -eq 1 ]; then
    [ -f "$HOME/.curl_dead" ] && exit 7
    printf '{"ip":"185.65.135.1","country":"SE"}'
else
    if [ -f "$HOME/.curl_leak" ]; then
        printf '{"ip":"185.65.135.1","country":"SE"}'
    else
        printf '{"ip":"203.0.113.10","country":"US"}'
    fi
fi
EOF

    # lsof (macOS): listening if .port_listening exists; expose 0.0.0.0 if .port_exposed
    cat > "$STUBS/lsof" <<'EOF'
#!/bin/sh
[ -f "$HOME/.port_listening" ] || exit 1
if [ -f "$HOME/.port_exposed" ]; then
    echo "wireproxy 1234 user 5u IPv4 0x0 0t0 TCP 0.0.0.0:1080 (LISTEN)"
else
    echo "wireproxy 1234 user 5u IPv4 0x0 0t0 TCP 127.0.0.1:1080 (LISTEN)"
fi
exit 0
EOF

    # ss (Linux): print listener row if .port_listening exists
    cat > "$STUBS/ss" <<'EOF'
#!/bin/sh
[ -f "$HOME/.port_listening" ] || exit 0
if [ -f "$HOME/.port_exposed" ]; then
    echo "LISTEN 0 128 0.0.0.0:1080 0.0.0.0:*"
else
    echo "LISTEN 0 128 127.0.0.1:1080 0.0.0.0:*"
fi
exit 0
EOF

    # sleep: no-op so verify loops are instant.
    printf '#!/bin/sh\nexit 0\n' > "$STUBS/sleep"

    chmod +x "$STUBS"/*
    export PATH="$STUBS:$PATH"

    # A valid-looking WireGuard conf, owner-only perms.
    CONF="$BATS_TEST_TMPDIR/wg.conf"
    cat > "$CONF" <<'EOF'
[Interface]
PrivateKey = oldkey=
Address = 10.0.0.2/32
[Peer]
PublicKey = pub=
Endpoint = 185.65.135.1:51820
AllowedIPs = 0.0.0.0/0
EOF
    chmod 600 "$CONF"
}

add_instance() { # add_instance [name] [browser]
    run "$PB" add "${1:-work}" "$CONF" --browser "${2:-brave}"
    [ "$status" -eq 0 ]
}

# ---------- general & validation ----------

@test "help exits 0 and shows usage" {
    run "$PB" help
    [ "$status" -eq 0 ]
    [[ "$output" == *"perbrowser add"* ]]
    [[ "$output" == *"perbrowser start|stop|restart"* ]]
}

@test "version prints the version" {
    run "$PB" version
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^perbrowser\ [0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "rejects invalid instance name" {
    run "$PB" add "Bad_Name" "$CONF"
    [ "$status" -eq 1 ]
    [[ "$output" == *"lowercase"* ]]
}

@test "rejects conf without PrivateKey" {
    printf '[Interface]\nAddress = 10.0.0.2/32\n' > "$BATS_TEST_TMPDIR/bad.conf"
    run "$PB" add work "$BATS_TEST_TMPDIR/bad.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no PrivateKey"* ]]
}

@test "rejects unknown browser" {
    run "$PB" add work "$CONF" --browser firefox
    [ "$status" -eq 1 ]
    [[ "$output" == *"unsupported browser"* ]]
}

@test "warns when conf is readable by others" {
    chmod 644 "$CONF"
    run "$PB" add work "$CONF"
    [ "$status" -eq 0 ]
    [[ "$output" == *"accessible by others"* ]]
}

# ---------- macOS lifecycle ----------

@test "macOS: add creates instance dir, launchd plist, and .app with leak flags" {
    add_instance work chrome
    [[ "$output" == *"Tunnel up: exit 185.65.135.1 SE"* ]]

    grep -q '^port=1080$' "$HOME/.config/perbrowser/work/state"
    grep -q '^browser=chrome$' "$HOME/.config/perbrowser/work/state"
    grep -q 'BindAddress = 127.0.0.1:1080' "$HOME/.config/perbrowser/work/wireproxy.conf"
    grep -q 'PrivateKey = oldkey=' "$HOME/.config/perbrowser/work/wg.conf"

    [ "$(file_mode "$HOME/.config/perbrowser")" = "700" ]
    [ "$(file_mode "$HOME/.config/perbrowser/work/wg.conf")" = "600" ]

    [ -f "$HOME/Library/LaunchAgents/com.perbrowser.work.plist" ]
    grep -q 'bootstrap' "$HOME/launchctl.log"

    launcher="$HOME/Applications/perbrowser - Work (Chrome).app/Contents/MacOS/launcher"
    [ -x "$launcher" ]
    grep -q 'Google Chrome' "$launcher"
    grep -q -- '--proxy-server="socks5://127.0.0.1:1080"' "$launcher"
    grep -q -- '--host-resolver-rules' "$launcher"
    grep -q -- '--force-webrtc-ip-handling-policy=disable_non_proxied_udp' "$launcher"
}

@test "add allocates the next free port per instance" {
    add_instance one
    add_instance two
    grep -q '^port=1080$' "$HOME/.config/perbrowser/one/state"
    grep -q '^port=1081$' "$HOME/.config/perbrowser/two/state"
}

@test "add refuses a duplicate name" {
    add_instance work
    run "$PB" add work "$CONF"
    [ "$status" -eq 1 ]
    [[ "$output" == *"already exists"* ]]
}

@test "add fails loudly when the tunnel never passes traffic" {
    touch "$HOME/.curl_dead"
    run "$PB" add work "$CONF"
    [ "$status" -eq 1 ]
    [[ "$output" == *"NOT passing traffic"* ]]
}

@test "list shows instance with live tunnel check" {
    add_instance work
    touch "$HOME/.agent_running"
    run "$PB" list
    [ "$status" -eq 0 ]
    [[ "$output" == *"work"* ]]
    [[ "$output" == *"1080"* ]]
    [[ "$output" == *"running"* ]]
    [[ "$output" == *"185.65.135.1 SE"* ]]
}

@test "list marks a dead tunnel as DEAD" {
    add_instance work
    touch "$HOME/.curl_dead"
    run "$PB" list
    [ "$status" -eq 0 ]
    [[ "$output" == *"DEAD"* ]]
}

@test "list --json emits valid JSON for healthy and dead instances" {
    add_instance work
    touch "$HOME/.agent_running"
    run "$PB" list --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"name":"work"'* ]]
    [[ "$output" == *'"port":1080'* ]]
    [[ "$output" == *'"exit_ip":"185.65.135.1"'* ]]
    [[ "$output" == *'"healthy":true'* ]]

    touch "$HOME/.curl_dead"
    run "$PB" list --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"exit_ip":null'* ]]
    [[ "$output" == *'"healthy":false'* ]]
}

# ---------- start / stop / restart / open / logs ----------

@test "stop, start, and restart manage service without deleting config" {
    add_instance work
    : > "$HOME/launchctl.log"

    run "$PB" stop work
    [ "$status" -eq 0 ]
    grep -q 'bootout' "$HOME/launchctl.log"
    [ -f "$HOME/.config/perbrowser/work/wg.conf" ]

    : > "$HOME/launchctl.log"
    run "$PB" start work
    [ "$status" -eq 0 ]
    grep -q 'bootstrap' "$HOME/launchctl.log"
    [[ "$output" == *"Tunnel up: exit 185.65.135.1 SE"* ]]

    : > "$HOME/launchctl.log"
    run "$PB" restart work
    [ "$status" -eq 0 ]
    grep -q 'bootout' "$HOME/launchctl.log"
    grep -q 'bootstrap' "$HOME/launchctl.log"
}

@test "open refuses when service is stopped and launches when running" {
    add_instance work
    run "$PB" open work
    [ "$status" -eq 1 ]
    [[ "$output" == *"perbrowser start work"* ]]

    touch "$HOME/.agent_running"
    run "$PB" open work
    [ "$status" -eq 0 ]
    grep -q 'perbrowser - Work (Brave).app' "$HOME/open.log"
}

@test "logs prints tail of wireproxy.log and fails when absent" {
    add_instance work
    run "$PB" logs work
    [ "$status" -eq 1 ]
    [[ "$output" == *"no log file yet"* ]]

    printf 'line1\nline2\nline3\n' > "$HOME/.config/perbrowser/work/wireproxy.log"
    run "$PB" logs work -n 2
    [ "$status" -eq 0 ]
    [[ "$output" == *"line2"* ]]
    [[ "$output" == *"line3"* ]]
    [[ "$output" != *"line1"* ]]
}

@test "update-config swaps the conf, restarts the agent, re-verifies" {
    add_instance work
    : > "$HOME/launchctl.log"
    NEW="$BATS_TEST_TMPDIR/new.conf"
    sed 's/oldkey=/newkey=/' "$CONF" > "$NEW"
    chmod 600 "$NEW"

    run "$PB" update-config work "$NEW"
    [ "$status" -eq 0 ]
    grep -q 'PrivateKey = newkey=' "$HOME/.config/perbrowser/work/wg.conf"
    [ "$(file_mode "$HOME/.config/perbrowser/work/wg.conf")" = "600" ]
    grep -q 'bootout' "$HOME/launchctl.log"
    grep -q 'bootstrap' "$HOME/launchctl.log"
    [[ "$output" == *"Tunnel up"* ]]
}

@test "update-config rejects unknown instance" {
    run "$PB" update-config nope "$CONF"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no such instance"* ]]
}

# ---------- doctor & security leak checks ----------

@test "doctor reports all ok on a healthy instance" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening"
    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [[ "$output" != *"FAIL"* ]]
    [[ "$output" != *"fixed"* ]]
    [[ "$output" == *"loopback-only bind"* ]]
    [[ "$output" == *"tunnel traffic + DNS"* ]]
    [[ "$output" == *"no IP leak"* ]]
}

@test "doctor fails when direct IP matches tunnel exit IP (IP leak)" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening" "$HOME/.curl_leak"
    run "$PB" doctor work
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL"* ]]
    [[ "$output" == *"IP leak"* ]]
}

@test "doctor fails when listener is exposed outside loopback" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening" "$HOME/.port_exposed"
    run "$PB" doctor work
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL"* ]]
    [[ "$output" == *"outside loopback"* ]]
}

@test "doctor fails when wireproxy.conf BindAddress is not loopback" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening"
    sed 's/127\.0\.0\.1:1080/0.0.0.0:1080/' "$HOME/.config/perbrowser/work/wireproxy.conf" \
        > "$HOME/.config/perbrowser/work/wireproxy.conf.tmp"
    mv "$HOME/.config/perbrowser/work/wireproxy.conf.tmp" "$HOME/.config/perbrowser/work/wireproxy.conf"

    run "$PB" doctor work
    [ "$status" -eq 1 ]
    [[ "$output" == *"BindAddress is not 127.0.0.1:1080"* ]]
}

@test "doctor verifies wireproxy binary checksum against recorded pin" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$HOME/.local/bin/wireproxy" | awk '{print $1}' > "$HOME/.config/perbrowser/.wireproxy.sha256"
    else
        shasum -a 256 "$HOME/.local/bin/wireproxy" | awk '{print $1}' > "$HOME/.config/perbrowser/.wireproxy.sha256"
    fi

    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [[ "$output" == *"wireproxy binary checksum verified"* ]]

    printf '#!/bin/sh\necho tampered\n' > "$HOME/.local/bin/wireproxy"
    run "$PB" doctor work
    [ "$status" -eq 1 ]
    [[ "$output" == *"wireproxy binary checksum mismatch"* ]]
}

@test "doctor applies safe fixes: perms, missing plist, unloaded agent" {
    add_instance work
    touch "$HOME/.port_listening"
    chmod 644 "$HOME/.config/perbrowser/work/wg.conf"
    rm "$HOME/Library/LaunchAgents/com.perbrowser.work.plist"
    : > "$HOME/launchctl.log"

    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [[ "$output" == *"permissions tightened"* ]]
    [[ "$output" == *"plist was missing. Regenerated"* ]]
    [[ "$output" == *"Bootstrapped"* ]]
    [ "$(file_mode "$HOME/.config/perbrowser/work/wg.conf")" = "600" ]
    [ -f "$HOME/Library/LaunchAgents/com.perbrowser.work.plist" ]
    grep -q 'bootstrap' "$HOME/launchctl.log"
}

@test "doctor regenerates a launcher with missing flags" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening"
    launcher="$HOME/Applications/perbrowser - Work (Brave).app/Contents/MacOS/launcher"
    printf '#!/bin/sh\nexec open -na "Brave Browser"\n' > "$launcher"

    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [[ "$output" == *"launcher missing or flags wrong. Regenerated"* ]]
    grep -q -- '--force-webrtc-ip-handling-policy=disable_non_proxied_udp' "$launcher"
}

@test "doctor fails with exit 1 and suggests update-config on a dead tunnel" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening" "$HOME/.curl_dead"
    run "$PB" doctor work
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL"* ]]
    [[ "$output" == *"perbrowser update-config work"* ]]
}

@test "rm removes agent, app, and instance dir" {
    add_instance work
    run "$PB" rm work
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.config/perbrowser/work" ]
    [ ! -e "$HOME/Library/LaunchAgents/com.perbrowser.work.plist" ]
    [ ! -e "$HOME/Applications/perbrowser - Work (Brave).app" ]
    grep -q 'bootout' "$HOME/launchctl.log"
}

@test "rm cleans up legacy pre-0.2 and 0.1.1 launchers" {
    add_instance work
    mkdir -p "$HOME/Applications/Work (VPN).app/Contents/MacOS"
    mkdir -p "$HOME/Applications/perbrowser - Brave through Work.app/Contents/MacOS"
    run "$PB" rm work
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/Applications/Work (VPN).app" ]
    [ ! -e "$HOME/Applications/perbrowser - Brave through Work.app" ]
}

@test "doctor renames a 0.1.1 launcher to the current name" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening"
    rm -rf "$HOME/Applications/perbrowser - Work (Brave).app"
    mkdir -p "$HOME/Applications/perbrowser - Brave through Work.app/Contents/MacOS"

    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [ -x "$HOME/Applications/perbrowser - Work (Brave).app/Contents/MacOS/launcher" ]
    [ ! -e "$HOME/Applications/perbrowser - Brave through Work.app" ]
}

@test "rm --keep-profile preserves the profile directory" {
    add_instance work
    mkdir -p "$HOME/.config/perbrowser/work/profile"
    touch "$HOME/.config/perbrowser/work/profile/Cookies"
    run "$PB" rm work --keep-profile
    [ "$status" -eq 0 ]
    [ -f "$HOME/.config/perbrowser/work/profile/Cookies" ]
    [ ! -e "$HOME/.config/perbrowser/work/state" ]
}

@test "rm rejects unknown instance" {
    run "$PB" rm nope
    [ "$status" -eq 1 ]
    [[ "$output" == *"no such instance"* ]]
}

# ---------- Linux (systemd --user + .desktop + ss) ----------

@test "Linux: add creates systemd user unit, launcher script, and .desktop entry" {
    export PERBROWSER_OS="Linux"
    add_instance work brave

    unit="$HOME/.config/systemd/user/perbrowser-work.service"
    [ -f "$unit" ]
    grep -q 'ExecStart=.*/wireproxy -c .*/work/wireproxy.conf' "$unit"
    grep -q 'daemon-reload' "$HOME/systemctl.log"
    grep -q 'restart perbrowser-work.service' "$HOME/systemctl.log"

    launcher="$HOME/.config/perbrowser/work/launcher"
    [ -x "$launcher" ]
    grep -q -- '--proxy-server="socks5://127.0.0.1:1080"' "$launcher"
    grep -q -- '--host-resolver-rules' "$launcher"
    grep -q -- '--force-webrtc-ip-handling-policy=disable_non_proxied_udp' "$launcher"

    desktop="$HOME/.local/share/applications/perbrowser-work.desktop"
    [ -f "$desktop" ]
    grep -q 'Name=perbrowser - Work (Brave)' "$desktop"
    grep -q "Exec=$launcher" "$desktop"
}

@test "Linux: list, stop, start, open, and doctor work with systemd and ss" {
    export PERBROWSER_OS="Linux"
    add_instance work brave
    touch "$HOME/.agent_running" "$HOME/.port_listening"

    run "$PB" list
    [ "$status" -eq 0 ]
    [[ "$output" == *"running"* ]]
    [[ "$output" == *"185.65.135.1 SE"* ]]

    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [[ "$output" == *"systemd unit present"* ]]
    [[ "$output" == *"loopback-only bind"* ]]
    [[ "$output" == *"no IP leak"* ]]

    # Catch missing systemd unit + missing .desktop and auto-fix them
    rm "$HOME/.config/systemd/user/perbrowser-work.service"
    rm "$HOME/.local/share/applications/perbrowser-work.desktop"
    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [[ "$output" == *"systemd unit was missing. Regenerated"* ]]
    [[ "$output" == *"launcher missing or flags wrong. Regenerated"* ]]
    [ -f "$HOME/.config/systemd/user/perbrowser-work.service" ]
    [ -f "$HOME/.local/share/applications/perbrowser-work.desktop" ]

    # Catch non-loopback ss bind
    touch "$HOME/.port_exposed"
    run "$PB" doctor work
    [ "$status" -eq 1 ]
    [[ "$output" == *"outside loopback"* ]]
    rm "$HOME/.port_exposed"

    # Stop & start
    : > "$HOME/systemctl.log"
    run "$PB" stop work
    [ "$status" -eq 0 ]
    grep -q 'stop perbrowser-work.service' "$HOME/systemctl.log"

    : > "$HOME/systemctl.log"
    run "$PB" start work
    [ "$status" -eq 0 ]
    grep -q 'enable --now perbrowser-work.service' "$HOME/systemctl.log"

    # Open launches the Linux wrapper
    run "$PB" open work
    [ "$status" -eq 0 ]
}

@test "Linux: rm disables systemd unit and cleans up .desktop and files" {
    export PERBROWSER_OS="Linux"
    add_instance work brave
    : > "$HOME/systemctl.log"
    run "$PB" rm work
    [ "$status" -eq 0 ]
    grep -q 'disable --now perbrowser-work.service' "$HOME/systemctl.log"
    [ ! -e "$HOME/.config/systemd/user/perbrowser-work.service" ]
    [ ! -e "$HOME/.local/share/applications/perbrowser-work.desktop" ]
    [ ! -e "$HOME/.config/perbrowser/work" ]
}
