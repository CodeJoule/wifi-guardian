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
      description = "Case-insensitive extended-regex matching SSIDs that are personal hotspots — always tried last, after every other known network.";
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

    blindCooldownSeconds = lib.mkOption {
      type = lib.types.int;
      default = 600;
      description = ''
        How long to skip a network after a *blind* join attempt fails. macOS
        only reports scan results while associated, so when disconnected the
        guardian sweeps the whole preferred list blind — most of which is
        simply somewhere else entirely. Failures there mean much less than a
        failure on a network we actually saw, so they back off far harder to
        keep the sweep from running back-to-back forever.
      '';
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

    sweepBudgetSeconds = lib.mkOption {
      type = lib.types.int;
      default = 180;
      description = ''
        Cap on how long one blind sweep may spend on non-hotspot networks
        before the hotspot tier gets its turn. Hotspots are still tried last,
        but a long preferred list of out-of-range APs must not starve the one
        network actually in range.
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
          WIFI_GUARDIAN_BLIND_COOLDOWN_SECS = toString cfg.blindCooldownSeconds;
          WIFI_GUARDIAN_JOIN_TIMEOUT_SECS = toString cfg.joinTimeoutSeconds;
          WIFI_GUARDIAN_SWEEP_BUDGET_SECS = toString cfg.sweepBudgetSeconds;
          WIFI_GUARDIAN_ALLOW_LIVE_HOP = if cfg.allowLiveHop then "1" else "0";
          WIFI_GUARDIAN_LOG = "/Users/${cfg.user}/.local/var/log/wifi-guardian.log";
          WIFI_GUARDIAN_COOLDOWN_FILE = "/Users/${cfg.user}/.local/var/log/wifi-guardian-cooldown.tsv";
        };
      };
    };
  };
}
