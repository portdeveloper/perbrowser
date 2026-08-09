#!/usr/bin/env bats
# Tests for perbrowser. Run: bats tests/
# Everything runs against a fake $HOME with stubbed launchctl/curl/lsof/sleep,
# so no real agents are touched and no network is needed.

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$HOME/.local/bin" "$STUBS"
    PB="$BATS_TEST_DIRNAME/../perbrowser"

    # Fake wireproxy binary so install (network) is skipped.
    printf '#!/bin/sh\nexit 0\n' > "$HOME/.local/bin/wireproxy"
    chmod +x "$HOME/.local/bin/wireproxy"

    # launchctl: log every call; `print` succeeds only if $HOME/.agent_running
    # exists (then reports a running agent).
    cat > "$STUBS/launchctl" <<'EOF'
#!/bin/sh
echo "$@" >> "$HOME/launchctl.log"
if [ "$1" = "print" ]; then
    [ -f "$HOME/.agent_running" ] || exit 1
    echo "state = running"
fi
exit 0
EOF

    # curl: fake ipinfo.io response unless $HOME/.curl_dead exists.
    cat > "$STUBS/curl" <<'EOF'
#!/bin/sh
[ -f "$HOME/.curl_dead" ] && exit 7
printf '{"ip":"185.65.135.1","country":"SE"}'
EOF

    # lsof: "listening" only if $HOME/.port_listening exists.
    cat > "$STUBS/lsof" <<'EOF'
#!/bin/sh
[ -f "$HOME/.port_listening" ]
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

@test "help exits 0 and shows usage" {
    run "$PB" help
    [ "$status" -eq 0 ]
    [[ "$output" == *"perbrowser add"* ]]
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

@test "add creates instance dir, agent, and app with correct contents" {
    add_instance work chrome
    [[ "$output" == *"Tunnel up: exit 185.65.135.1 SE"* ]]

    # State and configs.
    grep -q '^port=1080$' "$HOME/.config/perbrowser/work/state"
    grep -q '^browser=chrome$' "$HOME/.config/perbrowser/work/state"
    grep -q 'BindAddress = 127.0.0.1:1080' "$HOME/.config/perbrowser/work/wireproxy.conf"
    grep -q 'PrivateKey = oldkey=' "$HOME/.config/perbrowser/work/wg.conf"

    # Permissions.
    [ "$(stat -f '%Lp' "$HOME/.config/perbrowser")" = "700" ]
    [ "$(stat -f '%Lp' "$HOME/.config/perbrowser/work/wg.conf")" = "600" ]

    # launchd agent bootstrapped.
    [ -f "$HOME/Library/LaunchAgents/com.perbrowser.work.plist" ]
    grep -q 'bootstrap' "$HOME/launchctl.log"

    # Launcher app with the three leak-prevention flags.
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

@test "update-config swaps the conf, restarts the agent, re-verifies" {
    add_instance work
    : > "$HOME/launchctl.log"
    NEW="$BATS_TEST_TMPDIR/new.conf"
    sed 's/oldkey=/newkey=/' "$CONF" > "$NEW"
    chmod 600 "$NEW"

    run "$PB" update-config work "$NEW"
    [ "$status" -eq 0 ]
    grep -q 'PrivateKey = newkey=' "$HOME/.config/perbrowser/work/wg.conf"
    [ "$(stat -f '%Lp' "$HOME/.config/perbrowser/work/wg.conf")" = "600" ]
    grep -q 'bootout' "$HOME/launchctl.log"
    grep -q 'bootstrap' "$HOME/launchctl.log"
    [[ "$output" == *"Tunnel up"* ]]
}

@test "update-config rejects unknown instance" {
    run "$PB" update-config nope "$CONF"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no such instance"* ]]
}

@test "doctor reports all ok on a healthy instance" {
    add_instance work
    touch "$HOME/.agent_running" "$HOME/.port_listening"
    run "$PB" doctor work
    [ "$status" -eq 0 ]
    [[ "$output" != *"FAIL"* ]]
    [[ "$output" != *"fixed"* ]]
    [[ "$output" == *"tunnel traffic + DNS"* ]]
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
    [[ "$output" == *"bootstrapped"* ]]
    [ "$(stat -f '%Lp' "$HOME/.config/perbrowser/work/wg.conf")" = "600" ]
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
    [[ "$output" == *"launcher app missing or flags wrong. Regenerated"* ]]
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

@test "rm cleans up a pre-0.2 'Name (VPN)' launcher" {
    add_instance work
    mkdir -p "$HOME/Applications/Work (VPN).app/Contents/MacOS"
    run "$PB" rm work
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/Applications/Work (VPN).app" ]
}

@test "rm cleans up a 0.1.1 'Browser through Name' launcher" {
    add_instance work
    mkdir -p "$HOME/Applications/perbrowser - Brave through Work.app/Contents/MacOS"
    run "$PB" rm work
    [ "$status" -eq 0 ]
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
