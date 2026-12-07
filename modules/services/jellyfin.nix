{
  config,
  den,
  lib,
  ...
}:
let
  sso = import ./_sso.nix;
  realHosts = import ./_real-hosts.nix { inherit config lib; };
  vhostName = "jellyfin";
  webPort = 8096;
  stateDir = "/var/lib/jellyfin";
  cacheDir = "${stateDir}/cache";
  # The name in the plugin's URLs, and the client's name at the portal.
  provider = "authelia";
  clientId = "jellyfin";
  clientSecret = "service-jellyfin-sso-client-secret";
  startPath = "/sso/OID/start/${provider}";

  # Whitespace between tags doesn't change the document.
  compact =
    xml:
    lib.concatStrings (map (p: if lib.isList p then "><" else p) (builtins.split ">[[:space:]]+<" xml));
in
{
  den.aspects.services.jellyfin = {
    includes = [
      den.aspects.security.sops
      den.aspects.services.authelia
      den.aspects.services.media
    ];
    os.nixpkgs.overlays = [ config.packagesOverlay ];
    persist.directories = [ stateDir ];
    # Regenerable, and most of a backup by size.
    backup.exclude = [ cacheDir ];

    # The plugin asks the portal's discovery document where to send the
    # visitor, so the redirect proves both answer.
    installChecks =
      { config, host, ... }:
      let
        portalName = "${sso.portal}.${host.settings.system.networking.domains.public}";
        inherit (import ./_sso-session.nix { inherit lib portalName; }) call curl status;
        inherit (config.services.nginx.virtualHosts.${vhostName}) serverName;
      in
      [
        ''machine.wait_for_unit("jellyfin.service")''
        (call "wait_until_succeeds" ''[ "$(${status portalName} https://${portalName}/.well-known/openid-configuration)" = 200 ]'')
        # The server may still be starting.
        (call "wait_until_succeeds" ''[[ "$(${curl serverName "%{http_code} %{redirect_url}"} https://${serverName}${startPath})" == "302 https://${portalName}/"* ]]'')
        (call "succeed" ''[ "$(curl -sk --resolve ${serverName}:443:127.0.0.1 https://${serverName}/QuickConnect/Enabled)" = true ]'')
      ];

    vhosts = [
      {
        name = vhostName;
        port = webPort;
      }
    ];

    sso-clients =
      { host, ... }:
      [
        {
          client_id = clientId;
          client_name = "Jellyfin";
          secretKey = clientSecret;
          redirect_uris = [
            "https://${vhostName}.${host.settings.system.networking.domains.public}/sso/OID/redirect/${provider}"
          ];
          scopes = [
            "openid"
            "profile"
            "email"
            "groups"
          ];
          authorization_policy = "one_factor";
          # The household's own app: asking each sign-in to approve it adds
          # a step and protects nothing.
          consent_mode = "implicit";
          # The plugin always sends an S256 challenge.
          require_pkce = true;
          pkce_challenge_method = "S256";
          # The plugin sends its secret in the request body.
          token_endpoint_auth_method = "client_secret_post";
        }
      ];

    nixos =
      {
        config,
        host,
        pkgs,
        ...
      }:
      let
        media = import ./_media.nix host;
        inherit (host.settings.system.networking.domains) public;
        inherit (config.services.jellyfin) dataDir configDir;
        plugin = pkgs.jellyfin-plugin-sso;
        pluginsDir = "${dataDir}/plugins";
        pluginDir = "${pluginsDir}/SSO-Auth_${plugin.version}";

        # Both rendered at every start: changes made in the dashboard, to the
        # provider or to branding, are overwritten. Account links the plugin
        # records here are lost too; it links an account again by name.
        # Behind the proxy the server sees plain HTTP, and without
        # SchemeOverride would hand the portal an http:// redirect.
        ssoConfig = ''
          <?xml version="1.0" encoding="utf-8"?>
          <PluginConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
            <SamlConfigs />
            <OidConfigs>
              <item>
                <key>
                  <string>${provider}</string>
                </key>
                <value>
                  <PluginConfiguration>
                    <OidEndpoint>https://${sso.portal}.${public}</OidEndpoint>
                    <OidClientId>${clientId}</OidClientId>
                    <OidSecret>${config.sops.placeholder.${clientSecret}}</OidSecret>
                    <Enabled>true</Enabled>
                    <EnableAuthorization>true</EnableAuthorization>
                    <EnableAllFolders>true</EnableAllFolders>
                    <EnabledFolders />
                    <AdminRoles>
                      <string>${sso.admins}</string>
                    </AdminRoles>
                    <Roles>
                      ${lib.concatMapStrings (g: "<string>${g}</string>") sso.groups}
                    </Roles>
                    <EnableFolderRoles>false</EnableFolderRoles>
                    <FolderRoleMappings />
                    <RoleClaim>groups</RoleClaim>
                    <OidScopes>
                      <string>groups</string>
                    </OidScopes>
                    <SchemeOverride>https</SchemeOverride>
                    <CanonicalLinks />
                    <DisablePushedAuthorization>true</DisablePushedAuthorization>
                  </PluginConfiguration>
                </value>
              </item>
            </OidConfigs>
          </PluginConfiguration>
        '';

        branding = pkgs.writeText "branding.xml" ''
          <?xml version="1.0" encoding="utf-8"?>
          <BrandingOptions xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
            <LoginDisclaimer>${lib.escapeXML ''
              <form action="${startPath}">
                <button class="raised block emby-button button-submit">
                  Sign in with SSO
                </button>
              </form>
            ''}</LoginDisclaimer>
            <CustomCss>${lib.escapeXML ''
              a.raised.emby-button {
                padding: 0.9em 1em;
                color: inherit !important;
              }

              .disclaimerContainer {
                display: block;
              }
            ''}</CustomCss>
          </BrandingOptions>
        '';
      in
      {
        services.jellyfin = {
          enable = true;
          inherit (media) group;
          # nginx is the ingress; opening the port here would let clients bypass it.
          openFirewall = false;
          # The live database is under data/; pointing this at the state
          # directory would start jellyfin on an empty library.
          dataDir = "${stateDir}/data";
          configDir = "${stateDir}/config";
          inherit cacheDir;
          logDir = "${stateDir}/log";
        };

        environment.systemPackages = [ config.services.jellyfin.package ];

        sops.secrets.${clientSecret}.owner = "jellyfin";
        sops.templates."jellyfin-sso.xml" = {
          owner = "jellyfin";
          content = ssoConfig;
        };

        # Jellyfin records the plugin's state in its meta.json, so only that
        # is a writable copy; the rendered configs are read-only and the server
        # rewrites them, so each copy gets a mode. First, as upstream's
        # encoding.xml step exits early.
        systemd.services.jellyfin.preStart = lib.mkBefore ''
          rm -rf ${pluginsDir}/SSO-Auth_*
          install -d ${pluginDir} ${pluginsDir}/configurations
          ln -s ${plugin}/*.dll ${pluginDir}/
          ${lib.getExe pkgs.jq} '. + { status: "Active", autoUpdate: false }' ${plugin}/meta.json > ${pluginDir}/meta.json
          install -m 0600 ${
            config.sops.templates."jellyfin-sso.xml".path
          } ${pluginsDir}/configurations/SSO-Auth.xml
          install -m 0600 ${branding} ${configDir}/branding.xml
        '';

        systemd.tmpfiles.rules = [
          "d ${stateDir} 0755 jellyfin ${media.group} -"
          "d ${stateDir}/config 0755 jellyfin ${media.group} -"
          "d ${cacheDir} 0755 jellyfin ${media.group} -"
          "d ${stateDir}/log 0755 jellyfin ${media.group} -"
        ];

        # The plugin reads the portal's discovery document through the
        # ingress. The test VM has no DNS, and the ingress serves a
        # self-signed certificate whose CA only root can read.
        installTest.extraConfig = {
          networking.hosts."127.0.0.1" = [ "${sso.portal}.${public}" ];
          systemd.services.jellyfin = {
            after = [ "acme-${public}.service" ];
            wants = [ "acme-${public}.service" ];
            environment.SSL_CERT_FILE = "/run/jellyfin-test-ca.pem";
            serviceConfig.ExecStartPre = [
              "+${pkgs.coreutils}/bin/install -m 0444 ${
                config.security.acme.certs.${public}.directory
              }/chain.pem /run/jellyfin-test-ca.pem"
            ];
          };
        };
      };
  };

  evalTests = {
    # A plugin built for another server release fails to load.
    jellyfin-plugin-abi = config.perHost (realHosts den.aspects.services.jellyfin) (
      name: _:
      let
        system = config.flake.nixosConfigurations.${name};
      in
      lib.versions.majorMinor system.pkgs.jellyfin-plugin-sso.targetAbi
      == lib.versions.majorMinor system.config.services.jellyfin.package.version
    ) true;

    # Upstream's encoding.xml step ends the script early when nothing changed.
    jellyfin-prestart-renders-sso =
      config.perHost (realHosts den.aspects.services.jellyfin)
        (
          name: _:
          let
            beforeExit = lib.head (
              builtins.split "exit"
                config.flake.nixosConfigurations.${name}.config.systemd.services.jellyfin.preStart
            );
          in
          map (file: lib.hasInfix file beforeExit) [
            "/meta.json"
            "/SSO-Auth.xml"
            "/branding.xml"
          ]
        )
        [
          true
          true
          true
        ];

    jellyfin-install-trusts-ingress =
      config.installTests.perTestedHost den.aspects.services.jellyfin
        (
          name: host:
          let
            trust = system: system.config.systemd.services.jellyfin.environment ? SSL_CERT_FILE;
          in
          {
            installed = trust (config.installTests.installedSystem host);
            real = trust config.flake.nixosConfigurations.${name};
          }
        )
        {
          installed = true;
          real = false;
        };

    jellyfin-sso-config =
      config.perHost (realHosts den.aspects.services.jellyfin)
        (
          name: host:
          let
            c = config.flake.nixosConfigurations.${name}.config;
            template = c.sops.templates."jellyfin-sso.xml";
            has = fragment: lib.hasInfix fragment (compact template.content);
          in
          {
            inherit (template) owner;
            provider = has "<key><string>authelia</string></key>";
            endpoint = has "<OidEndpoint>https://${sso.portal}.${host.settings.system.networking.domains.public}</OidEndpoint>";
            secret = has "<OidSecret>${c.sops.placeholder.${clientSecret}}</OidSecret>";
            adminRoles = has "<AdminRoles><string>admins</string></AdminRoles>";
            roles = has "<Roles><string>admins</string><string>family</string></Roles>";
            roleClaim = has "<RoleClaim>groups</RoleClaim>";
            authorization = has "<EnableAuthorization>true</EnableAuthorization>";
            allFolders = has "<EnableAllFolders>true</EnableAllFolders>";
          }
        )
        {
          owner = "jellyfin";
          provider = true;
          endpoint = true;
          secret = true;
          adminRoles = true;
          roles = true;
          roleClaim = true;
          authorization = true;
          allFolders = true;
        };
  };
}
