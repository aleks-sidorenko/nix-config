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
  accounts = "calibre-web-accounts";
  # Values of the role and sidebar flags in cps/constants.py: ADMIN_USER_ROLES
  # (every role but anonymous), ROLE_DOWNLOAD | ROLE_VIEWER, ADMIN_USER_SIDEBAR.
  adminRole = 479;
  memberRole = 258;
  sidebar = 262143;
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
        ''machine.wait_for_unit("${accounts}.service")''
        # Straight to the backend: through the portal the visitor is already
        # signed in, and the form only redirects.
        ''machine.succeed("j=$(mktemp); t=$(curl -sf -c $j http://127.0.0.1:${toString webPort}/login | grep -o 'name=\"csrf_token\" value=\"[^\"]*' | cut -d'\"' -f4); curl -s -b $j --data-urlencode csrf_token=$t -d username=admin -d password=admin123 http://127.0.0.1:${toString webPort}/login | grep -q 'Wrong Username or Password'")''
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
        accountsScript = pkgs.writeText "${accounts}.py" ''
          import json, secrets, sqlite3, sys

          people = json.loads(sys.argv[1])
          db = sqlite3.connect(sys.argv[2], timeout=30)

          # Columns the app fills in Python rather than in the schema; a NULL
          # in them breaks the home page and hides every book.
          locale, language = db.execute(
              "select coalesce(config_default_locale, 'en'),"
              " coalesce(config_default_language, 'all') from settings"
          ).fetchone()

          for p in people:
              db.execute(
                  "insert into user (name, email, role, password, sidebar_view,"
                  " kindle_mail, locale, default_language, denied_tags, allowed_tags,"
                  " denied_column_value, allowed_column_value, view_settings,"
                  " kobo_only_shelves_sync)"
                  " select ?, ?, ?, ?, ?, ''', ?, ?, ''', ''', ''', ''', '{}', 0"
                  " where not exists (select 1 from user where lower(name) = lower(?))",
                  (p["name"], p["email"], p["role"],
                   # Random and unhashed, so only the proxy signs in.
                   secrets.token_hex(32), p["sidebar"], locale, language, p["name"]),
              )

          # The seeded admin's well-known password would let anyone the portal
          # admits sign in through the app's own form as an admin.
          db.execute("update user set password = ? where name = 'admin'",
                     (secrets.token_hex(32),))
          db.commit()
        '';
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
            # The header only signs in an account that exists, and Calibre-Web
            # never creates one. Accounts that exist are never touched, except
            # the seeded admin's password, replaced at every start. After
            # and Requires on the service order this behind its pre-start
            # migrations, which create the tables.
            ${accounts} = {
              description = "Create Calibre-Web accounts for the household";
              after = [ "calibre-web.service" ];
              requires = [ "calibre-web.service" ];
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                User = user;
                Group = media.group;
              };
              script = ''
                ${pkgs.python3}/bin/python3 ${accountsScript} ${
                  lib.escapeShellArg (
                    builtins.toJSON (
                      lib.mapAttrsToList (id: u: {
                        name = id;
                        inherit (u.identity.profile) email;
                        role = if lib.elem sso.admins u.groups then adminRole else memberRole;
                        inherit sidebar;
                      }) host.settings.services.authelia.users
                    )
                  )
                } ${dataDir}/app.db
              '';
            };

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
            c = config.flake.nixosConfigurations.${name}.config;
            script = c.systemd.services.${accounts}.script;
            users = host.settings.services.authelia.users;
          in
          {
            requires = c.systemd.services.${accounts}.requires;
            everyone = lib.all (id: lib.hasInfix ''"name":"${id}"'' script) (lib.attrNames users);
            admins = lib.all (
              id:
              lib.hasInfix ''"name":"${id}","role":${toString adminRole}'' script
              == lib.elem sso.admins users.${id}.groups
            ) (lib.attrNames users);
          }
        )
        {
          requires = [ "calibre-web.service" ];
          everyone = true;
          admins = true;
        };
  };
}
