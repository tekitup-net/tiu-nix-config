{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "2.1.0";

  # Our own panel (TypeScript, NestJS, React). It started from pve-panel 1.17.0 and no longer follows it.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "09d01557cc214779b3ad902ae7a1af7283ea7f05";
    hash = "sha256-/8Krs+aCQvbfrVZwEjiHPAkplmuqRGCiBHz6pPdQZa0=";
  };
  npmDepsHash = "sha256-BNuRzoUG1vW0rG7829eujoH0dl5M6/8XHIrCY4qqSCk=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version} \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
