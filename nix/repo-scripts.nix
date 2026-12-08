# Store snapshots of the repository helper scripts that package builders run.
#
# Interpolating a directory such as `${../.}` copies the whole flake source into
# the store, so every commit (even a README edit) would change every runtime
# derivation. Each snapshot below holds exactly the files its script reads at
# run time, laid out as in the repository because the scripts locate those files
# relative to their own path. Add a file here when a script starts using it.
{ lib }:
let
  root = ../.;
  snapshot =
    files:
    lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions (map (file: root + "/${file}") files);
    };
in
{
  pruneRuntimeTree = snapshot [
    "scripts/prune-runtime-tree.sh"
    "scripts/lib.sh"
    "LICENSE"
    "THIRD_PARTY_NOTICES.md"
  ];
  portableDarwinFixup = snapshot [
    "scripts/portable-darwin-fixup.sh"
    "scripts/lib.sh"
  ];
  studioValidateArtifact = snapshot [
    "services/studio/validate-artifact.sh"
    "scripts/lib.sh"
    "scripts/validate-artifact-symlinks.py"
  ];
}
