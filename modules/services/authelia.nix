{
  config,
  den,
  lib,
  ...
}:
let
  inherit (lib) types;
  inherit (import ./_sso.nix) groups;

  user = "authelia-main";
  stateDir = "/var/lib/${user}";
  keysDir = "${stateDir}/keys";
  port = 9091;
  portal = "auth";

  adminsOf = users: lib.attrNames (lib.filterAttrs (_: u: lib.elem "admins" u.groups) users);

  realHosts =
    aspect:
    lib.filterAttrs (name: _: config.flake.nixosConfigurations ? ${name}) (config.hostsWith aspect);

  usersType = types.attrsOf (
    types.submodule (
      { name, ... }:
      {
        options = {
          identity = lib.mkOption {
            type = config.identityType;
            default = name;
            defaultText = "the attribute name";
            description = "The person signing in.";
          };
          groups = lib.mkOption {
            type = types.listOf (types.enum groups);
            description = "The groups whose sites the person may reach.";
          };
        };
      }
    )
  );

  # A person who signs in only here has nothing but a profile.
  unknownPeople =
    users:
    let
      unknown = lib.attrNames (lib.filterAttrs (_: u: !builtins.pathExists u.identity.profileFile) users);
    in
    {
      assertion = unknown == [ ];
      message = "services.authelia.users: no identity profile for ${lib.concatStringsSep ", " unknown}.";
    };

  evalUsers =
    users:
    (lib.evalModules {
      modules = [
        {
          options.users = lib.mkOption { type = usersType; };
          config = { inherit users; };
        }
      ];
    }).config.users;

  autheliaOf = name: config.flake.nixosConfigurations.${name}.config.services.authelia.instances.main;
in
{
  den.aspects.services.authelia = {
    includes = [
      den.aspects.security.sops
      den.aspects.services.nginx
      den.aspects.system.networking
    ];

    settings = {
      users = lib.mkOption {
        type = usersType;
        default = { };
        description = "Who can sign in, by identity, and their groups.";
      };
      smtp = lib.mkOption {
        type = types.submodule {
          options = {
            address = lib.mkOption {
              type = types.str;
              example = "submission://smtp.example.com:587";
              description = "Mail server the sign-in codes are sent through.";
            };
            sender = lib.mkOption {
              type = types.str;
              description = "Address the codes come from, and the account that signs in to the mail server.";
            };
          };
        };
        description = "The mail account that sends one-time codes.";
      };
    };

    vhosts = [
      {
        name = portal;
        inherit port;
      }
    ];

    # The DB holds enrolled passkeys and TOTP; the keys decrypt it.
    persist.directories = [
      {
        directory = stateDir;
        inherit user;
        group = user;
        mode = "0700";
      }
    ];

    installChecks =
      { host, ... }:
      let
        inherit (host.settings.system.networking.domains) public;
        portalName = "${portal}.${public}";
        status = "curl -sk -o /dev/null -w '%{http_code}' --resolve ${portalName}:443:127.0.0.1";
        # The harness gives every account the password `test`.
        signIn = builtins.toJSON {
          username = lib.head (adminsOf host.settings.services.authelia.users);
          password = "test";
          keepMeLoggedIn = false;
        };
      in
      [
        ''machine.wait_for_unit("${user}.service")''
        "machine.wait_until_succeeds(${builtins.toJSON ''[ "$(${status} https://${portalName}/api/health)" = 200 ]''})"
        "machine.succeed(${builtins.toJSON ''[ "$(${status} -H 'Content-Type: application/json' -d ${lib.escapeShellArg signIn} https://${portalName}/api/firstfactor)" = 200 ]''})"
      ];

    nixos =
      {
        config,
        host,
        pkgs,
        ...
      }:
      let
        inherit (host.settings.services.authelia) users smtp;
        inherit (host.settings.system.networking.domains) public;
        passwordOf = id: "authelia-user-${id}-password";
      in
      {
        assertions = [ (unknownPeople users) ];

        sops.secrets =
          lib.mapAttrs' (
            id: _:
            lib.nameValuePair (passwordOf id) {
              # The same hash the person's Linux account reads, so one change covers both.
              key = "user-${id}-password";
              owner = user;
            }
          ) users
          // {
            "service-authelia-smtp-password".owner = user;
          };

        # JSON is YAML, and keeps each substituted hash a quoted string.
        sops.templates."authelia-users.yml" = {
          owner = user;
          content = builtins.toJSON {
            users = lib.mapAttrs (id: u: {
              displayname = u.identity.profile.displayName;
              inherit (u.identity.profile) email;
              inherit (u) groups;
              password = config.sops.placeholder.${passwordOf id};
            }) users;
          };
        };

        services.authelia.instances.main = {
          enable = true;
          secrets = {
            jwtSecretFile = "${keysDir}/jwt";
            sessionSecretFile = "${keysDir}/session";
            storageEncryptionKeyFile = "${keysDir}/storage";
          };
          environmentVariables.AUTHELIA_NOTIFIER_SMTP_PASSWORD_FILE =
            config.sops.secrets."service-authelia-smtp-password".path;
          settings = {
            server.address = "tcp://127.0.0.1:${toString port}/";
            log.level = "info";
            # Accounts come from Nix, so the portal can't change a password.
            authentication_backend = {
              file = {
                path = config.sops.templates."authelia-users.yml".path;
                watch = false;
              };
              password_reset.disable = true;
              password_change.disable = true;
            };
            access_control = {
              default_policy = "deny";
              # Second-factor methods, passkeys among them, are only offered
              # while some rule asks for two factors. The name sits below the
              # wildcard certificate's reach, so no site can ever match it.
              rules = [
                {
                  domain = [ "enrol.${portal}.${public}" ];
                  policy = "two_factor";
                }
              ];
            };
            session.cookies = [
              {
                domain = public;
                authelia_url = "https://${portal}.${public}";
              }
            ];
            storage.local.path = "${stateDir}/db.sqlite3";
            notifier = {
              # The mail server may be unreachable at boot; a code is only
              # sent when someone enrols a device.
              disable_startup_check = true;
              smtp = {
                inherit (smtp) address sender;
                username = smtp.sender;
              };
            };
            webauthn = {
              enable_passkey_login = true;
              # A passkey that verified its user counts as both factors.
              experimental_enable_passkey_uv_two_factors = true;
            };
          };
        };

        # Made on the host rather than kept in sops: only Authelia reads them,
        # and the install test's `test` values could not pass its length and
        # PEM checks. Existing files are kept, or the DB would be unreadable.
        systemd.services."${user}-keys" = {
          description = "Generate Authelia's keys";
          before = [ "${user}.service" ];
          requiredBy = [ "${user}.service" ];
          path = [ pkgs.openssl ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = user;
            Group = user;
            StateDirectory = user;
            StateDirectoryMode = "0700";
            UMask = "0277";
          };
          script = ''
            install -d -m 0700 ${keysDir}
            cd ${keysDir}
            for key in jwt session storage oidc-hmac; do
              [ -e "$key" ] || openssl rand -hex 32 | tr -d '\n' > "$key"
            done
            [ -e oidc.pem ] || openssl genrsa -out oidc.pem 4096
          '';
        };

        # No network in the test VM; codes land in a file instead.
        installTest.extraConfig.services.authelia.instances.main = {
          settings.notifier = lib.mkForce {
            disable_startup_check = true;
            filesystem.filename = "${stateDir}/notification.txt";
          };
          # The SMTP password would configure a second notifier.
          environmentVariables = lib.mkForce { };
        };
      };
  };

  evalTests = {
    authelia-password-keys = config.perHost (realHosts den.aspects.services.authelia) (
      name: host:
      let
        inherit (config.flake.nixosConfigurations.${name}.config.sops) secrets;
      in
      lib.mapAttrs (id: _: {
        inherit (secrets."authelia-user-${id}-password") key owner;
      }) host.settings.services.authelia.users == lib.mapAttrs (id: _: {
        key = "user-${id}-password";
        owner = user;
      }) host.settings.services.authelia.users
    ) true;

    authelia-policies =
      config.perHost (realHosts den.aspects.services.authelia)
        (
          name: host:
          let
            s = (autheliaOf name).settings;
            inherit (host.settings.system.networking.domains) public;
          in
          {
            inherit (s.access_control) default_policy;
            reset = s.authentication_backend.password_reset.disable;
            change = s.authentication_backend.password_change.disable;
            startupCheck = s.notifier.disable_startup_check;
            cookies =
              s.session.cookies == [
                {
                  domain = public;
                  authelia_url = "https://${portal}.${public}";
                }
              ];
          }
        )
        {
          default_policy = "deny";
          reset = true;
          change = true;
          startupCheck = true;
          cookies = true;
        };

    authelia-passkeys =
      config.perHost (realHosts den.aspects.services.authelia)
        (
          name: _:
          let
            s = (autheliaOf name).settings;
            served = lib.mapAttrsToList (
              _: v: v.serverName
            ) config.flake.nixosConfigurations.${name}.config.services.nginx.virtualHosts;
            twoFactor = lib.filter (r: r.policy == "two_factor") s.access_control.rules;
          in
          {
            inherit (s.webauthn) enable_passkey_login experimental_enable_passkey_uv_two_factors;
            twoFactorRule = twoFactor != [ ];
            unserved = lib.all (r: lib.all (d: !lib.elem d served) r.domain) twoFactor;
          }
        )
        {
          enable_passkey_login = true;
          experimental_enable_passkey_uv_two_factors = true;
          twoFactorRule = true;
          unserved = true;
        };

    authelia-persists-state = config.perHost (realHosts den.aspects.services.authelia) (
      name: host:
      lib.any (d: d.dirPath == stateDir && d.user == user && d.mode == "0700")
        config.flake.nixosConfigurations.${name}.config.environment.persistence.${host.settings.storage.impermanence.root}.directories
    ) true;

    authelia-keys =
      config.perHost (realHosts den.aspects.services.authelia)
        (
          name: _:
          let
            unit = config.flake.nixosConfigurations.${name}.config.systemd.services."${user}-keys";
          in
          {
            inherit (unit) before requiredBy;
            inherit (unit.serviceConfig) User StateDirectory;
          }
        )
        {
          before = [ "${user}.service" ];
          requiredBy = [ "${user}.service" ];
          User = user;
          StateDirectory = user;
        };

    authelia-install-notifier =
      config.installTests.perTestedHost den.aspects.services.authelia
        (
          name: host:
          let
            notifier =
              system:
              let
                instance = system.config.services.authelia.instances.main;
              in
              {
                kinds = lib.attrNames (removeAttrs instance.settings.notifier [ "disable_startup_check" ]);
                smtpPassword = instance.environmentVariables ? AUTHELIA_NOTIFIER_SMTP_PASSWORD_FILE;
              };
          in
          {
            installed = notifier (config.installTests.installedSystem host);
            real = notifier config.flake.nixosConfigurations.${name};
          }
        )
        {
          installed = {
            kinds = [ "filesystem" ];
            smtpPassword = false;
          };
          real = {
            kinds = [ "smtp" ];
            smtpPassword = true;
          };
        };

    authelia-unknown-person = {
      expr = {
        person = unknownPeople (evalUsers {
          nobody.groups = [ "family" ];
        });
        group =
          (builtins.tryEval (
            builtins.deepSeq (evalUsers { nobody.groups = [ "strangers" ]; }).nobody.groups null
          )).success;
      };
      expected = {
        person = {
          assertion = false;
          message = "services.authelia.users: no identity profile for nobody.";
        };
        group = false;
      };
    };
  };
}
