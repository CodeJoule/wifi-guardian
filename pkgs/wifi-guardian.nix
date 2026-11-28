{ lib, swiftPackages }:

swiftPackages.stdenv.mkDerivation {
  pname = "wifi-guardian";
  version = "2.1.0";

  src = ../src;

  nativeBuildInputs = [ swiftPackages.swift ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    swiftc -O -swift-version 5 -framework CoreWLAN main.swift -o wifi-guardian
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 wifi-guardian "$out/bin/wifi-guardian"
    runHook postInstall
  '';

  meta = {
    description = "Wi-Fi reconnect daemon for macOS that works with the lid closed: directed CoreWLAN scans for saved networks, prefers real Wi-Fi over a personal hotspot, never force-disconnects a working session";
    platforms = lib.platforms.darwin;
    mainProgram = "wifi-guardian";
  };
}
