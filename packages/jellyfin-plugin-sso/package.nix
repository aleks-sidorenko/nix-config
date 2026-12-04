{
  stdenvNoCC,
  fetchzip,
  jq,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "jellyfin-plugin-sso";
  version = "4.0.0.4";

  src = fetchzip {
    url = "https://github.com/9p4/jellyfin-plugin-sso/releases/download/v${finalAttrs.version}/sso-authentication_${finalAttrs.version}.zip";
    hash = "sha256-MJTyE6CeVLk7mlugauJ/F6bpi1kYwNtzNmQeH3+CFeQ=";
    stripRoot = false;
  };

  dontConfigure = true;
  dontBuild = true;

  # Read at eval time, where the archive's meta.json is out of reach; the
  # check keeps the two the same.
  passthru.targetAbi = "10.11.0.0";

  doCheck = true;
  nativeCheckInputs = [ jq ];
  checkPhase = ''
    runHook preCheck
    jq -e --arg abi ${finalAttrs.passthru.targetAbi} --arg version ${finalAttrs.version} \
      '.targetAbi == $abi and .version == $version' meta.json
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    cp -r . $out
    runHook postInstall
  '';

  meta = {
    description = "Jellyfin plugin that signs users in through an OpenID Connect or SAML provider";
    homepage = "https://github.com/9p4/jellyfin-plugin-sso";
  };
})
