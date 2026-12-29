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
    rev = "20a749a9df30ce267d55d03dc521c10abcd8d945";
    hash = "sha256-P/riv7ZnOqeYwZb815VU+ccFwHImuAazn0K3FdR7EjU=";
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
