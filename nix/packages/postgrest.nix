# Darwin uses the exact upstream release binary and a pinned portable libpq.
# Supabase's fork binaries (odd majors) additionally link Homebrew's Botan, which
# a bare macOS host does not have. Botan encodes its minor version in the dylib
# name because its ABI is not stable across minors, so a different Botan would
# not load. The release records the exact version the binary was linked against
# (botanVersion) and this rebuilds that exact Botan release from source to
# bundle next to libpq. Upstream binaries link no Botan and skip all of this.
{
  pkgs,
  version,
  assetUrl,
  assetHash,
  botanVersion ? null,
  hashes ? { },
}:
let
  inherit (pkgs) lib;
  repoScripts = import ../repo-scripts.nix { inherit (pkgs) lib; };
  hasBotan = botanVersion != null;
  botanMinor = if hasBotan then builtins.elemAt (lib.splitString "." botanVersion) 1 else null;
  botanSourceUrl = "https://botan.randombit.net/releases/Botan-${botanVersion}.tar.xz";
  botanSource = pkgs.fetchurl {
    url = botanSourceUrl;
    hash = hashes.botan_source_hash or lib.fakeHash;
  };
  # nixpkgs' botan3 recipe with the release's exact source. The recipe carries
  # no patches, and the test suite is skipped: this only has to produce the
  # shared library the binary links.
  botan = pkgs.botan3.overrideAttrs (_: {
    version = botanVersion;
    src = botanSource;
    doCheck = false;
  });
  runtime = pkgs.stdenv.mkDerivation {
    pname = "postgrest-portable";
    inherit version;
    src = pkgs.fetchurl {
      url = assetUrl;
      hash = assetHash;
    };
    sourceRoot = ".";
    dontBuild = true;
    dontFixup = true;
    nativeBuildInputs = [
      pkgs.file
      pkgs.python3
      pkgs.darwin.sigtool
    ];
    installPhase = ''
      mkdir -p $out/bin $out/lib
      install -m 0755 postgrest $out/bin/postgrest
      cp -L ${pkgs.libpq}/lib/libpq.5*.dylib $out/lib/libpq.5.dylib
      chmod u+w $out/lib/libpq.5.dylib
      ${lib.optionalString hasBotan ''
        botan_dylib=$out/lib/libbotan-3.${botanMinor}.dylib
        cp -L ${botan.out}/lib/libbotan-3.${botanMinor}.dylib $botan_dylib
        chmod u+w $botan_dylib
        # The binary already links the macOS system libz (an allowed host
        # library), so Botan uses it too instead of Nix's zlib.
        otool -L $botan_dylib \
          | awk 'NR > 1 && $1 ~ "^${pkgs.zlib}/" { print $1 }' \
          | while IFS= read -r dep; do
            install_name_tool -change "$dep" /usr/lib/libz.1.dylib $botan_dylib
          done
        # Botan needs Nix's libc++ (it targets macOS 11.3), which refers to
        # libc++abi by a versioned symlink. The closure completion in the
        # fixup copies symlinks as-is and would leave that one dangling, so
        # bundle libc++abi as a real file first.
        cp -L ${pkgs.libcxx}/lib/libc++abi.1.0.dylib $out/lib/libc++abi.1.dylib
        chmod u+w $out/lib/libc++abi.1.dylib
      ''}
      otool -L $out/bin/postgrest \
        | awk 'NR > 1 && ($1 ~ "^/opt/homebrew/" || $1 ~ "^/usr/local/") { print $1 }' \
        | while IFS= read -r dep; do
          install_name_tool -change "$dep" "@rpath/$(basename "$dep")" $out/bin/postgrest
        done
      install_name_tool -add_rpath '@executable_path/../lib' $out/bin/postgrest
      ${pkgs.bash}/bin/bash ${repoScripts.portableDarwinFixup}/scripts/portable-darwin-fixup.sh $out
    '';
  };
in
assert pkgs.stdenv.hostPlatform.isDarwin;
{
  inherit runtime;
  # The release asset (assetUrl / assetHash) is resolved and pinned directly
  # by the release workflow before this flake ever evaluates. Only the Botan
  # source, when the binary needs one, is probed: it is a flat download of the
  # official release tarball, fixed by botan.randombit.net for that version, so
  # it is pinned to a published release by URL.
  probeOrder = lib.optional hasBotan "botan_source_hash";
  dependencyProbes = lib.optionalAttrs hasBotan { botan_source_hash = botanSource; };
  pinnedProbes = lib.optionalAttrs hasBotan { botan_source_hash = botanSourceUrl; };
}
