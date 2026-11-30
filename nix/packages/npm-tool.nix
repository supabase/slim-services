# npm and pnpm before 12 publish self-contained JavaScript CLI tarballs with
# bundled dependencies. pnpm 12 publishes a native executable per platform in
# `@pnpm/exe.<target>`; the `pnpm` tarball keeps only a launcher and the
# `dist/` payload (bundled node-gyp) that the binary resolves beside itself.
{
  pkgs,
  nodejs,
  name,
  version,
  hash,
  nativeHash ? pkgs.lib.fakeHash,
}:
let
  inherit (pkgs) lib stdenv;
  host = stdenv.hostPlatform;
  archive = pkgs.fetchurl {
    url = "https://registry.npmjs.org/${name}/-/${name}-${version}.tgz";
    inherit hash;
  };
  usesNativeBinary = name == "pnpm" && lib.versionAtLeast version "12";
  # The glibc build on Linux, matching the libc pnpm resolves optional
  # dependencies for; the musl build would select musl native packages.
  nativeTarget = "${if host.isDarwin then "darwin" else "linux"}-${
    if host.isAarch64 then "arm64" else "x64"
  }";
  nativeArchive =
    if usesNativeBinary then
      pkgs.fetchurl {
        url = "https://registry.npmjs.org/@pnpm/exe.${nativeTarget}/-/exe.${nativeTarget}-${version}.tgz";
        hash = nativeHash;
      }
    else
      null;
  scriptPackage = pkgs.stdenvNoCC.mkDerivation {
    pname = name;
    inherit version;
    src = archive;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
            mkdir -p $out/libexec $out/bin
            cp -R . $out/libexec/${name}
            cat > $out/bin/${name} <<SH
      #!${pkgs.runtimeShell}
      exec ${nodejs}/bin/node $out/libexec/${name}/bin/${
        if name == "npm" then "npm-cli.js" else "pnpm.cjs"
      } "\$@"
      SH
            chmod +x $out/bin/${name}
    '';
  };
  # Mirrors pnpm's own install.js: the native binary replaces the wrapper's
  # placeholder `pnpm`, next to the `dist/` payload it looks up.
  nativePackage = stdenv.mkDerivation {
    pname = name;
    inherit version;
    src = archive;
    nativeBuildInputs = lib.optional host.isLinux pkgs.autoPatchelfHook;
    buildInputs = lib.optional host.isLinux stdenv.cc.cc.lib;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
            mkdir -p $out/libexec $out/bin
            cp -R . $out/libexec/pnpm
            tar -xzf ${nativeArchive} -C "$TMPDIR" package/pnpm
            install -m 0755 "$TMPDIR/package/pnpm" $out/libexec/pnpm/pnpm
            ${lib.optionalString host.isLinux ''autoPatchelf $out/libexec/pnpm/pnpm''}
            cat > $out/bin/pnpm <<SH
      #!${pkgs.runtimeShell}
      exec $out/libexec/pnpm/pnpm "\$@"
      SH
            chmod +x $out/bin/pnpm
    '';
  };
in
{
  inherit archive nativeArchive;
  package = if usesNativeBinary then nativePackage else scriptPackage;
}
