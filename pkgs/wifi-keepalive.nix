{ lib, stdenvNoCC }:

# Compiled via the system's Xcode Command Line Tools swiftc, not a
# nixpkgs-provided Swift toolchain: building against IOKit/Foundation from
# inside Nix's build sandbox on macOS doesn't have a clean path to the
# system SDK, and this is a two-file helper, not something worth fighting
# the sandbox for. __noChroot opts this derivation out of the sandbox so it
# can shell out to /usr/bin/swiftc directly.
stdenvNoCC.mkDerivation {
  pname = "wifi-keepalive";
  version = "1.0.0";

  src = ../src;

  __noChroot = true;

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    /usr/bin/swiftc -O wifi-keepalive.swift -o wifi-keepalive
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"
    cp wifi-keepalive "$out/bin/wifi-keepalive"
    runHook postInstall
  '';

  meta = {
    description = "Declares an IOKit remote-user-activity assertion so macOS doesn't throttle Wi-Fi scanning/joining while the lid is closed";
    platforms = lib.platforms.darwin;
  };
}
