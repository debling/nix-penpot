# Penpot frontend: compiles the upstream ClojureScript/JS monorepo into the
# static site served by nginx ($out/dist, mirroring upstream `bundles/frontend`).
#
# Mirrors upstream `frontend/scripts/build`:
#   1. render-wasm artifacts are placed where the wasm cljs glue expects them
#      (instead of building the wasm in-tree).
#   2. MCP plugin is built (its own pnpm workspace).
#   3. Official plugins are built (their own pnpm workspace); the plugins
#      runtime library is built first since the cljs build links it.
#      The frontend's packages/ui vite build runs too (the cljs build
#      resolves @penpot/ui from its dist).
#   4. shadow-cljs release build of the `main` and `worker` builds.
#   5. esbuild bundling of the JS libs.
#   6. Asset compilation (styles, sprites, translations, templates, ...).
#   7. Finalization: worker render.js cache-busting, rsync into dist,
#      plugins, version.txt.
{
  lib,
  callPackage,
  penpot,
  version,
  subSrc,
  stdenv,
  stdenvNoCC,
  nodejs_24,
  pnpm_12,
  clojure,
  jdk25_headless,
  rsync,
  patchelf,
  pnpmConfigHook,
  # Named renderWasm (not `wasm`) so pkgs.callPackage cannot auto-fill it
  # with nixpkgs' unrelated `pkgs.wasm` (the OCaml interpreter).
  renderWasm ? callPackage ./render-wasm.nix { inherit penpot version subSrc; },
  mcpPnpmDeps ? (callPackage ./mcp.nix { inherit penpot version subSrc; }).passthru.pnpmDeps,
}:

let
  src = subSrc penpot [
    "frontend"
    "common"
    "mcp"
    "plugins"
  ];

  # The frontend workspace links `../plugins/libs/plugins-runtime` during
  # install, so plugins/ must be present in its fetch source too.
  frontendSrc = subSrc penpot [
    "frontend"
    "plugins"
  ];
  pluginsSrc = subSrc penpot [ "plugins" ];

  # One pnpm store per workspace (fetched once, reused for the offline
  # installs in the main build via pnpmConfigHook).
  pnpmWorkspace = callPackage ./pnpm-workspace.nix { };

  frontendPnpmDeps =
    pnpmWorkspace.fetchWorkspaceDeps "penpot-frontend-frontend" "source/frontend" frontendSrc
      "sha256-hJ272QENiysmogJ3nxQiQhcmHBSSwA75/lxOUM5NteQ=";
  pluginsPnpmDeps =
    pnpmWorkspace.fetchWorkspaceDeps "penpot-frontend-plugins" "source/plugins" pluginsSrc
      "sha256-06mmzmHjnNheRwSV3DUvBc6H0+CP7cKN8/XPksLSJN0=";

  # Upstream's JVM flags need JDK >= 23; nixpkgs' default clojure CLI
  # bundles JDK 21.
  clojureJdk25 = clojure.override { jdk = jdk25_headless; };

  # Upstream leaves a few dev deps on "RELEASE"; pin them so the lockfile
  # generation and the (offline) shadow-cljs build resolve the same
  # deterministic, purely local maven versions.
  cljOffline = callPackage ./clj-offline.nix { };
in
stdenvNoCC.mkDerivation {
  pname = "penpot-frontend";
  inherit version;
  inherit src;

  # Local carry of an upstream plugin API fix. Remove once the `penpot`
  # input contains it.
  patches = [
    ./patches/plugin-library-name-path.patch
  ];

  nativeBuildInputs = [
    nodejs_24
    pnpm_12
    pnpmConfigHook
    clojureJdk25
    cljOffline.fake-git
    cljOffline.clj-builder
    rsync
    patchelf
  ];

  # pnpmConfigHook is invoked once per workspace in preBuild instead
  # (dontPnpmConfigure disables the implicit single-workspace run).
  dontPnpmConfigure = true;

  postPatch = ''
    substituteInPlace frontend/deps.edn \
      --replace-fail 'binaryage/devtools {:mvn/version "RELEASE"}' 'binaryage/devtools {:mvn/version "1.0.7"}' \
      --replace-fail 'org.clojure/tools.namespace {:mvn/version "RELEASE"}' 'org.clojure/tools.namespace {:mvn/version "1.5.1"}' \
      --replace-fail 'com.bhauman/rebel-readline {:mvn/version "RELEASE"}' 'com.bhauman/rebel-readline {:mvn/version "0.1.11"}'
    find . -name pnpm-workspace.yaml -exec sed -i '/^storeDir:/d' {} +
    # Skip fetching 1,910 Google Fonts in the offline sandbox (produces the
    # same 1-font sprite without 5,730 failed HTTP attempts).
    substituteInPlace frontend/scripts/build-fonts-preview.js \
      --replace-fail 'return [...builtin, ...google];' 'return builtin;'
    # Upstream uses :cache-dir instead of shadow-cljs's :cache-root, so
    # $CACHE doesn't isolate .shadow-cljs/jar-manifest/ between parallel builds.
    substituteInPlace frontend/shadow-cljs.edn \
      --replace-fail ':cache-dir #shadow/env ["CACHE" :default ".shadow-cljs"]' ':cache-root #shadow/env ["CACHE" :default ".shadow-cljs"]'
  '';

  env = {
    NODE_ENV = "production";
    # Baked into the cljs output (app.config/compiled-version-tag).
    VERSION = version;
    # Upstream appends the wall-clock build time (VERSION_TAG =
    # "$VERSION-$BUILD_TS"); a plain version keeps the build deterministic
    # while still busting caches.
    VERSION_TAG = version;
    # _helpers.js embeds these in the bundle when set; pin them for
    # reproducibility (upstream exports the wall clock).
    BUILD_DATE = "Thu Jan 01 00:00:00 UTC 1970";
    BUILD_TS = "0";
  };

  preBuild = ''
    # pnpmConfigHook honors $pnpmRoot and $pnpmDeps (via bash dynamic
    # scoping). Run plugins/mcp in background subshells with isolated HOMEs
    # and frontend in the foreground so pnpmConfigHook exports into this shell.
    installWorkspace() {
      local pnpmRoot="$1" pnpmDeps="$2"
      export HOME="$TMPDIR/home-$pnpmRoot"
      mkdir -p "$HOME"
      pnpmConfigHook
    }

    installWorkspace plugins ${pluginsPnpmDeps} & pid_pl=$!
    installWorkspace mcp ${mcpPnpmDeps} & pid_mcp=$!
    installWorkspace frontend ${frontendPnpmDeps}
    wait "$pid_pl"
    wait "$pid_mcp"

    # sass-embedded ships a prebuilt dart VM expecting the host loader.
    sassPkg=${
      if stdenvNoCC.hostPlatform.isx86_64 then "sass-embedded-linux-x64" else "sass-embedded-linux-arm64"
    }
    patchelf --set-interpreter "$(cat ${stdenv.cc.bintools}/nix-support/dynamic-linker)" \
      frontend/node_modules/.pnpm/$sassPkg@*/node_modules/$sassPkg/dart-sass/src/dart
  '';

  buildPhase = ''
    runHook preBuild

    # render-wasm artifacts.
    mkdir -p frontend/src/app/render_wasm/api frontend/resources/public/js/worker
    install -m644 ${renderWasm}/render-wasm.js ${renderWasm}/render-wasm.wasm frontend/resources/public/js/
    install -m644 ${renderWasm}/worker/render.js frontend/resources/public/js/worker/render.js
    install -m644 ${renderWasm}/shared.js frontend/src/app/render_wasm/api/shared.js

    # MCP plugin.
    (cd mcp && WS_URI=/mcp/ws pnpm run --filter mcp-plugin build)

    # Official plugins.
    (cd plugins/libs/plugins-runtime && pnpm run build)
    (cd plugins && pnpm run build:plugins)

    # UI library the cljs build links against (shadow-cljs resolves
    # `@penpot/ui` from packages/ui/dist, which the offline install
    # leaves unbuilt).
    (cd frontend/packages/ui && pnpm run build)

    # Main cljs build, resolving offline from the eval-time clj-nix cache.
    ${cljOffline.setup}

    # Run :main and :worker shadow-cljs release builds in parallel with
    # separate cache roots to avoid racing on .shadow-cljs/jar-manifest/.
    (cd frontend && clojure -M:dev:shadow-cljs release main) & pid_main=$!
    (cd frontend && CACHE=.shadow-cljs-worker CLJ_CACHE="$TMPDIR/cp_cache-worker" clojure -M:dev:shadow-cljs release worker) & pid_worker=$!
    wait "$pid_main"
    wait "$pid_worker"
    (cd frontend && pnpm run build:app:libs)
    (cd frontend && pnpm run build:app:assets)

    # Finalize the compiled assets (the dist assembly itself happens in
    # installPhase).
    sed -i "s|\./render.js|./render.js?version=$version|g" frontend/resources/public/js/worker/main*.js

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p $out/dist
    rsync -a frontend/resources/public/ $out/dist/
    rsync -a plugins/dist/apps/ $out/dist/plugins/
    mkdir -p $out/dist/plugins/mcp
    rsync -a mcp/packages/plugin/dist/ $out/dist/plugins/mcp/
    echo "$version" > $out/dist/version.txt
    install -m644 ${penpot}/LICENSE $out/dist/LICENSE

    runHook postInstall
  '';

  passthru = {
    inherit
      version
      frontendPnpmDeps
      pluginsPnpmDeps
      mcpPnpmDeps
      ;
  };

  meta = {
    description = "Penpot frontend static bundle";
    homepage = "https://penpot.app";
    license = lib.licenses.mpl20;
    platforms = lib.platforms.linux;
  };
}
