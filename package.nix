{
  lib,
  stdenvNoCC,
  makeWrapper,
  nushell,
  avbroot,
  afsr,
  custota-tool,
  coreutils,
  curl,
  openssh,
  unzip,
  util-linux,
}:
let
  runtimeDeps = [
    nushell
    avbroot
    afsr
    custota-tool
    coreutils
    curl
    openssh
    unzip
    util-linux
  ];
in
stdenvNoCC.mkDerivation {
  pname = "my-avbroot-setup";
  version = "0.1.0";

  src = lib.cleanSourceWith {
    src = ./.;
    filter =
      path: _type:
      let
        base = baseNameOf path;
      in
      !(lib.elem base [
        ".git"
        ".env"
        "result"
        "state"
        "ota"
        "device"
        "official"
        "module"
        "extracted"
        "original"
      ]);
  };

  dontConfigure = true;
  dontBuild = true;

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall

    share="$out/share/my-avbroot-setup"
    mkdir -p "$share/lib" "$out/bin"

    install -Dm755 ota.nu "$share/ota.nu"
    install -Dm644 config.toml "$share/config.toml"
    cp -r lib/. "$share/lib/"

    substituteInPlace "$share/ota.nu" \
      --replace-fail '#!/usr/bin/env nu' '#!${lib.getExe nushell}'

    makeWrapper "${lib.getExe nushell}" "$out/bin/ota" \
      --add-flags "--no-config-file" \
      --add-flags "$share/ota.nu" \
      --set OTA_DEFAULT_CONFIG "$share/config.toml" \
      --prefix PATH : "${lib.makeBinPath runtimeDeps}"

    runHook postInstall
  '';

  meta = {
    description = "Nushell CLI for building and automating verified GrapheneOS OTAs with avbroot";
    license = lib.licenses.gpl3Only;
    platforms = [ "x86_64-linux" ];
    mainProgram = "ota";
  };
}
