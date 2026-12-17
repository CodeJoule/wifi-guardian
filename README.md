# wifi-guardian

A Wi-Fi reconnect daemon for macOS, built for a laptop that's routinely
closed in a bag mid-SSH session. When the Mac drops off Wi-Fi — lid open or
closed — it rejoins a saved network. It uses real Wi-Fi whenever a saved
network is in range; only when none is does it fall back to a personal
hotspot, waking a sleeping iPhone's hotspot with Instant Hotspot. It never
disconnects a working connection to chase a better one.

It's a single Swift binary run as a per-user LaunchAgent.

## How it works

**Finding networks.** On macOS 27, a process without Location Services
permission sees every network name as `<redacted>` — in CoreWLAN,
`system_profiler` and `ipconfig` alike — and a LaunchAgent can't get that
permission. What still works is a *directed* CoreWLAN scan for one name:
it returns a result only if that network is on the air. So each cycle scans
for every saved network by name (about 5s for 14 networks). The scan is
active, so it works with the lid closed, when macOS stops scanning on its
own.

**Waking a sleeping iPhone hotspot.** An iPhone switches its hotspot off
when nothing is connected, so no scan can find it. The guardian then does
what the Wi-Fi menu does: it asks `sharingd` (through Sharing.framework's
private `SFRemoteHotspotSession`) for nearby iPhones on your iCloud account,
asks the best one to turn its hotspot on, and joins with the name and
password the phone sends back. This is private API: it's looked up at
runtime and fails soft if a macOS update changes it.

**Joining.** `networksetup -setairportnetwork`, which reuses the password
macOS already stores. It's run under a timeout (it has been seen hanging for
17 minutes), and a join only counts once the link actually comes up.

**Which network am I on?** macOS won't say. The guardian infers it by
matching the current channel and signal against a directed scan of each
saved network.

**Captive portals.** A login portal (coffee shop, hotel, airport) leaves the
Wi-Fi link up but blocks the internet. While connected, the guardian checks
Apple's captive-portal URL each cycle, as macOS does. The first time a network
turns out to be captive, it saves the portal to
`~/.local/var/log/wifi-guardian-portals/<time>-<network>/`: the redirect chain
and headers, the page as Safari and as macOS's sign-in popup see it, its
scripts and frames, cookies, and an `info.txt` index of every form field and
whether the portal offers WISPr auto-login. It only loads what a browser
would; it never submits a form. The newest 100 captures are kept.

Some portals block the check outright instead of answering it. When the link
is up but the check gets no answer, the guardian logs curl's reason (DNS
failure, timeout, refused) and still looks for a login page: Apple's second
check URL, then the router's own web page. It keeps a capture only if one
of them answers.

## Install (nix-darwin)

```nix
# flake.nix
inputs.wifi-guardian.url = "github:CodeJoule/wifi-guardian";
inputs.wifi-guardian.inputs.nixpkgs.follows = "nixpkgs";

# darwinConfigurations.<host>.modules
[
  inputs.wifi-guardian.darwinModules.default
  {
    services.wifi-guardian = {
      enable = true;
      user = "yourusername";
    };
  }
]
```

Then `darwin-rebuild switch`. It installs as a per-user LaunchAgent
(`RunAtLoad` + `KeepAlive`) — no manual `nohup`, no re-launching after a
reboot or logout.

## Options

| Option | Default | |
|---|---|---|
| `user` | *(required)* | who the LaunchAgent runs as |
| `interface` | `en0` | Wi-Fi interface |
| `hotspotPattern` | `iPhone\|Hotspot` | regex marking SSIDs as last-resort |
| `fastIntervalSeconds` | `15` | poll rate while unsettled |
| `slowIntervalSeconds` | `60` | poll rate once solidly connected |
| `weakSignalDbm` | `-75` | logged as weak at/below this |
| `cooldownSeconds` | `120` | backoff after a failed join |
| `allowLiveHop` | `false` | allow disassociating from a working connection to switch — off because that risk isn't worth it on a machine used for live SSH |

## Logs

`~/.local/var/log/wifi-guardian.log` — state changes only; silence means
steady state. Rotated to `.log.1` at 5 MB. LaunchAgent stdout/stderr land in `/tmp/wifi-guardian.std{out,err}.log`.
