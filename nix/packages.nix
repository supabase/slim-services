{ inputs }:
let
  inherit (inputs)
    nixpkgs
    runtime-nixpkgs
    rust-overlay
    release
    upstream
    ;
  releaseData = builtins.fromJSON (builtins.readFile "${release}/release.json");
  hasReleaseRootfs = builtins.pathExists "${release}/rootfs";
  # Image packaging is explicit in the release input created by
  # build-image-from-artifact.sh. Archives carry rootfs plus archive metadata
  # only, so they never enter this branch.
  hasReleaseImage = hasReleaseRootfs && releaseData ? image_tag;
  releaseHashes = releaseData.hashes or { };
  releaseService =
    releaseData.service
      or (if hasReleaseRootfs then "artifact" else throw "release.json must define service");
  releaseVersion =
    releaseData.version
      or (if hasReleaseRootfs then "dev" else throw "release.json must define version");
  releaseSourcePath = "${release}/source";
  hasReleaseSource = builtins.pathExists "${releaseSourcePath}/.";
  releaseSource =
    if hasReleaseSource then
      builtins.path {
        path = releaseSourcePath;
        name = "release-source";
      }
    else
      null;
  # Only services whose packaged launcher contract intentionally mirrors the
  # image runtime profile receive these defaults. Some runtime.env files are
  # smoke-test inputs rather than production defaults (for example Mailpit).
  runtimeProfileServices = [
    "analytics"
    "auth"
    "pgmeta"
    "pooler"
    "postgrest"
    "realtime"
    "storage"
    "studio"
  ];
  requireReleaseSource =
    if releaseSource != null then
      releaseSource
    else
      throw "release input must contain source/ for ${releaseService}";
  hash = name: releaseHashes.${name} or null;

  # Nix's downloader settings (connect-timeout, filetransfer-*) do not reach
  # fixed-output builders, so a stalled npm tarball transfer in
  # prefetch-npm-deps (isahc/libcurl, no timeouts) hung a release job for 4h.
  # The patch makes a stall fail fast so the fetcher's own retry recovers.
  # fetchNpmDeps takes prefetch-npm-deps from the final package set, so
  # replacing it here also reaches buildNpmPackage. Both nixpkgs pins need it:
  # portable-node/package-set.nix builds Node services from either one.
  boundedNpmFetchOverlay = final: prev: {
    prefetch-npm-deps = prev.prefetch-npm-deps.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ./patches/prefetch-npm-deps-timeouts.patch ];
    });
  };

  mkPackages =
    system:
    let
      pkgs = import nixpkgs {
        inherit system;
        overlays = [
          (import rust-overlay)
          boundedNpmFetchOverlay
        ];
      };
      inherit (pkgs) lib;
      repoScripts = import ./repo-scripts.nix { inherit lib; };
      runtimePkgs = import runtime-nixpkgs {
        inherit system;
        overlays = [ boundedNpmFetchOverlay ];
      };
      nodeMajor = releaseData.nodeMajor or 24;
      # Studio's pnpm enforces the root engines.node; honour its lower bound.
      sourceEngines =
        if releaseService == "studio" && releaseSource != null && builtins.pathExists (releaseSource + "/package.json") then
          (builtins.fromJSON (builtins.readFile (releaseSource + "/package.json"))).engines.node or null
        else
          null;
      engineMatch = if sourceEngines == null then null else builtins.match ".*>=([0-9][0-9.]*).*" sourceEngines;
      minNodeVersion = if engineMatch == null then null else builtins.head engineMatch;
      nodePkgs = import ./portable-node/package-set.nix {
        inherit pkgs runtimePkgs nodeMajor minNodeVersion;
      };
      runtimeEnvFile = "${toString ../services}/${releaseService}/runtime.env";
      useRuntimeProfile = lib.elem releaseService runtimeProfileServices;
      runtimeEnvAssignments =
        if useRuntimeProfile && builtins.pathExists runtimeEnvFile then
          map
            (
              line:
              let
                match = builtins.match "([A-Za-z_][A-Za-z0-9_]*)=(.*)" line;
              in
              if match == null then
                throw "invalid runtime.env entry in ${runtimeEnvFile}: ${line}"
              else
                {
                  name = builtins.elemAt match 0;
                  value = builtins.elemAt match 1;
                }
            )
            (
              lib.filter
                (line: line != "" && !(lib.hasPrefix "#" line))
                (lib.splitString "\n" (builtins.readFile runtimeEnvFile))
            )
        else
          [ ];
      runtimeProfile =
        if runtimeEnvAssignments == [ ] then
          null
        else
          pkgs.writeText "${releaseService}-runtime-env.sh" (
            ''
              #!/bin/sh
              # Defaults shared with the derived image's runtime.env. A set
              # variable, including an explicitly empty value, always wins.
            ''
            + lib.concatMapStrings (
              entry:
              ''
                if [ -z "''${${entry.name}+x}" ]; then
                  export ${entry.name}=${lib.escapeShellArg entry.value}
                fi
              ''
            ) runtimeEnvAssignments
          );
      common = {
        inherit pkgs;
        serviceVersion = releaseVersion;
        src = requireReleaseSource;
      };
      beamArgs = common // {
        runtimeNixpkgsSrc = runtime-nixpkgs;
        upstreamDockerfile = builtins.readFile "${requireReleaseSource}/Dockerfile";
        portableBeam = ../nix/portable-beam;
        mixDepsHash = hash "mix_deps_hash";
        otpSourceHash = hash "otp_source_hash";
      };
      realtimeSet = import ../services/realtime/nix/default.nix beamArgs;
      analyticsSet = import ../services/analytics/nix/default.nix (
        beamArgs
        // {
          rustOverlaySrc = rust-overlay;
          explorerNifHash = hash "explorer_nif_hash";
          sqlFmtNifHash = hash "sql_fmt_nif_hash";
        }
      );
      poolerSet = import ../services/pooler/nix/default.nix beamArgs;
      authSet = import ./packages/auth.nix {
        inherit pkgs;
        src = requireReleaseSource;
        version = releaseVersion;
        hashes = releaseHashes;
      };
      pgmetaSet = import ./packages/pgmeta.nix {
        pkgs = nodePkgs;
        inherit nodeMajor;
        src = requireReleaseSource;
        version = releaseVersion;
        hashes = releaseHashes;
      };
      storageSet = import ./packages/storage.nix {
        pkgs = nodePkgs;
        inherit nodeMajor;
        src = requireReleaseSource;
        version = releaseVersion;
        hashes = releaseHashes;
        npmVersion = releaseData.npmVersion or (throw "storage release requires npmVersion");
      };
      studioSet = import ./packages/studio.nix {
        pkgs = nodePkgs;
        inherit nodeMajor;
        src = requireReleaseSource;
        version = releaseVersion;
        hashes = releaseHashes;
        pnpmVersion = releaseData.pnpmVersion or (throw "studio release requires pnpmVersion");
        studioFramework = releaseData.studioFramework or (throw "studio release requires studioFramework");
        inherit runtimePkgs;
      };
      postgrestSet = import ./packages/postgrest.nix {
        inherit pkgs;
        version = releaseVersion;
        assetUrl = releaseData.assetUrl or (throw "postgrest release requires assetUrl");
        assetHash = releaseData.assetHash or (throw "postgrest release requires assetHash");
        botanVersion = releaseData.botanVersion or null;
        hashes = releaseHashes;
      };
      # Edge Runtime's source flake owns its nixpkgs input. Reuse that exact
      # package set so its Rust toolchain and native dependency versions stay
      # tied to the release lock rather than to this flake's shared tools.
      edgePkgs =
        if upstream ? inputs && upstream.inputs ? nixpkgs then
          upstream.inputs.nixpkgs.legacyPackages.${system}
        else
          pkgs;
      edgeRuntime = import ../services/edge-runtime/nix/edge-runtime.nix (
        (builtins.removeAttrs common [ "pkgs" ])
        // {
          rustPlatform = edgePkgs.rustPlatform;
          inherit (edgePkgs)
            lib
            stdenv
            openblas
            onnxruntime
            pkg-config
            patchelf
            curl
            fetchurl
            cmake
            openssl
            zstd
            ;
          v8ArchiveHash = hash "v8_archive_hash";
          v8BindingHash = hash "v8_binding_hash";
          cargoHash = hash "cargo_hash";
        }
      );
      imgproxySet = import ../services/imgproxy/nix/default.nix {
        inherit pkgs;
        serviceVersion = releaseVersion;
        sourceRepository = releaseData.sourceRepository;
        sourceCommit = releaseData.source.commit;
        sourceHash = releaseData.source.fetch_from_github_hash;
        vendorHash = releaseHashes.vendorHash or releaseData.source.vendorHash or pkgs.lib.fakeHash;
        goToolchainHash = releaseHashes.go_toolchain_hash or pkgs.lib.fakeHash;
      };
      postgresMajor =
        let
          major = releaseData.postgresMajor or (throw "postgres release document must set postgresMajor");
        in
        if
          builtins.elem major [
            "15"
            "17"
            "orioledb-17"
          ]
        then
          major
        else
          throw "postgres release must select major 15, 17, or orioledb-17 (got ${major})";
      hasPostgresNixpkgs =
        upstream ? inputs
        && upstream.inputs ? nixpkgs
        && builtins.pathExists "${requireReleaseSource}/nix/nixpkgs.nix";
      postgresPkgs =
        if hasPostgresNixpkgs then
          let
            upstreamNixpkgs = import "${requireReleaseSource}/nix/nixpkgs.nix" {
              self = upstream;
              inputs = upstream.inputs;
            };
          in
          (upstreamNixpkgs.perSystem { inherit system; })._module.args.pkgs
        else
          pkgs;
      postgresPackages = import ../services/postgres/nix/packages/postgres.nix {
        pkgs = postgresPkgs;
        upstream = requireReleaseSource;
        postgresqlPackages = upstream.packages.${system};
        rustBin = upstream.inputs.rust-overlay.lib.mkRustBin { } postgresPkgs;
        portablePostgres = ./portable-postgres;
        nixpkgsRevision = if hasPostgresNixpkgs then upstream.inputs.nixpkgs.rev else nixpkgs.rev or null;
      };
      postgresPortable =
        postgresPkgs.callPackage ../services/postgres/nix/packages/postgres-portable.nix
          {
            upstream = requireReleaseSource;
            portablePostgres = ./portable-postgres;
            psql_cli =
              if postgresMajor == "15" then
                postgresPackages.legacyPackages.psql_15_cli
              else if postgresMajor == "orioledb-17" then
                postgresPackages.legacyPackages.psql_orioledb-17_cli
              else
                null;
            psql_17_cli = if postgresMajor == "17" then postgresPackages.legacyPackages.psql_17_cli else null;
            postgres_major = postgresMajor;
          };
      portableNode = import ./portable-node/default.nix {
        pkgs = nodePkgs;
        inherit nodeMajor;
      };
      archive =
        if hasReleaseRootfs then
          import ./archive.nix {
            inherit pkgs;
            rootfs = "${release}/rootfs";
            name = releaseData.archive_prefix or releaseService;
          }
        else
          null;
      image =
        if
          hasReleaseImage
          && builtins.elem system [
            "x86_64-linux"
            "aarch64-linux"
          ]
        then
          import ./images/default.nix {
            inherit pkgs;
            service = releaseService;
            rootfs = "${release}/rootfs";
            tag = releaseData.image_tag;
            identity = releaseData.identity or { };
            labels = releaseData.labels or { };
          }
        else
          null;
      selected =
        if releaseService == "realtime" then
          realtimeSet.realtime
        else if releaseService == "analytics" then
          analyticsSet.logflare
        else if releaseService == "pooler" then
          poolerSet.supavisor
        else if releaseService == "auth" then
          authSet.runtime
        else if releaseService == "pgmeta" then
          pgmetaSet.runtime
        else if releaseService == "storage" then
          storageSet.runtime
        else if releaseService == "studio" then
          studioSet.runtime
        else if releaseService == "postgrest" then
          postgrestSet.runtime
        else if releaseService == "edge-runtime" then
          edgeRuntime
        else if releaseService == "imgproxy" then
          imgproxySet.imgproxy
        else if releaseService == "postgres" then
          postgresPortable
        else if releaseService == "portable-node" then
          portableNode
        else
          throw "unsupported native release service: ${releaseService}";
      # Runtime pruning belongs to the Nix output so every consumer (archive,
      # image, or direct artifact export) sees the same final tree. The helper
      # also copies the repository's license notices before removing
      # documentation, so it runs from a snapshot with that exact layout.
      runtime =
        if hasReleaseRootfs then
          archive
        else
          pkgs.runCommand "${releaseService}-runtime"
            {
              nativeBuildInputs = with pkgs; [
                bash
                coreutils
                file
                findutils
                gawk
                gnugrep
                gnused
              ];
            }
            ''
              mkdir -p "$out"
              cp -a ${selected}/. "$out/"
              chmod -R u+w "$out"
              ${pkgs.bash}/bin/bash ${repoScripts.pruneRuntimeTree}/scripts/prune-runtime-tree.sh "$out"
              ${lib.optionalString (runtimeProfile != null) ''
                install -m 0644 ${runtimeProfile} "$out/bin/.runtime-env.sh"

                # Source the same defaults used by image assembly from every
                # shell launcher. Keep this as a small in-place wrapper so
                # release scripts retain their normal argument and signal
                # behavior.
                for launcher in "$out"/bin/*; do
                  [ -f "$launcher" ] || continue
                  [ "$(basename "$launcher")" = ".runtime-env.sh" ] && continue
                  first_line="$(head -n 1 "$launcher" 2>/dev/null || true)"
                  case "$first_line" in
                    '#!'*'/sh'*) ;;
                    *) continue ;;
                  esac
                  grep -q 'SLIM_RUNTIME_PROFILE=' "$launcher" 2>/dev/null && continue
                  temporary="$(mktemp "$launcher.runtime-env.XXXXXX")"
                  printf '%s\n' "$first_line" >"$temporary"
                  cat ${../nix/source-runtime-env.sh} >>"$temporary"
                  tail -n +2 "$launcher" >>"$temporary"
                  chmod 0755 "$temporary"
                  mv -f "$temporary" "$launcher"
                done

                # Auth and PostgREST are direct binaries rather than shell
                # releases. Give them the same profile through a thin wrapper;
                # the image assembly copies the hidden real binary alongside
                # it. Other direct binaries have no runtime.env profile.
                entrypoint="$out/bin/${releaseService}"
                if [ -x "$entrypoint" ] && file "$entrypoint" 2>/dev/null | grep -Eq 'ELF|Mach-O'; then
                  mv "$entrypoint" "$out/bin/.${releaseService}-wrapped"
                  cat >"$entrypoint" <<'WRAPPER'
              #!/bin/sh
              case "$0" in
                */*) SLIM_RUNTIME_DIR=''${0%/*} ;;
                *) SLIM_RUNTIME_DIR=. ;;
              esac
              SLIM_RUNTIME_DIR="$(CDPATH="" cd -- "$SLIM_RUNTIME_DIR" && pwd -P)"
              SLIM_RUNTIME_PROFILE="$SLIM_RUNTIME_DIR/.runtime-env.sh"
              if [ -r "$SLIM_RUNTIME_PROFILE" ]; then
                . "$SLIM_RUNTIME_PROFILE"
              fi
              exec "$SLIM_RUNTIME_DIR/.${releaseService}-wrapped" "$@"
              WRAPPER
                  chmod 0755 "$entrypoint"
                fi
              ''}
            '';
      probes =
        if releaseService == "realtime" then
          {
            otp_source_hash = realtimeSet.otp-source;
            mix_deps_hash = realtimeSet.mix-deps;
          }
        else if releaseService == "analytics" then
          {
            otp_source_hash = analyticsSet.otp-source;
            mix_deps_hash = analyticsSet.mix-deps;
            explorer_nif_hash = analyticsSet.explorer-nif;
            sql_fmt_nif_hash = analyticsSet.sql-fmt-nif;
          }
        else if releaseService == "pooler" then
          {
            otp_source_hash = poolerSet.otp-source;
            mix_deps_hash = poolerSet.mix-deps;
          }
        else if releaseService == "auth" then
          authSet.dependencyProbes
        else if releaseService == "pgmeta" then
          pgmetaSet.dependencyProbes
        else if releaseService == "storage" then
          storageSet.dependencyProbes
        else if releaseService == "studio" then
          studioSet.dependencyProbes
        else if releaseService == "postgrest" then
          postgrestSet.dependencyProbes
        else if releaseService == "edge-runtime" then
          {
            v8_archive_hash = edgeRuntime.passthru.fixedOutputs.v8Archive;
            v8_binding_hash = edgeRuntime.passthru.fixedOutputs.v8Binding;
            cargo_hash = edgeRuntime.passthru.fixedOutputs.cargoDeps;
          }
        else if releaseService == "postgres" then
          { }
        else if releaseService == "imgproxy" then
          imgproxySet.dependencyProbes
        else
          { };
      probeOrder =
        if releaseService == "realtime" then
          [
            "otp_source_hash"
            "mix_deps_hash"
          ]
        else if releaseService == "analytics" then
          [
            "otp_source_hash"
            "explorer_nif_hash"
            "sql_fmt_nif_hash"
            "mix_deps_hash"
          ]
        else if releaseService == "pooler" then
          [
            "otp_source_hash"
            "mix_deps_hash"
          ]
        else if releaseService == "edge-runtime" then
          [
            "v8_archive_hash"
            "v8_binding_hash"
            "cargo_hash"
          ]
        else if releaseService == "imgproxy" then
          imgproxySet.probeOrder
        else if releaseService == "auth" then
          authSet.probeOrder
        else if releaseService == "pgmeta" then
          pgmetaSet.probeOrder
        else if releaseService == "storage" then
          storageSet.probeOrder
        else if releaseService == "studio" then
          studioSet.probeOrder
        else if releaseService == "postgrest" then
          postgrestSet.probeOrder
        else
          [ ];
      # Pinnable probes are flat downloads of a file whose bytes upstream
      # alone decides (an archive fetched by exact URL/version), so a
      # published release's hash can be trusted verbatim on a later rebuild
      # or hotfix. Tooling-dependent derived hashes (cargo/mix/npm/pnpm/Go
      # vendor hashes, etc.) are excluded: a legitimate hotfix after a
      # nixpkgs or fetcher change can legitimately change those, so they must
      # keep re-resolving on every build.
      #
      # An attrset of key -> URL, not just a list of keys: the invariant a
      # pin relies on is "same URL => same bytes", not "same key => same
      # bytes". A future recipe change can legitimately move a key to a
      # different URL (for example Analytics' rustlerNifVersion changing
      # which NIF asset a hotfix of an old version downloads); the build
      # path only pins when the published release's recorded URL for a key
      # still matches the URL this evaluation produced. The one exception is
      # services/<service>/upstream-replacements.json, a reviewed record of
      # bytes upstream deliberately replaced under the same URL: an entry
      # matching URL and old hash swaps in its replacement hash as the pin.
      pinnedProbes =
        if releaseService == "realtime" then
          { otp_source_hash = realtimeSet.otp-source.url; }
        else if releaseService == "analytics" then
          {
            otp_source_hash = analyticsSet.otp-source.url;
            explorer_nif_hash = analyticsSet.explorer-nif.url;
            sql_fmt_nif_hash = analyticsSet.sql-fmt-nif.url;
          }
        else if releaseService == "pooler" then
          { otp_source_hash = poolerSet.otp-source.url; }
        else if releaseService == "edge-runtime" then
          {
            v8_archive_hash = edgeRuntime.passthru.fixedOutputs.v8Archive.url;
            v8_binding_hash = edgeRuntime.passthru.fixedOutputs.v8Binding.url;
          }
        else if releaseService == "imgproxy" then
          imgproxySet.pinnedProbes
        else if releaseService == "auth" then
          authSet.pinnedProbes
        else if releaseService == "pgmeta" then
          pgmetaSet.pinnedProbes
        else if releaseService == "storage" then
          storageSet.pinnedProbes
        else if releaseService == "studio" then
          studioSet.pinnedProbes
        else if releaseService == "postgrest" then
          postgrestSet.pinnedProbes
        else
          { };
    in
    {
      inherit runtime;
      # Packaging inputs contain an already audited rootfs and deliberately do
      # not carry an upstream source. Keep runtime-only attrs out of that
      # evaluation path while retaining them for normal release inputs.
      dependencyProbes = if hasReleaseRootfs then { } else probes;
      # The host-process smoke harness uses a plain PostgreSQL server. Keep
      # this small tooling export independent from the selected release
      # service so it remains available in the default flake evaluation.
      postgresql_16 = pkgs.postgresql_16;
      probeOrder = if hasReleaseRootfs then [ ] else probeOrder;
      pinnedProbes = if hasReleaseRootfs then { } else pinnedProbes;
    }
    // (if hasReleaseRootfs then { inherit archive; } else { })
    // (
      if
        hasReleaseImage
        && builtins.elem system [
          "x86_64-linux"
          "aarch64-linux"
        ]
      then
        { inherit image; }
      else
        { }
    )
    // (
      if hasReleaseRootfs || releaseService == "portable-node" then
        { }
      else
        {
          portable-node = portableNode;
        }
    );

  systems = [
    "x86_64-linux"
    "aarch64-linux"
    "aarch64-darwin"
  ];
  forAllSystems =
    f:
    builtins.listToAttrs (
      map (system: {
        name = system;
        value = f system;
      }) systems
    );
in
{
  inherit
    systems
    mkPackages
    forAllSystems
    releaseService
    hasReleaseRootfs
    hasReleaseImage
    ;
}
