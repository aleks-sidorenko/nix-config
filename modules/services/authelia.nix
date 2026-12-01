{
  config,
  den,
  lib,
  ...
}:
let
  inherit (lib) types;
  inherit (import ./_sso.nix) groups portal;
  realHosts = import ./_real-hosts.nix { inherit config lib; };

  user = "authelia-main";
  stateDir = "/var/lib/${user}";
  keysDir = "${stateDir}/keys";
  port = 9091;
  authz = "/internal/authelia/authz";

  guarded = lib.filter (v: v.allowedGroups != [ ]);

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

  arrApiBypass = (import ./_arr.nix { inherit den; }).apiBypass;

  autheliaOf = name: config.flake.nixosConfigurations.${name}.config.services.authelia.instances.main;
in
{
  den.quirks.sso-clients.description = "Apps that sign in through `services.authelia` over OpenID Connect: each an Authelia client without `client_secret`, plus `secretKey`, the sops key holding its secret: { client_id; client_name; secretKey; redirect_uris; scopes; authorization_policy; … }.";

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

    # Every person signs in, then each guarded site sends a visitor without a
    # session to the portal, admits its first member and refuses the first
    # person outside its groups, whatever site the Host header names.
    installChecks =
      { config, host, ... }:
      let
        inherit (host.settings.system.networking.domains) public;
        inherit (host.settings.services.authelia) users;
        portalName = "${portal}.${public}";
        inherit (import ./_sso-session.nix { inherit lib portalName; })
          call
          curl
          status
          jar
          signIn
          ;
        checksFor =
          vhost:
          let
            inherit (config.services.nginx.virtualHosts.${vhost.name}) serverName;
            url = "https://${serverName}/";
            admitted = id: lib.any (g: lib.elem g vhost.allowedGroups) users.${id}.groups;
            member = lib.findFirst admitted null (lib.attrNames users);
            outsider = lib.findFirst (id: !admitted id) null (lib.attrNames users);
          in
          [
            (call "succeed" ''[[ "$(${curl serverName "%{http_code} %{redirect_url}"} ${url})" == "302 https://${portalName}/"* ]]'')
          ]
          # The backend may still be starting.
          ++ lib.optional (member != null) (
            call "wait_until_succeeds" ''[ "$(${status serverName} -b ${jar member} ${url})" = 200 ]''
          )
          ++ lib.optionals (outsider != null) [
            (call "succeed" ''[ "$(${status serverName} -b ${jar outsider} ${url})" = 403 ]'')
            # Routed by the request line, while the Host header names the
            # enrolment rule, which admits anyone with two factors. HTTP/1.1,
            # as over HTTP/2 curl sends the request target's name instead.
            (call "succeed" ''[ "$(${status serverName} -b ${jar outsider} --http1.1 --request-target ${url} -H 'Host: enrol.${portalName}' ${url})" = 403 ]'')
          ];
      in
      [
        ''machine.wait_for_unit("${user}.service")''
        (call "wait_until_succeeds" ''[ "$(${status portalName} https://${portalName}/api/health)" = 200 ]'')
      ]
      ++ map signIn (lib.attrNames users)
      ++ lib.concatMap checksFor (guarded config.ingress.vhosts);

    nixos =
      {
        config,
        host,
        pkgs,
        sso-clients,
        ...
      }:
      let
        inherit (host.settings.services.authelia) users smtp;
        inherit (host.settings.system.networking.domains) public;
        passwordOf = id: "authelia-user-${id}-password";
        clientSecretOf = client: "authelia-sso-client-${client.client_id}";
        protected = guarded config.ingress.vhosts;

        # Settings render through a YAML generator that would quote a template
        # action as a string, so the clients are a file of their own. JSON is
        # YAML, and each secret's action renders a quoted, escaped string; an
        # unhashed secret must be marked as one.
        markerOf = client: "@client-secret-${client.client_id}@";
        clientsFile = pkgs.writeText "authelia-oidc-clients.yml" (
          lib.replaceStrings (map (c: builtins.toJSON (markerOf c)) sso-clients)
            (map (
              c:
              ''{{ secret "${config.sops.secrets.${clientSecretOf c}.path}" | printf "$plaintext$%s" | quote }}''
            ) sso-clients)
            (
              builtins.toJSON {
                identity_providers.oidc.clients = map (
                  c: removeAttrs c [ "secretKey" ] // { client_secret = markerOf c; }
                ) sso-clients;
              }
            )
        );

        rulesFor =
          vhost:
          let
            domain = [ config.services.nginx.virtualHosts.${vhost.name}.serverName ];
          in
          lib.optional (vhost.authBypass != [ ]) {
            inherit domain;
            policy = "bypass";
            resources = vhost.authBypass;
          }
          ++ [
            {
              inherit domain;
              policy = "one_factor";
              subject = map (g: "group:${g}") vhost.allowedGroups;
            }
          ];

        # The site nginx routed to, never the Host header: that can name
        # another site, whose bypass or rule would then judge the request.
        siteUrl =
          vhost: "https://${config.services.nginx.virtualHosts.${vhost.name}.serverName}$request_uri";

        # Only the auth subrequest's 401 becomes a redirect: without
        # proxy_intercept_errors the app's own 401s, as on a bypassed path,
        # reach the client unchanged. A credential header would reach the app.
        checkSignIn = vhost: ''
          auth_request ${authz};
          auth_request_set $authelia_user $upstream_http_remote_user;
          auth_request_set $authelia_groups $upstream_http_remote_groups;
          auth_request_set $authelia_email $upstream_http_remote_email;
          auth_request_set $authelia_name $upstream_http_remote_name;
          proxy_set_header Remote-User $authelia_user;
          proxy_set_header Remote-Groups $authelia_groups;
          proxy_set_header Remote-Email $authelia_email;
          proxy_set_header Remote-Name $authelia_name;
          proxy_set_header Proxy-Authorization "";
          error_page 401 =302 https://${portal}.${public}/?rd=${siteUrl vhost};
        '';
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
          }
          // lib.listToAttrs (
            map (
              client:
              lib.nameValuePair (clientSecretOf client) {
                key = client.secretKey;
                owner = user;
              }
            ) sso-clients
          );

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
          }
          # With these set, Authelia refuses to start without a client.
          // lib.optionalAttrs (sso-clients != [ ]) {
            oidcIssuerPrivateKeyFile = "${keysDir}/oidc.pem";
            oidcHmacSecretFile = "${keysDir}/oidc-hmac";
          };
          environmentVariables.AUTHELIA_NOTIFIER_SMTP_PASSWORD_FILE =
            config.sops.secrets."service-authelia-smtp-password".path;
          settings = {
            server = {
              address = "tcp://127.0.0.1:${toString port}/";
              # Only the portal's session counts, so every sign-in goes
              # through the portal.
              endpoints.authz.auth-request = {
                implementation = "AuthRequest";
                authn_strategies = [ { name = "CookieSession"; } ];
              };
            };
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
              ]
              ++ lib.concatMap rulesFor protected;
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
          # The issuer key turns on the template filter, which reads each
          # secret at start.
          settingsFiles = lib.optional (sso-clients != [ ]) clientsFile;
        };

        services.nginx.virtualHosts = lib.listToAttrs (
          map (
            vhost:
            lib.nameValuePair vhost.name {
              locations =
                lib.genAttrs ([ "/" ] ++ lib.attrNames vhost.locations) (_: {
                  extraConfig = checkSignIn vhost;
                })
                // {
                  ${authz} = {
                    proxyPass = "http://127.0.0.1:${toString port}/api/authz/auth-request";
                    # The URL is sent raw; Authelia cleans its path before
                    # matching, so `..` can't walk a request into a bypass.
                    extraConfig = ''
                      internal;
                      proxy_pass_request_body off;
                      proxy_set_header Content-Length "";
                      proxy_set_header X-Original-Method $request_method;
                      proxy_set_header X-Original-URL ${siteUrl vhost};
                      proxy_set_header X-Forwarded-For $remote_addr;
                    '';
                  };
                };
            }
          ) protected
        );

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

    # The Host header can name another site than the one nginx routed to, so
    # each guarded site is judged by its own name.
    authelia-judges-own-site = config.perHost (realHosts den.aspects.services.authelia) (
      name: _:
      let
        c = config.flake.nixosConfigurations.${name}.config;
      in
      lib.all (
        vhost:
        let
          v = c.services.nginx.virtualHosts.${vhost.name};
          configs = map (l: l.extraConfig) (lib.attrValues v.locations);
        in
        lib.hasInfix "X-Original-URL https://${v.serverName}$request_uri;" v.locations.${authz}.extraConfig
        && lib.hasInfix "?rd=https://${v.serverName}$request_uri;" v.locations."/".extraConfig
        && lib.all (e: !lib.hasInfix "$http_host" e && !lib.hasInfix "$host" e) configs
      ) (guarded c.ingress.vhosts)
    ) true;

    # A password in a header would reach the app, and sign in without the portal.
    authelia-cookie-only =
      config.perHost (realHosts den.aspects.services.authelia)
        (
          name: _:
          let
            c = config.flake.nixosConfigurations.${name}.config;
            guardedLocations = lib.concatMap (
              vhost: lib.attrValues (removeAttrs c.services.nginx.virtualHosts.${vhost.name}.locations [ authz ])
            ) (guarded c.ingress.vhosts);
          in
          {
            inherit ((autheliaOf name).settings.server.endpoints) authz;
            headersCleared = lib.all (
              l:
              lib.hasInfix ''proxy_set_header Proxy-Authorization "";'' l.extraConfig
              && lib.hasInfix "proxy_set_header Remote-Name $authelia_name;" l.extraConfig
            ) guardedLocations;
          }
        )
        {
          authz.auth-request = {
            implementation = "AuthRequest";
            authn_strategies = [ { name = "CookieSession"; } ];
          };
          headersCleared = true;
        };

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

    # Authelia matches the cleaned path and query against the whole pattern.
    arr-bypass-regex = {
      expr = lib.genAttrs [ "/api" "/api/v3/series" "/api?apikey=x" "/initialize.json" "/apifoo" "/" ] (
        path: builtins.match arrApiBypass path != null
      );
      expected = {
        "/api" = true;
        "/api/v3/series" = true;
        "/api?apikey=x" = true;
        "/initialize.json" = false;
        "/apifoo" = false;
        "/" = false;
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
