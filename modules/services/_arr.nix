# What sonarr, radarr and prowlarr share.
{ den }:
let
  sso = import ./_sso.nix;

  # The app checks its API key on these itself; mobile clients sign in with it.
  apiBypass = "^/api([/?].*)?$";

  vhost = name: port: {
    inherit name port;
    # config.xml sets External authentication: the app authenticates nobody
    # and serves its API key to whoever asks.
    allowedGroups = [ sso.admins ];
    authBypass = [ apiBypass ];
  };

  # An API key secret and a config.xml rendered from it, installed before each
  # start, the service user, and the package on PATH.
  common =
    {
      name,
      title,
      port,
      dataDir,
      group,
    }:
    { config, lib, ... }:
    let
      secret = "service-${name}-api-key";
      template = "${name}-config.xml";
    in
    {
      sops.secrets.${secret} = {
        owner = name;
        inherit group;
        mode = "0400";
      };

      sops.templates.${template} = {
        content = ''
          <Config>
            <BindAddress>127.0.0.1</BindAddress>
            <Port>${toString port}</Port>
            <ApiKey>${config.sops.placeholder.${secret}}</ApiKey>
            <AuthenticationMethod>External</AuthenticationMethod>
            <AuthenticationRequired>DisabledForLocalAddresses</AuthenticationRequired>
            <LogLevel>info</LogLevel>
            <AnalyticsEnabled>False</AnalyticsEnabled>
            <LogDbEnabled>False</LogDbEnabled>
            <InstanceName>${title}</InstanceName>
          </Config>
        '';
        owner = name;
        inherit group;
        mode = "0400";
      };

      users.users.${name} = {
        isSystemUser = true;
        group = lib.mkForce group;
        extraGroups = [ "users" ];
        home = dataDir;
        createHome = true;
        description = "${title} user";
      };

      # cp keeps the source's mode; the template is read-only, so an explicit mode
      # is required or the app can't rewrite its own config next start.
      systemd.services.${name}.preStart = ''
        install -m 0600 ${config.sops.templates.${template}.path} ${dataDir}/config.xml
      '';

      environment.systemPackages = [ config.services.${name}.package ];
    };

  # The aspect for one *arr app; `nixos` takes the media layout and returns
  # the app's own NixOS module.
  aspect =
    {
      name,
      title,
      port,
      dataDir,
      apiVersion,
      checks ? [ ],
      nixos,
    }:
    {
      includes = [
        den.aspects.services.media
        den.aspects.security.sops
        den.aspects.services.authelia
      ];
      persist.directories = [ dataDir ];
      # The page that hands out the API key stays behind sign-in; the API
      # reaches the app, which refuses a request without the key. A Host
      # header naming this site doesn't open the API of another guarded site;
      # over HTTP/2 curl would replace it with the request target's name.
      installChecks =
        { config, ... }:
        let
          serverNameOf = vhost: config.services.nginx.virtualHosts.${vhost}.serverName;
          own = serverNameOf name;
          api = "/api/${apiVersion}/system/status";
          statusIs =
            code: site: args:
            "machine.wait_until_succeeds(${builtins.toJSON ''[ "$(curl -sk -o /dev/null -w '%{http_code}' --resolve ${site}:443:127.0.0.1 ${args})" = ${toString code} ]''})";
          others = builtins.filter (
            v:
            v.name != name
            && v.allowedGroups != [ ]
            && builtins.all (r: builtins.match r api == null) v.authBypass
          ) config.ingress.vhosts;
          spoofing =
            v:
            let
              site = serverNameOf v.name;
            in
            statusIs 302 site
              "--http1.1 --request-target https://${site}${api} -H 'Host: ${own}' https://${site}/";
        in
        [
          ''machine.wait_for_unit("${name}.service")''
          (statusIs 302 own "https://${own}/initialize.json")
          (statusIs 401 own "https://${own}${api}")
        ]
        ++ map spoofing others
        ++ checks;
      vhosts = [ (vhost name port) ];
      nixos =
        { host, ... }:
        let
          media = import ./_media.nix host;
        in
        {
          imports = [
            (common {
              inherit
                name
                title
                port
                dataDir
                ;
              inherit (media) group;
            })
            (nixos media)
          ];
        };
    };
in
{
  inherit aspect apiBypass;

  # sonarr and radarr, each managing one media category.
  manager =
    {
      name,
      title,
      port,
      category,
    }:
    let
      dataDir = "/var/lib/${name}";
    in
    aspect {
      inherit
        name
        title
        port
        dataDir
        ;
      apiVersion = "v3";
      nixos =
        media:
        { pkgs, ... }:
        {
          services.${name} = {
            enable = true;
            package = pkgs.unstable.${name};
            user = name;
            inherit (media) group;
            inherit dataDir;
            # nginx is the ingress; opening the port here would let clients bypass it.
            openFirewall = false;
            settings.server.port = port;
          };

          systemd.tmpfiles.rules = [
            "d ${dataDir} 0755 ${name} ${media.group} -"
            "d ${media.libraryRoot} 0775 ${name} ${media.group} -"
            "d ${media.mediaDir media.categories.${category}} 0775 ${name} ${media.group} -"
          ];
        };
    };
}
