self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.wifi-guardian;
  system = pkgs.stdenv.hostPlatform.system;
  pkg = self.packages.${system}.wifi-guardian;
in
{
  options.services.wifi-guardian = {
    enable = lib.mkEnableOption "the wifi-guardian adaptive Wi-Fi reconnect daemon";

    user = lib.mkOption {
      type = lib.types.str;
      description = "User to run the guardian as (installed as a per-user LaunchAgent — no sudo needed to run, only to activate this config).";
    };

    interface = lib.mkOption {
      type = lib.types.str;
      default = "en0";
      description = "Wi-Fi interface to manage.";
    };

    hotspotPattern = lib.mkOption {
      type = lib.types.str;
      default = "iPhone|Hotspot";
      description = "Case-insensitive extended-regex matching SSIDs that are personal hotspots. Normally swept last, after every other known network, to spare the phone's battery — except when the last network the Mac actually got onto was itself a hotspot, which means real Wi-Fi is realistically out of range and the hotspot is swept first instead.";
    };

    fastIntervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 15;
      description = "Poll interval while disconnected or otherwise unsettled.";
    };

    slowIntervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "Poll interval once solidly connected — saves battery.";
    };

    weakSignalDbm = lib.mkOption {
      type = lib.types.int;
      default = -75;
      description = "Signal strength (dBm) at/below which the current connection is logged as weak.";
    };

    cooldownSeconds = lib.mkOption {
      type = lib.types.int;
      default = 120;
      description = "How long to skip a network after it fails to join.";
    };

    joinTimeoutSeconds = lib.mkOption {
      type = lib.types.int;
      default = 45;
      description = ''
        Hard cap on a single `networksetup -setairportnetwork` call. That
        command has no timeout of its own and has been observed blocking for
        15-17 minutes against an out-of-range SSID, freezing the whole daemon
        for the duration — it cannot notice a dropped link or retry while
        stuck. A join that will succeed finishes in about 11 seconds, so
        anything past this cap is a hang rather than a slow success.
      '';
    };

    notFoundCooldownSeconds = lib.mkOption {
      type = lib.types.int;
      default = 300;
      description = ''
        How long to skip a network that a scan found but that had vanished by
        the time `networksetup` tried to join it ("Could not find network X").
        No association was attempted, so this is a weaker signal than a real
        join failure. (Networks a scan simply doesn't find are never cooled
        down — re-scanning for them is cheap.)
      '';
    };

    hotspotNotFoundCooldownSeconds = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = ''
        Same, but for personal hotspots, which get a much faster retry. A
        hotspot that is "not found" is the one case where the SSID is very
        likely to be right here and simply not broadcasting yet: an iPhone
        tears down its AP when no client is attached and only brings it back
        when the phone is woken or Instant Hotspot pokes it. Retrying quickly
        is exactly how the guardian catches the phone the moment it starts
        advertising again.
      '';
    };

    verifyTimeoutSeconds = lib.mkOption {
      type = lib.types.int;
      default = 30;
      description = ''
        How long to keep watching for the link to come up after
        `networksetup` returns. It returns before the association has settled,
        and a personal hotspot has to spin its AP up first — joins that
        genuinely succeeded have been observed taking over 20 seconds to show
        a live link. The previous fixed 3-second check raced that, recorded
        real successes as failures, and then cooled down the one network that
        was actually working.
      '';
    };

    cooldownResetCycles = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = ''
        Backoff must never become a lockout. Once this many whole cycles have
        gone by with every known network either failing or cooling down, the
        cooldowns have stopped protecting anything and have become the reason
        the Mac is still offline — so they are all dropped and every network
        gets a fresh chance.
      '';
    };

    allowLiveHop = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Allow the guardian to disassociate from an ALREADY-working connection
        to switch to a stronger or more-preferred one. Off by default:
        disassociating takes a real 5-15s round trip and can sever a live
        SSH/mosh session. When off, the known-Wi-Fi-over-hotspot and
        strong-signal preferences only apply the next time this Mac
        reconnects from scratch.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    launchd.user.agents.wifi-guardian = {
      serviceConfig = {
        ProgramArguments = [ "${pkg}/bin/wifi-guardian" ];
        RunAtLoad = true;
        KeepAlive = true;
        ProcessType = "Background";
        StandardOutPath = "/tmp/wifi-guardian.stdout.log";
        StandardErrorPath = "/tmp/wifi-guardian.stderr.log";
        EnvironmentVariables = {
          WIFI_GUARDIAN_IFACE = cfg.interface;
          WIFI_GUARDIAN_HOTSPOT_PATTERN = cfg.hotspotPattern;
          WIFI_GUARDIAN_FAST_INTERVAL = toString cfg.fastIntervalSeconds;
          WIFI_GUARDIAN_SLOW_INTERVAL = toString cfg.slowIntervalSeconds;
          WIFI_GUARDIAN_WEAK_DBM = toString cfg.weakSignalDbm;
          WIFI_GUARDIAN_COOLDOWN_SECS = toString cfg.cooldownSeconds;
          WIFI_GUARDIAN_NOTFOUND_COOLDOWN_SECS = toString cfg.notFoundCooldownSeconds;
          WIFI_GUARDIAN_HOTSPOT_NOTFOUND_COOLDOWN_SECS = toString cfg.hotspotNotFoundCooldownSeconds;
          WIFI_GUARDIAN_VERIFY_TIMEOUT_SECS = toString cfg.verifyTimeoutSeconds;
          WIFI_GUARDIAN_COOLDOWN_RESET_CYCLES = toString cfg.cooldownResetCycles;
          WIFI_GUARDIAN_JOIN_TIMEOUT_SECS = toString cfg.joinTimeoutSeconds;
          WIFI_GUARDIAN_ALLOW_LIVE_HOP = if cfg.allowLiveHop then "1" else "0";
          WIFI_GUARDIAN_LOG = "/Users/${cfg.user}/.local/var/log/wifi-guardian.log";
          WIFI_GUARDIAN_COOLDOWN_FILE = "/Users/${cfg.user}/.local/var/log/wifi-guardian-cooldown.tsv";
          WIFI_GUARDIAN_LAST_SUCCESS_FILE = "/Users/${cfg.user}/.local/var/log/wifi-guardian-last-success";
        };
      };
    };
  };
}
