{
  description = "Adaptive Wi-Fi reconnect daemon for macOS";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [ "aarch64-darwin" "x86_64-darwin" ];
    in
    {
      packages = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          wifi-guardian = pkgs.callPackage ./pkgs/wifi-guardian.nix { };
        in
        {
          inherit wifi-guardian;
          default = wifi-guardian;
        });

      darwinModules.default = import ./module.nix self;
      darwinModules.wifi-guardian = self.darwinModules.default;
    };
}
