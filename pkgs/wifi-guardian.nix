{ lib, stdenvNoCC, bash }:

stdenvNoCC.mkDerivation {
  pname = "wifi-guardian";
  version = "1.3.0";

  src = ../src;

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"
    install -m755 wifi-guardian.sh "$out/bin/wifi-guardian"
    runHook postInstall
  '';

  meta = {
    description = "Adaptive Wi-Fi reconnect daemon for macOS: prefers known Wi-Fi over a personal hotspot, verifies joins actually took, backs off failed networks, never force-disconnects a working session";
    platforms = lib.platforms.darwin;
    mainProgram = "wifi-guardian";
  };
}
