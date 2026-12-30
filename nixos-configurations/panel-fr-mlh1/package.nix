{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "2.3.0";

  # Our own panel (TypeScript, NestJS, React). It started from pve-panel 1.17.0 and no longer follows it.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "5de4087351b3145b1396b381d782b1fadab92dca";
    hash = "sha256-FcEib2S85muO8BXPX5wyEK2vBQ7FesdB6A8k+zVqIYU=";
  };
  npmDepsHash = "sha256-UUB0Bkl7uRrc4i9aaRUCHx6Ek602JAYcOpaK4JVimmo=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version} \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
