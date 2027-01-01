{
  description = "luister: a small music player for the terminal";

  inputs.oblong.url = "github:undrscores/oblong"; # only the test uses it, and its uwc
  inputs.nixpkgs.follows = "oblong/nixpkgs";

  outputs =
    {
      self,
      nixpkgs,
      oblong,
    }:
    let
      each = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
      commit = self.shortRev or self.dirtyShortRev or null;
    in
    {
      packages = each (system: {
        default = nixpkgs.legacyPackages.${system}.callPackage ./nix/package.nix { inherit commit; };
      });
      nixosModules.default = import ./nix/module.nix self;
      checks = each (system: {
        session = nixpkgs.legacyPackages.${system}.callPackage ./nix/test.nix {
          modules = [
            oblong.inputs.uwc.nixosModules.default
            oblong.nixosModules.default
            self.nixosModules.default
          ];
        };
      });
      devShells = each (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            inputsFrom = [ self.packages.${system}.default ];
            packages = [ pkgs.zig ];
          };
        }
      );
    };
}
