# Erlang/OTP at the exact version an upstream Dockerfile pins.
#
# The runtime nixpkgs snapshot carries one definition per OTP major
# (erlang/<major>.nix), pinned to whatever patch release the snapshot was cut
# at. Upstream services pin an exact patch release (`ARG OTP_VERSION=...`) and
# some compile against it exactly: Supavisor v2.10.4 raises at compile time
# unless the ssl application is the exact release it ports from. So the
# per-major definition is kept (and with it the generic builder's per-major
# arguments), but its `version` and source `hash` are replaced by the
# requested release's.
#
# otpSourceHash is the hash of that release's OTP-<version> source tarball
# from github.com/erlang/otp. That is a fixed upstream artifact, resolved per
# version by the release probe `otp_source_hash` and pinned by URL for
# published releases (see pinnedProbes in nix/packages.nix) rather than being
# a hand-maintained pin that would only be right for the newest version.
{
  pkgs,
  runtimeNixpkgsSrc,
  service,
  otpVersion,
  otpSourceHash ? null,
}:
let
  lib = pkgs.lib;
  otpGeneration = lib.head (lib.splitVersion otpVersion);
  runtimeDefinitions = "${runtimeNixpkgsSrc}/pkgs/development/interpreters";
  erlangDefinition = "${runtimeDefinitions}/erlang/${otpGeneration}.nix";
  genericBuilder =
    versionArgs:
    import "${runtimeDefinitions}/erlang/generic-builder.nix" (
      versionArgs
      // {
        version = otpVersion;
        hash = if otpSourceHash != null then otpSourceHash else lib.fakeHash;
        systemdSupport = false;
        wxSupport = pkgs.stdenv.isDarwin;
      }
    );
  erlang =
    if builtins.pathExists erlangDefinition then
      pkgs.callPackage (import erlangDefinition genericBuilder) {
        libx11 = pkgs.xorg.libX11;
        unixodbc = pkgs.unixODBC;
        wxwidgets_3_2 = pkgs.wxGTK32;
      }
    else
      throw "runtime definitions do not provide OTP ${otpGeneration} required by ${service}'s upstream Dockerfile";
in
{
  inherit erlang otpGeneration;
  # The fixed-output source fetch the erlang derivation builds from; its
  # `url` identifies the upstream artifact for hash pinning.
  otpSource = erlang.src;
}
