{
  pkgs,
  src,
  version,
  hashes,
}:
let
  inherit (pkgs) lib;
  toolchain = import ../go-toolchain.nix {
    inherit pkgs src;
    service = "auth";
    hash = hashes.go_toolchain_hash or lib.fakeHash;
  };
  inherit (toolchain) go;
  goArchive = toolchain.archive;
  package = (pkgs.buildGoModule.override { inherit go; }) {
    pname = "auth";
    inherit src version;
    vendorHash = hashes.vendor_hash or lib.fakeHash;
    env.CGO_ENABLED = "0";
    subPackages = [ "." ];
    doCheck = false; # The release workflow exercises the real Auth/DB integration.
    ldflags = [
      "-s"
      "-w"
      "-X github.com/supabase/auth/internal/utilities.Version=${version}"
    ];
    postInstall = ''
      if [ -f $out/bin/gotrue ]; then mv $out/bin/gotrue $out/bin/auth; fi
      ln -s auth $out/bin/gotrue
    '';
  };
in
{
  runtime = package;
  probeOrder = [
    "go_toolchain_hash"
    "vendor_hash"
  ];
  dependencyProbes = {
    go_toolchain_hash = goArchive;
    vendor_hash = package.goModules;
  };
  # go_toolchain_hash is a flat download of the official Go release archive:
  # its bytes are fixed by go.dev for the exact version/OS/arch, so it can be
  # pinned to a published release (by URL, so a recipe change that moves it
  # to a different URL is never wrongly blocked). vendor_hash is Go's
  # vendorHash, derived by the Go toolchain from go.sum through the module
  # proxy; it is tooling-dependent and must keep re-resolving on every build.
  pinnedProbes = {
    go_toolchain_hash = goArchive.url;
  };
}
