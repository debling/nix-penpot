# Per-workspace pnpm wiring shared by frontend/exporter/mcp.
#
# Upstream workspaces set a shared `storeDir: ../.pnpm-store` in
# pnpm-workspace.yaml; our fetches and consumer installs are per-workspace,
# so the line is stripped both in the fetch source (a fixed-output derivation
# cannot run postPatch) and again in the consumer build.
{
  fetchPnpmDeps,
  pnpm_12,
  runCommand,
}:
rec {
  # Copy of `wsrc` with the storeDir line stripped. Named "source" so
  # stdenv's unpack of a directory source lands where
  # sourceRoot = "source/<workspace>" expects it.
  workspaceSrc =
    wsrc:
    runCommand "source" { } ''
      mkdir "$out"
      cp -r "${wsrc}"/. "$out"/
      chmod -R u+w "$out"
      find "$out" -name pnpm-workspace.yaml -exec sed -i '/^storeDir:/d' {} +
    '';

  fetchWorkspaceDeps =
    pname: sourceRoot: wsrc: hash:
    fetchPnpmDeps {
      inherit pname sourceRoot hash;
      pnpm = pnpm_12;
      fetcherVersion = 5;
      src = workspaceSrc wsrc;
    };
}
