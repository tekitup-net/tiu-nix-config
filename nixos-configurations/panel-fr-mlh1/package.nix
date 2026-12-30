{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "2.2.2";

  # Our own panel (TypeScript, NestJS, React). It started from pve-panel 1.17.0 and no longer follows it.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "ff3f3fd966457c73871cf32aec7c4a8afbdfdc54";
    hash = "sha256-RNzIkyPFLoIKOdwozpDT03jaxhXkU1cUuHWts0NK6EQ=";
  };
  npmDepsHash = "sha256-mCRpAqzvJkh7dTNZIai4WCyk2dB2I8zvP+oMDHbEyKA=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --set PANEL_VERSION ${version} \
      --set PANEL_COMMIT ${src.rev} \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/dist/main.js"
  '';
}
