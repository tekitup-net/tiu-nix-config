{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "2.2.0";

  # Our own panel (TypeScript, NestJS, React). It started from pve-panel 1.17.0 and no longer follows it.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "01922595451a526b839bdeff91f9e626b4c38dd3";
    hash = "sha256-php0SUt24owSANQN2PlenUmZaBu9+lj9clYfBvibCoU=";
  };
  npmDepsHash = "sha256-eRPpdm5iE0v9HPPUDKrtlZcz/RjK5cT+bHvYMaB0Qvc=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version} \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
