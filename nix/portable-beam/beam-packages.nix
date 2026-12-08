# BEAM package set for the Pooler, Realtime and Analytics builds.
#
# `erlang` comes from the runtime nixpkgs snapshot (it is the OTP version the
# upstream Dockerfile pins), while `pkgs` is the older shared build snapshot.
# Invariant: rebar3 must come from the same snapshot as erlang. rebar3
# bootstraps itself with the OTP it is built against, and a rebar3 release
# older than that OTP fails to compile on it (rebar3 3.25.0 aborts on OTP 29).
# Both rebar3 and rebar3WithPlugins are replaced because buildRebar3 and
# rebar3Relx consume the latter, which would otherwise keep the build
# snapshot's rebar3.
{
  pkgs,
  erlang,
  runtimeNixpkgsSrc,
}:
(pkgs.beam.packagesWith erlang).extend (
  _final: previous:
  let
    runtimeRebar3 =
      previous.callPackage "${runtimeNixpkgsSrc}/pkgs/development/tools/build-managers/rebar3"
        { };
  in
  {
    # Rebar's package-level Common Test suite is unrelated to the service
    # artifact and has a known temp-directory collision when CI builds several
    # BEAM targets concurrently. Service compilation and smoke tests stay on.
    rebar3 = runtimeRebar3.rebar3.overrideAttrs (_: {
      doCheck = false;
    });
    inherit (runtimeRebar3) rebar3WithPlugins;
  }
)
