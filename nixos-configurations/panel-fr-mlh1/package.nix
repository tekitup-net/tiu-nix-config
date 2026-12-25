{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "1.17.0";

  # Our fork: the branch tekitup is the release above and our commits.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "5f5b8d3983a4c55e233b99ed4e512ab96d33b6ad";
    hash = "sha256-LD2xrJ/gW7vTSitIzFlZGxImOaci7xZ3i5qtHHExIQg=";
  };
  npmDepsHash = "sha256-Tv5Nc3jME4QK+XZQMLAQ3TOz3hS+lEF+cxWSValZVC4=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];
  dontNpmBuild = true;

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version}-tekitup \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/src/server.js"
  '';
}
