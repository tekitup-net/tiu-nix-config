{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "2.0.0";

  # Our own panel (TypeScript, NestJS, React). It started from pve-panel 1.17.0 and no longer follows it.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "9a2cbd88e91745a7e4e50642d833f6e7872b95f5";
    hash = "sha256-Bmw2VJ1Mw1Md58ooYuyv/E8l/pN2QAI9yXVwDbKm++A=";
  };
  npmDepsHash = "sha256-5AH8STYhJ9Mtzdl4aZ/FoY+6WtuVjy2MxjKAXDvXUCc=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version} \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
