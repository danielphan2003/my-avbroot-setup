{
  description = "Nushell tooling for building and automating verified GrapheneOS OTAs with avbroot";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    systems.url = "github:nix-systems/x86_64-linux";
  };

  outputs =
    {
      self,
      nixpkgs,
      systems,
    }:
    let
      inherit (nixpkgs) lib;
      eachSystem = lib.genAttrs (import systems);

      mkPrebuiltZip =
        pkgs:
        {
          pname,
          version,
          url,
          hash,
          description,
          homepage,
        }:
        pkgs.stdenv.mkDerivation {
          inherit pname version;
          src = pkgs.fetchurl { inherit url hash; };
          nativeBuildInputs = [
            pkgs.autoPatchelfHook
            pkgs.unzip
          ];
          buildInputs = [ pkgs.stdenv.cc.cc.lib ];
          sourceRoot = ".";
          installPhase = ''
            runHook preInstall
            install -Dm755 ${pname} "$out/bin/${pname}"
            runHook postInstall
          '';
          meta = {
            inherit description homepage;
            license = lib.licenses.gpl3Plus;
            platforms = [ "x86_64-linux" ];
            mainProgram = pname;
          };
        };
    in
    {
      overlays = {
        default = self.overlays.my-avbroot-setup;
        my-avbroot-setup = final: _prev: {
          afsr = mkPrebuiltZip final {
            pname = "afsr";
            version = "2.2.0";
            url = "https://github.com/chenxiaolong/afsr/releases/download/v2.2.0/afsr-2.2.0-x86_64-unknown-linux-gnu.zip";
            hash = "sha256-VBWR68yZPSGgE8zsCJ59pxFMCUlHz6iFln1mxhCJapw=";
            description = "Android filesystem image reader/extractor";
            homepage = "https://github.com/chenxiaolong/afsr";
          };

          custota-tool = mkPrebuiltZip final {
            pname = "custota-tool";
            version = "6.12";
            url = "https://github.com/chenxiaolong/Custota/releases/download/v6.12/custota-tool-6.12-x86_64-unknown-linux-gnu.zip";
            hash = "sha256-BvYZiea59j6oqGL7uUDP+gm3zLeLJZvVF6a8o6V+3HM=";
            description = "Custota OTA metadata signing CLI";
            homepage = "https://github.com/chenxiaolong/Custota";
          };

          my-avbroot-setup = final.callPackage ./package.nix { };
        };
      };

      packages = eachSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ self.overlays.default ];
          };
        in
        {
          inherit (pkgs) afsr custota-tool my-avbroot-setup;
          default = pkgs.my-avbroot-setup;
        }
      );

      devShells = eachSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ self.overlays.default ];
          };
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.nushell
              pkgs.avbroot
              pkgs.afsr
              pkgs.custota-tool
              pkgs.curl
              pkgs.unzip
              pkgs.openssh
              pkgs.util-linux
              pkgs.coreutils
            ];
          };
        }
      );
    };
}
