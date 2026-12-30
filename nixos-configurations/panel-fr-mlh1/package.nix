{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "1.17.0";

  # Our fork: the branch next is the panel in TypeScript (NestJS, React), made from the release above.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "7c3d530d5537af5e6fc5353a00ef4ce60776ea5e";
    hash = "sha256-Dcij5BUgTnV8YxUp4KrjisaIjnaJ5/9/KGW6ndYFk8s=";
  };
  npmDepsHash = "sha256-+ExQ+2Is0CmnIUqVB5ltjkBSYgOI0DGXx4tDodWioCk=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version}-tekitup \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
