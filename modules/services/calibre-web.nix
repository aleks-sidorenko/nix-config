{
  config,
  den,
  lib,
  ...
}:
let
  sso = import ./_sso.nix;
  vhostName = "calibre";
  allowedGroups = [
    sso.admins
    sso.family
  ];
  realHosts = import ./_real-hosts.nix { inherit config lib; };
  webPort = 8083;
  dataDir = "/var/lib/calibre-web";
  user = "calibre-web";
  # Values of the role and sidebar flags in cps/constants.py: ADMIN_USER_ROLES
  # (every role but anonymous), ROLE_DOWNLOAD | ROLE_VIEWER, ADMIN_USER_SIDEBAR.
  adminRole = 479;
  memberRole = 258;
  sidebar = 262143;
  # The header only signs in an account that exists, and Calibre-Web never
  # creates one: each person gets one, its password random and unhashed so
  # only the proxy signs it in. Existing accounts are left alone, except the
  # seeded admin, whose well-known password would let anyone the portal
  # admits sign in as an admin through the app's own form. The app fills the
  # locale columns in Python rather than in the schema; a NULL there hides
  # every book.
  accountsSql =
    users:
    let
      quote = s: "'${lib.replaceStrings [ "'" ] [ "''" ] s}'";
      role = u: toString (if lib.elem sso.admins u.groups then adminRole else memberRole);
      add = id: u: ''
        insert into user (name, email, role, password, sidebar_view, kindle_mail,
          locale, default_language, denied_tags, allowed_tags, denied_column_value,
          allowed_column_value, view_settings, kobo_only_shelves_sync)
        select ${quote id}, ${quote u.identity.profile.email}, ${role u}, hex(randomblob(32)),
          ${toString sidebar}, ''', coalesce(config_default_locale, 'en'),
          coalesce(config_default_language, 'all'), ''', ''', ''', ''', '{}', 0
        from settings
        where not exists (select 1 from user where lower(name) = lower(${quote id}));
      '';
    in
    ''
      begin;
      ${lib.concatStrings (lib.mapAttrsToList add users)}
      update user set password = hex(randomblob(32)) where name = 'admin';
      commit;
    '';
  libraryDirOf =
    host:
    let
      media = import ./_media.nix host;
    in
    media.mediaDir media.categories.books;
in
{
  den.aspects.services.calibre-web = {
    includes = [
      den.aspects.services.authelia
      den.aspects.services.media
    ];
    persist.directories = [ dataDir ];
    # Hand-curated and small, unlike the re-downloadable libraries.
    backup =
      { host, ... }:
      {
        paths = [ (libraryDirOf host) ];
      };
    installChecks =
      { config, host, ... }:
      let
        inherit (host.settings.system.networking.domains) public;
        inherit (host.settings.services.authelia) users;
        session = import ./_sso-session.nix {
          inherit lib;
          portalName = "${sso.portal}.${public}";
        };
        inherit (config.services.nginx.virtualHosts.${vhostName}) serverName;
        member = lib.findFirst (id: lib.elem sso.family users.${id}.groups) null (lib.attrNames users);
      in
      [
        ''machine.wait_for_unit("calibre-web.service")''
        # The unit is active before the server listens.
        "machine.wait_for_open_port(${toString webPort})"
        # Straight to the backend: through the portal the visitor is already
        # signed in, and the form only redirects. A sign-in redirects and a
        # bad token answers 400; a refused password draws the form again.
        ''machine.succeed("j=$(mktemp); t=$(curl -sf -c $j http://127.0.0.1:${toString webPort}/login | grep -o 'name=\"csrf_token\" value=\"[^\"]*' | cut -d'\"' -f4); [ \"$(curl -s -o /dev/null -w '%{http_code}' -b $j --data-urlencode csrf_token=$t -d username=admin -d password=admin123 http://127.0.0.1:${toString webPort}/login)\" = 200 ]")''
        ''machine.succeed("journalctl -u calibre-web.service | grep -q 'Login failed for user \"admin\"'")''
      ]
      # The logout link is only drawn for a signed-in user; the login form has none.
      ++ lib.optionals (member != null) [
        (session.signIn member)
        (session.call "wait_until_succeeds" "curl -sk -b ${session.jar member} --resolve ${serverName}:443:127.0.0.1 https://${serverName}/ | grep -q 'id=\"logout\"'")
      ];

    vhosts = [
      {
        name = vhostName;
        inherit allowedGroups;
        port = webPort;
        # Books and comics can be large.
        clientMaxBodySize = "512m";
      }
    ];

    nixos =
      { host, pkgs, ... }:
      let
        media = import ./_media.nix host;
        libraryDir = libraryDirOf host;
      in
      {

        services.calibre-web = {
          enable = true;
          inherit user dataDir;
          inherit (media) group;
          listen = {
            # The proxy connects over IPv4; upstream defaults to ::1.
            ip = "127.0.0.1";
            port = webPort;
          };
          openFirewall = false;
          options = {
            calibreLibrary = libraryDir;
            enableBookUploading = true;
            enableBookConversion = true;
            enableKepubify = true;
            # The portal has already admitted the visitor and overwrites the
            # header; the backend only listens on loopback.
            reverseProxyAuth = {
              enable = true;
              header = "Remote-User";
            };
          };
        };

        systemd = {
          services = {
            # After upstream's step, whose migrations create the tables.
            calibre-web.serviceConfig.ExecStartPre = lib.mkAfter [
              "${pkgs.sqlite}/bin/sqlite3 -bail ${dataDir}/app.db \".read ${pkgs.writeText "calibre-web-accounts.sql" (accountsSql host.settings.services.authelia.users)}\""
            ];

            # A separate oneshot rather than a preStart: upstream's ExecStartPre
            # checks metadata.db, and ours must run before it.
            calibre-init = {
              description = "Initialize an empty Calibre library";
              before = [ "calibre-web.service" ];
              requiredBy = [ "calibre-web.service" ];
              # calibredb needs a writable HOME; the service user has none.
              environment.HOME = dataDir;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                User = user;
                Group = media.group;
              };
              script = ''
                if [ ! -f "${libraryDir}/metadata.db" ]; then
                  ${pkgs.calibre}/bin/calibredb --with-library="${libraryDir}" list >/dev/null
                fi
              '';
            };
          };

          tmpfiles.rules = [
            "d ${libraryDir} 0775 ${user} ${media.group} -"
          ];
        };

        # calibredb and ebook-convert.
        environment.systemPackages = [ pkgs.calibre ];
      };
  };

  evalTests = {
    calibre-web-proxy-auth =
      config.perHost (realHosts den.aspects.services.calibre-web)
        (
          name: _:
          let
            c = config.flake.nixosConfigurations.${name}.config;
          in
          {
            inherit (c.services.calibre-web.options) reverseProxyAuth;
            groups = (lib.findFirst (v: v.name == vhostName) null c.ingress.vhosts).allowedGroups;
          }
        )
        {
          reverseProxyAuth = {
            enable = true;
            header = "Remote-User";
          };
          groups = [
            "admins"
            "family"
          ];
        };

    calibre-web-accounts =
      config.perHost (realHosts den.aspects.services.calibre-web)
        (
          name: host:
          let
            steps =
              config.flake.nixosConfigurations.${name}.config.systemd.services.calibre-web.serviceConfig.ExecStartPre;
            users = host.settings.services.authelia.users;
            sql = accountsSql users;
          in
          {
            # Upstream's migrations run first.
            last = lib.length steps > 1 && lib.hasInfix "calibre-web-accounts.sql" (lib.last steps);
            everyone = lib.all (id: lib.hasInfix "select '${id}', " sql) (lib.attrNames users);
            admins = lib.all (
              id:
              lib.hasInfix "select '${id}', '${users.${id}.identity.profile.email}', ${toString adminRole}," sql
              == lib.elem sso.admins users.${id}.groups
            ) (lib.attrNames users);
            seededAdmin = lib.hasInfix "where name = 'admin'" sql;
          }
        )
        {
          last = true;
          everyone = true;
          admins = true;
          seededAdmin = true;
        };
  };
}
