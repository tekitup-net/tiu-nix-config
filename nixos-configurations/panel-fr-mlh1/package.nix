{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "2.2.1";

  # Our own panel (TypeScript, NestJS, React). It started from pve-panel 1.17.0 and no longer follows it.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "a5eadd2dfa513d3a6e3e8af44d29877be24b9edd";
    hash = "sha256-ZS1XHPRKYM6PPatSZF6PmBCiuEiOOOEhQlm4NLVYEjo=";
  };
  npmDepsHash = "sha256-8zSEmXVrYnn8g0qtvI+1z1PaRvW9frgBpuQXJZi3Eus=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version} \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
