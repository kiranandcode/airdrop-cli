#!/bin/bash
# First install reads a 32-byte pairing key on stdin. Updates reuse that key.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "Usage: ./install.sh LOCAL-NAME PEER-NAME [BUILT-BINARY]" >&2
    exit 2
fi
for name in "$1" "$2"; do
    [[ "$name" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || { echo "Invalid Mac name" >&2; exit 2; }
done
[[ "$1" != "$2" ]] || { echo "Local and peer names must differ" >&2; exit 2; }
config="$HOME/.config/airdrop-cli"
bin="$HOME/.local/bin"
label=local.airdrop-cli.receive
agents="$HOME/Library/LaunchAgents"
job="gui/$(id -u)/$label"
mkdir -p "$bin" "$config" "$agents"
work=$(mktemp -d "$config/.install.XXXXXX")
trap 'rm -rf "$work"' EXIT
if [[ $# == 3 ]]; then
    cp "$3" "$work/airdrop"
else
    xcrun swiftc -target "$(uname -m)-apple-macos14.0" -O Transport.swift main.swift -o "$work/airdrop"
fi
chmod 700 "$work/airdrop"
"$work/airdrop" --help >/dev/null
if [[ ! -e "$config/key" ]]; then
    [[ ! -t 0 ]] || { echo "Supply a 32-byte pair key on stdin" >&2; exit 1; }
    cat > "$work/key"
    [[ $(wc -c < "$work/key") -eq 32 ]] || { echo "Expected 32 key bytes" >&2; exit 1; }
    ln "$work/key" "$config/key"
fi
[[ $(wc -c < "$config/key") -eq 32 ]] || { echo "Invalid stored key" >&2; exit 1; }
printf '%s\n' "$1" > "$work/name"
printf '%s\n' "$2" > "$work/peer"
plist="$work/$label.plist"
plutil -create xml1 "$plist"
plutil -insert Label -string "$label" "$plist"
plutil -insert ProgramArguments -xml '<array/>' "$plist"
plutil -insert ProgramArguments.0 -string "$bin/airdrop" "$plist"
plutil -insert ProgramArguments.1 -string receive "$plist"
plutil -insert KeepAlive -bool YES "$plist"
plutil -insert StandardErrorPath -string "$config/receiver.log" "$plist"
if launchctl print "$job" >/dev/null 2>&1; then launchctl bootout "$job"; fi
mv -f "$work/airdrop" "$bin/airdrop"
mv -f "$work/name" "$config/name"
mv -f "$work/peer" "$config/peer"
mv -f "$plist" "$agents/$label.plist"
launchctl bootstrap "gui/$(id -u)" "$agents/$label.plist"
launchctl print "$job" >/dev/null
echo "Installed $bin/airdrop. Inbox is $HOME/AirDrop."
