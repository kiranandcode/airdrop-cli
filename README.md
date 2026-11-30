# airdrop-cli

Send regular files between two paired Macs over Apple Wireless Direct Link (AWDL). Both ends run this CLI. Files arrive in `~/AirDrop/`. Wi-Fi must be on, the Macs must be nearby and awake, and the receiving user must be logged in. The screen can stay unattended.

## Usage

```sh
airdrop send --to second-mac ./build.zip
ssh second-mac 'airdrop send --to first-mac "/tmp/first file" /tmp/second'
```

The examples use placeholder pairing names `first-mac` and `second-mac`. The paths belong to the Mac running the sender. Success exits zero after the receiver verifies SHA-256 and publishes the file. The CLI reports decimal MB/s per file. Nonzero exit means delivery of the entire batch was not confirmed. Earlier files in a batch can already be present. If the connection drops during the final acknowledgment, check the inbox before retrying.

Only the basename and contents are transferred. Each destination file is private to its owner (0600). Duplicate names fail without overwriting. Use an archive for directories, extended attributes, or executable permissions.

## Transport

The receiver advertises a Bonjour service through `NWListener`. The sender browses with `NWBrowser`, selects the configured name on `awdl0`, and requires that interface for its TCP connection. Both peers enable `includePeerToPeer` and check the negotiated TLS cipher and scoped IPv6 link-local endpoint before exchanging files. The receiver may advertise on other interfaces but rejects file transfers there. Tailscale SSH can start the command. File bytes travel directly over AWDL. [Apple peer-to-peer networking](https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api)

A random 256-bit secret pairs exactly two installations. The connection uses TLS 1.2 with PSK-AES128-GCM-SHA256. A Bonjour name alone grants no access. The receiver streams into a temporary file in the inbox, verifies the sender's digest, syncs, then publishes with a no-overwrite hard link. A force-killed receiver may leave a hidden `.airdrop-UUID` partial file. This is a custom protocol. Finder AirDrop, iOS recipients and Apple ID pairing are outside its scope.

## Install or update

Run from a checkout on each Mac. Building requires Swift and the macOS SDK from Xcode or Command Line Tools. The installer also accepts a compatible prebuilt executable as its third argument. For a fresh pair, run from the first checkout. In the example, SSH resolves `second-mac` and the remote checkout is at `~/airdrop-cli`.

```sh
/usr/bin/openssl rand 32 | ./install.sh first-mac second-mac
ssh -o BatchMode=yes second-mac \
  'cd ~/airdrop-cli && ./install.sh second-mac first-mac' \
  < ~/.config/airdrop-cli/key
```

Keep the key private. Updates reuse the stored key. Re-run the same installer with the same names. It installs `~/.local/bin/airdrop` and starts the per-user LaunchAgent `local.airdrop-cli.receive`. Run it while the user has a GUI login session. Include `~/.local/bin` in the noninteractive SSH PATH or call the executable by its full path.

```sh
launchctl print "gui/$(id -u)/local.airdrop-cli.receive"
tail ~/.config/airdrop-cli/receiver.log
```

For foreground diagnostics, unload the installed job before running `airdrop receive`. Restore it afterward:

```sh
launchctl bootout "gui/$(id -u)/local.airdrop-cli.receive"
~/.local/bin/airdrop receive
# After stopping the foreground receiver:
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/local.airdrop-cli.receive.plist
```

Discovery times out after 30 seconds. Check that the peer is nearby, Wi-Fi is on, the job is running, and the peer name matches its installed name. Existing macOS local-network or firewall restrictions can affect discovery or listening. The tested pair required no setting changes or clicks.

## Transfer measurements

2026-11-30. M4 Air and M5 Pro. Each direction used a separate 100,000,000-byte random file with the installed login receiver. Source and destination SHA-256 values matched independently. Transfer time includes receiver verification and acknowledgment. Command time also includes discovery and TLS setup.

| Direction | Transfer | Throughput | Command time | SHA-256 |
| --- | ---: | ---: | ---: | --- |
| Pro → Air | 12.141 s | 8.24 MB/s | 12.923 s | `9c4678b861686185b3b98cdfa032d6a0d92289bc809aa0fa6cdbee10937c48d7` |
| Air → Pro | 8.980 s | 11.14 MB/s | 9.86 s | `8553079841880f5fb1e36ef8316ea95a9a6a3c21033cb9b337b01606c3a1bdc2` |

Also exercised a multi-file transfer with an empty file and a filename containing a space, and confirmed a second send of the same filename failed.
