# Studio Native Artifact and Slim Image

Studio now follows the repository's native-first contract. The target-native
build produces a relocatable artifact containing the application, its
upstream-selected Node runtime, and a `bin/studio` launcher. Linux Docker
images are assembled from that exact artifact on the generic Distroless Debian
13 base.

## Upstream release contract

- Release channel: published `supabase/studio` Docker tags.
- Current source/image: `2026.08.03-sha-022b374`, commit
  `022b374f2dbd7dab46b3fd5aab92d827b7fa4059`.
- The image's SLSA provenance is the authoritative mapping from Docker tag to
  the full `supabase/supabase` source commit.
- Upstream's production Dockerfile selects Node 22. The build derives that
  major and pnpm `11.13.1` from the checked-out source instead of pinning them
  in this repository.
- From upstream supabase/supabase#53676 (pnpm `12.21.0`), pnpm ships a native
  executable in a per-platform `@pnpm/exe.<target>` package instead of a
  JavaScript entrypoint. `nix/packages/npm-tool.nix` fetches that package for
  the exact version (`pnpm_native_hash`, glibc on Linux, patched with
  `autoPatchelf`) and places it beside the `pnpm` tarball's `dist/` payload,
  as pnpm's own `install.js` does; pnpm 11 sources keep `bin/pnpm.cjs`.
- Sources from 2026-09-15 (`3bac7165b`) until upstream
  supabase/supabase#53199 declare `ARG STUDIO_FRAMEWORK=next` and build Next.
  After #53199 the Dockerfile declares no `STUDIO_FRAMEWORK` and builds only
  TanStack Start on Nitro, so the builder records `studioFramework` as the
  declared value, or `tanstack` when the ARG is absent (declared more than
  once is an error). The `tanstack` recipe builds with `build:tanstack` when
  `apps/studio/package.json` has that script (sources that still carried both
  builds), otherwise `build`, and ships Nitro's self-contained `.output` plus
  upstream's `server.js` shim.

## Artifact layout

```text
rootfs/
├── app/                 # selected framework's production runtime tree
├── node/bin/node        # portable upstream-selected Node runtime
├── node/dylib/          # portable non-glibc Node library closure
└── bin/studio           # host launcher
```

`services/studio/build-host.sh` mirrors upstream's Turbo prune, pnpm install,
and framework-specific production assembly on each target host. This is
required because pnpm resolves native packages for the build platform. The
artifact launcher and smoke test deliberately hide host Node so the bundled
runtime is proven on Linux and macOS.

## Docker image

`Dockerfile.slim` copies only `app/` and `node/` from the artifact onto
`gcr.io/distroless/base-debian13:nonroot`. It does not inherit a second Node
runtime. The existing `_FILE` secret handling entrypoint is retained and now
launches through the bundled Node binary.

## Release automation

Studio is included in both the promoted artifact matrix and the automatic
service-release poller. The poller selects the newest date+commit Docker Hub
tag. The release planner verifies the tag, reads its SLSA provenance, validates
the referenced GitHub commit, then runs the standard linux/amd64, linux/arm64,
and darwin/arm64 artifact-and-image matrix.

## Keeping sharp out of the standalone output

Next 15.5.25+ / 16.3.5 traces the optional `sharp` package (and its native
`@img/*` binaries) into `.next/standalone` unless the self-hosted build both
marks images `unoptimized` and excludes `sharp`/`@img` from output file
tracing. Studio's self-hosted build must not ship `sharp`: the slim
floor-check `require()` of `sharp-linux-x64-*.node` segfaults on linux/amd64
without a matching `sharp-libvips`, and this repository does not vendor that
native stack.

- Upstream added the required `next.config.ts` exclusion in
  [supabase/supabase#50658](https://github.com/supabase/supabase/pull/50658).
  Sources built before that PR lack it in their own config.
- `services/studio/backport-sharp-exclusion.py`, invoked from
  `nix/packages/studio.nix`, backports the same edit at build time when the
  source's `next.config.ts` doesn't already exclude `sharp`. Sources that
  already carry the exclusion are left byte-identical.
- `services/studio/normalize-next-standalone.sh` drops the dangling pnpm
  links the exclusion leaves behind inside Next's own package directory
  (e.g. `.pnpm/next@x/node_modules/sharp`), and fails the build if any
  `sharp`/`@img` package trace remains in the standalone output.

The self-hosted artifact ships no native addons; `services/studio/recipe.env`'s
`FLOOR_CHECK_CMD` asserts that instead of requiring one.

Measurements will enter the generated README tables from the first published
native Studio release manifest.

## Local darwin/arm64 validation

The current release was built through the complete native CI driver and
passed the portable Mach-O audit, macOS floor scan, extracted host-process
smoke with host Node hidden, and archive/checksum generation.

| Metric | Value |
|---|---:|
| Artifact rootfs | `453.3 MiB` |
| `tar.zst` archive | `76.1 MiB` |
| macOS floor | `11.3` |
| Idle host-process RSS | `284.8 MiB` |
| Idle CPU | `0.17%` |

## Image HEALTHCHECK (2026-08)

Busybox `sh`/`wget` plus `PATH` including `/node/bin` so the CLI's
CMD-SHELL `node --eval="fetch(.../api/platform/profile)"` runs. The baked
`HEALTHCHECK` is that same command (60s start period). The image smoke
execs it and waits for `docker inspect` to report `healthy`.
