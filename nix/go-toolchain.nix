# Go's official compiler archive for the version an upstream go.mod declares.
# Using it avoids both host toolchain downloads and upgrading old releases
# whenever the repository's nixpkgs pin changes, and it builds releases whose
# go.mod requires a Go newer than the pinned nixpkgs ships.
{
  pkgs,
  src,
  service,
  hash,
  cgoEnabled ? false,
}:
let
  inherit (pkgs) lib;
  lines = lib.splitString "\n" (builtins.readFile (src + "/go.mod"));
  toolchainDirective = lib.findFirst (line: lib.hasPrefix "toolchain go" line) null lines;
  goDirective = lib.findFirst (
    line: lib.hasPrefix "go " line
  ) (throw "${service} go.mod has no Go version") lines;
  # The `go` directive is the minimum toolchain GOTOOLCHAIN=local accepts.
  required = lib.removePrefix "go " goDirective;
  declared =
    if toolchainDirective != null then lib.removePrefix "toolchain go" toolchainDirective else required;
  version = if builtins.length (lib.splitString "." declared) == 2 then "${declared}.0" else declared;
  goOS = if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux";
  goArch = if pkgs.stdenv.hostPlatform.isAarch64 then "arm64" else "amd64";
  archive = pkgs.fetchurl {
    url = "https://go.dev/dl/go${version}.${goOS}-${goArch}.tar.gz";
    inherit hash;
  };
  go = pkgs.stdenvNoCC.mkDerivation {
    pname = "go-${service}-toolchain";
    inherit version;
    src = archive;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      mkdir -p $out/share/go $out/bin
      cp -R . $out/share/go/
      ln -s $out/share/go/bin/go $out/bin/go
      ln -s $out/share/go/bin/gofmt $out/bin/gofmt
    '';
    passthru = {
      GOOS = goOS;
      GOARCH = goArch;
      CGO_ENABLED = if cgoEnabled then "1" else "0";
    };
  };
in
{
  inherit
    required
    version
    archive
    go
    ;
}
