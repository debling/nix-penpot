# Penpot MCP server (upstream `mcp/` pnpm workspace).
#
# The esbuild bundle (packages/server/dist/index.js) keeps the node
# dependencies external, so the runtime needs a real node_modules tree.
# We materialize it offline with pnpm's `deploy` from the fetched store.
{
  lib,
  callPackage,
  penpot,
  version,
  subSrc,
  stdenvNoCC,
  makeWrapper,
  nodejs-slim_24,
  pnpm_12,
  pnpmConfigHook,
}:
let
  # The wrapper must expand PENPOT_MCP_ARGS at RUNTIME (bash ${VAR:-…}),
  # not at build time: the makeWrapper line below quotes this fragment so
  # the build script hands makeWrapper the literal and the wrapper's
  # runtime shell does the default-vs-override decision. NOTE: the empty
  # string still counts as unset for ${VAR:-…} — overrides must be
  # non-empty (e.g. a single space to run non-multi-user).
  penpotMcpArgs = "\${PENPOT_MCP_ARGS:---multi-user}";

  mcpSrc = subSrc penpot [ "mcp" ];

  pnpmWorkspace = callPackage ./pnpm-workspace.nix { };
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "penpot-mcp";
  inherit version;

  src = pnpmWorkspace.workspaceSrc mcpSrc;
  # The filtered source tree keeps the upstream `mcp/` directory;
  # the workspace (pnpm-lock.yaml, pnpm-workspace.yaml) lives there.
  sourceRoot = "source/mcp";

  pnpmDeps =
    pnpmWorkspace.fetchWorkspaceDeps "penpot-mcp" "source/mcp" mcpSrc
      "sha256-59qzEnQPrx4hc3tKfMXmABaOUC7fZ8kBNxWoSHqIK/Y=";

  nativeBuildInputs = [
    makeWrapper
    nodejs-slim_24
    pnpm_12
    pnpmConfigHook
  ];

  # Skip scanning 5.8k+ JS/JSON files in node_modules. Both native ELFs
  # (sharp, libvips) are already stripped upstream with $ORIGIN RPATHs.
  dontStrip = true;
  dontPatchELF = true;
  noAuditTmpdir = true;

  # Same build as upstream `mcp/scripts/build` (build-types is not part of
  # it; ApiDocs loads the committed data/api_types.yml at runtime).
  buildPhase = ''
    runHook preBuild
    pnpm -r --filter "mcp-server" run build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    # Produce a standalone production runtime for the server. Unlike the
    # upstream dist/ bundle we materialize node_modules now (from the
    # offline store) instead of shipping a `setup` script that would run
    # `pnpm install` on the user's machine. The esbuild bundle keeps the
    # node dependencies external, so they must ship alongside it.
    pnpm --filter mcp-server \
      --config.inject-workspace-packages=true \
      deploy --prod --offline deploy

    mkdir -p $out/lib/penpot-mcp $out/bin
    # dist contains index.js, static/ and data/ (instructions + api types).
    cp -a deploy/dist/. $out/lib/penpot-mcp/
    cp deploy/package.json $out/lib/penpot-mcp/package.json
    cp -a deploy/node_modules $out/lib/penpot-mcp/node_modules

    # The server resolves data/ relative to the working directory, so the
    # wrapper chdirs into the runtime before exec'ing. Defaults to the
    # multi-user docker runtime; override arguments with PENPOT_MCP_ARGS.
    makeWrapper ${lib.getExe nodejs-slim_24} $out/bin/penpot-mcp \
      --chdir $out/lib/penpot-mcp \
      --set-default PENPOT_MCP_SERVER_HOST 127.0.0.1 \
      --add-flags 'index.js' \
      --add-flags '${penpotMcpArgs}'

    runHook postInstall
  '';

  passthru = { inherit (finalAttrs) version pnpmDeps; };

  meta = {
    description = "Penpot MCP server (Model Context Protocol integration for Penpot)";
    license = lib.licenses.mpl20;
    platforms = lib.platforms.linux;
    mainProgram = "penpot-mcp";
  };
})
