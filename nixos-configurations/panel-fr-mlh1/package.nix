{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "2.7.1";

  # Our own panel (TypeScript, NestJS, React). It started from pve-panel 1.17.0 and no longer follows it.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "f4bc47650b701b46ef77dcd2047831483a79369e";
    hash = "sha256-4TPycI8yedMJqCdO7Wm2nMBCk0BVVTmDSzbEgIr5XrM=";
  };
  npmDepsHash = "sha256-gsxpzid0Iipkxaz71hGrS4khHl6FCffi84TioTNlEc4=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version} \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
