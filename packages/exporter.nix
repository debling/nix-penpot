# Penpot exporter: the ClojureScript -> Node.js headless export service
# (renders designs via Playwright/Chromium, talks to redis + the Penpot
# internal API).
#
# Upstream builds this with a pnpm workspace + shadow-cljs and ships the
# `target/` dir of exporter/scripts/build as the runtime bundle. This package
# reproduces that bundle with everything materialized offline: node_modules
# from a pre-fetched pnpm store, maven/git deps from the eval-time clj-nix
# cache, chromium from nixpkgs instead of `playwright install`, and the wasm
# renderer artifacts from packages/render-wasm.nix's export flavor.
{
  lib,
  stdenvNoCC,
  callPackage,
  penpot,
  version,
  subSrc,
  nodejs-slim_24,
  pnpm_12,
  pnpmConfigHook,
  clojure,
  jdk25_headless,
  chromium,
  makeWrapper,
  imagemagick,
  poppler-utils,
  potrace,
  netpbm,
  makeFontsConf,
  noto-fonts-color-emoji,
  unifont,
  liberation_ttf,
  freefont_ttf,
  ipafont,
  wqy_zenhei,
  tlwg,
  # Named renderWasm so pkgs.callPackage cannot auto-fill it with nixpkgs'
  # unrelated `pkgs.wasm` (the OCaml interpreter).
  renderWasm ? callPackage ./render-wasm.nix { inherit penpot version subSrc; },
}:

let
  # The exporter workspace plus the `common` cljs sources it compiles in
  # (exporter/deps.edn and shadow-cljs.edn reference ../common).
  src = subSrc penpot [
    "exporter"
    "common"
  ];

  # exporter/deps.edn's :shadow-cljs alias passes
  # `--sun-misc-unsafe-memory-access=allow` to the JVM; that option needs
  # JDK >= 23 while nixpkgs' default clojure bundles JDK 21.
  clojureJdk25 = clojure.override { jdk = jdk25_headless; };

  # npm dependencies of the exporter workspace, fetched once into a pnpm
  # store in a fixed-output derivation and materialized offline in the main
  # build via pnpmConfigHook. Lifecycle scripts are skipped: nothing in this
  # dependency set needs them for runtime (playwright's postinstall is
  # informational only), and the playwright browser download is replaced by
  # the browsers dir below.
  exporterSrc = subSrc penpot [ "exporter" ];

  pnpmWorkspace = callPackage ./pnpm-workspace.nix { };
  pnpmDeps =
    pnpmWorkspace.fetchWorkspaceDeps "penpot-exporter" "source/exporter" exporterSrc
      "sha256-VMz/3T393BDu7OZKMO45dlLBIKBPSBKtSoyi5bgqA78=";

  # The exporter cljs build imports `src/app/wasm/shared.js` and the runtime
  # dynamically imports `resources/wasm/render-wasm.js`; both come from the
  # wasm build's export flavor.
  renderWasmExport = renderWasm.passthru.export;

  cljOffline = callPackage ./clj-offline.nix { };

  magickPolicy = callPackage ./imagemagick-policy.nix { inherit penpot; };

  # Fonts matching the upstream exporter image (docker/Dockerfile.exporter):
  # emoji, bitmap fallback (covers the cyrillic/scalable X fonts), latin,
  # gothic, Thai (tlwg) and CJK coverage.
  fontsConf = makeFontsConf {
    fontDirectories = [
      noto-fonts-color-emoji
      unifont
      liberation_ttf
      freefont_ttf
      ipafont
      wqy_zenhei
      tlwg
    ];
  };

  # Executable path layouts that playwright-core resolves below
  # $PLAYWRIGHT_BROWSERS_PATH (see its registry: EXECUTABLE_PATHS differ
  # between linux-x64 and linux-arm64); the install phase checks them
  # against the vendored playwright-core at build time.
  chromeDir = if stdenvNoCC.hostPlatform.isx86_64 then "chrome-linux64" else "chrome-linux";
  headlessShellDir =
    if stdenvNoCC.hostPlatform.isx86_64 then "chrome-headless-shell-linux64" else "chrome-linux";
  headlessShellBin =
    if stdenvNoCC.hostPlatform.isx86_64 then "chrome-headless-shell" else "headless_shell";
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "penpot-exporter";
  inherit version;

  inherit src;

  nativeBuildInputs = [
    clojureJdk25
    cljOffline.fake-git
    cljOffline.clj-builder
    makeWrapper
    nodejs-slim_24
    pnpm_12
    pnpmConfigHook
  ];

  env.NODE_ENV = "production";

  inherit pnpmDeps;

  dontConfigure = true;
  # pnpmConfigHook is invoked manually inside installPhase (configure is
  # disabled), after cd'ing into the exporter workspace.
  dontPnpmConfigure = true;
  dontBuild = true;
  # Skip scanning 12k+ JS/JSON files in node_modules (the only ELFs are
  # vendored bare-* prebuilds for unused targets).
  dontStrip = true;
  dontPatchELF = true;
  noAuditTmpdir = true;
  pnpmInstallFlags = [ "--prod" ];

  installPhase = ''
    runHook preInstall

    # Runs at the source root so patch-git-sha sees exporter/deps.edn and
    # common/deps.edn.
    ${cljOffline.setup}

    cd exporter

    find .. -name pnpm-workspace.yaml -maxdepth 3 -exec sed -i '/^storeDir:/d' {} +

    pnpmConfigHook

    # The cljs build statically imports the shared wasm glue; the runtime
    # artifacts are installed into the bundle below.
    mkdir -p src/app/wasm
    install -m644 ${renderWasmExport}/shared.js src/app/wasm/shared.js

    clojure -M:dev:shadow-cljs release main

    # The compiled app.js carries a literal %version% placeholder
    # (upstream exporter/scripts/build substitutes it the same way).
    sed -i "s/%version%/${finalAttrs.version}/g" target/app.js

    # Assemble the runtime dir (the equivalent of upstream's target/).
    mkdir -p $out/lib/penpot-exporter/resources/wasm
    cp target/app.js target/app.js.map $out/lib/penpot-exporter/
    cp package.json pnpm-lock.yaml $out/lib/penpot-exporter/
    # Upstream ships pnpm-workspace.yaml emptied out; keep the same.
    touch $out/lib/penpot-exporter/pnpm-workspace.yaml
    rm -f node_modules/.modules.yaml node_modules/.pnpm-workspace-state-v1.json
    cp -a --preserve=links node_modules $out/lib/penpot-exporter/node_modules
    install -m644 ${renderWasmExport}/render-wasm.js ${renderWasmExport}/render-wasm.wasm \
      $out/lib/penpot-exporter/resources/wasm/

    # Pre-materialized playwright browser dir: playwright-core resolves
    # $PLAYWRIGHT_BROWSERS_PATH/chromium-<rev>/... from its own
    # browsers.json, so derive the revision from the exporter's tree and
    # point both chromium flavors at the unwrapped nixpkgs headless build
    # (skips ~650 MiB of GTK/PipeWire/GStreamer desktop wrapper deps).
    # The headless-shell slot is served by the full chromium build (nixpkgs
    # does not package the separate headless shell).
    pwRevision=$(node -p "JSON.parse(require('fs').readFileSync(process.argv[1], 'utf8')).browsers.find(b => b.name === 'chromium').revision" \
      node_modules/.pnpm/playwright-core@*/node_modules/playwright-core/browsers.json)
    browsers=$out/lib/penpot-exporter-browsers
    mkdir -p $browsers/chromium-$pwRevision/${chromeDir}
    ln -s ${chromium.browser}/libexec/chromium/chromium $browsers/chromium-$pwRevision/${chromeDir}/chrome
    mkdir -p $browsers/chromium_headless_shell-$pwRevision/${headlessShellDir}
    ln -s ${chromium.browser}/libexec/chromium/chromium \
      $browsers/chromium_headless_shell-$pwRevision/${headlessShellDir}/${headlessShellBin}

    # Fail the build if playwright-core's registry does not resolve the
    # materialized browser paths.
    pwCoreDir=$(echo node_modules/.pnpm/playwright-core@*/node_modules/playwright-core)
    PLAYWRIGHT_BROWSERS_PATH=$browsers node -e '
      const fs = require("fs");
      const pw = require(process.argv[1]);
      const p = pw.chromium.executablePath();
      if (!fs.existsSync(p)) { console.error(p + " does not exist"); process.exit(1); }
    ' "$PWD/$pwCoreDir"

    mkdir -p $out/bin
    makeWrapper ${nodejs-slim_24}/bin/node $out/bin/penpot-exporter \
      --add-flags "$out/lib/penpot-exporter/app.js" \
      --chdir $out/lib/penpot-exporter \
      --prefix PATH : ${
        lib.makeBinPath [
          imagemagick
          poppler-utils
          potrace
          netpbm
          nodejs-slim_24
        ]
      } \
      --set NODE_ENV production \
      --set MAGICK_CONFIGURE_PATH "${magickPolicy}/etc/ImageMagick-7" \
      --set FONTCONFIG_FILE ${fontsConf} \
      --set PLAYWRIGHT_BROWSERS_PATH $out/lib/penpot-exporter-browsers

    runHook postInstall
  '';

  passthru = {
    inherit (finalAttrs) version pnpmDeps;
  };

  meta = {
    description = "Penpot exporter service (headless design export via Chromium)";
    license = lib.licenses.mpl20;
    platforms = lib.platforms.linux;
    mainProgram = "penpot-exporter";
  };
})
