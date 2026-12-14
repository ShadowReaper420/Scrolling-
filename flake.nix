{
  description = "scrolling++: a scrolling Hyprland layout where every column has its own inner layout";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAll (pkgs: rec {
        hypr-column-frames = pkgs.callPackage ./nix/package.nix { };
        default = hypr-column-frames;
      });

      homeManagerModules = rec {
        scrollingpp = ./nix/hm-module.nix;
        default = scrollingpp;
      };

      checks = forAll (
        pkgs:
        let
          test =
            lua:
            pkgs.runCommand "scrollingpp-test-${lua.pname or lua.name}" { } ''
              cd ${self}
              ${lua}/bin/lua tests/columns_test.lua columns.lua | tee $out
              grep -q "ALL PASSED" $out
            '';
        in
        {
          lua5_4 = test pkgs.lua5_4;
          luajit = test pkgs.luajit;
          frames = self.packages.${pkgs.stdenv.hostPlatform.system}.hypr-column-frames;
        }
      );

      formatter = forAll (pkgs: pkgs.nixfmt);
    };
}
