{
  config,
  den,
  lib,
  ...
}:
let
  s = config.flake.nixosConfigurations.server.config;
  persisted = map (d: d.dirPath) s.environment.persistence."/persist".directories;
  persistsAll = paths: {
    expr = lib.all (p: lib.elem p persisted) paths;
    expected = true;
  };
  inherit (config.flake.nixosConfigurations.server.pkgs) unstable;
  inherit (config.den.hosts.x86_64-linux.server.settings.services) minecraft-server authelia;
  sv = config.flake.nixosConfigurations.server-vm.config;

  diskLayout =
    c:
    let
      inherit (c.disko.devices.disk.root.content) partitions;
    in
    {
      partitions = lib.mapAttrs (_: p: { inherit (p) label size type; }) partitions;
      subvolumes = lib.mapAttrs (_: v: v.mountpoint) partitions.btrfs.content.subvolumes;
      neededForBoot = lib.attrNames (lib.filterAttrs (_: fs: fs.neededForBoot) c.fileSystems);
    };
in
{
  # Shared with server-vm in ../home-servers.nix.
  den.hosts.x86_64-linux.server = {
    deploy = { };
    settings = {
      # Read from the wireless NIC; the wired one is 34:e3:da:d9:c1:f1, for when the box is cabled.
      system.networking.lan = {
        address = "10.0.0.10";
        mac = "80:30:49:13:75:41";
      };
      storage.disko.device = "/dev/disk/by-id/ata-Fanxiang_S201_2TB_MX_00000000000020723";
    };
  };

  den.aspects.server = {
    includes = [
      den.aspects.roles.home-server
      den.aspects.system.networking.wifi
    ];
    nixos.imports = [ ./_hardware.nix ];
  };

  evalTests = {
    server-wifi = {
      expr =
        let
          inherit (s.networking.networkmanager.ensureProfiles) profiles environmentFiles;
        in
        {
          # The router's access point, so the two cannot drift.
          sameSsid =
            profiles.home-wifi.wifi.ssid
            == config.infraStacks.router.config.resource.routeros_wifi_configuration.home.ssid;
          readsSecret = environmentFiles == [ s.sops.templates."wifi.env".path ];
          secret = s.sops.secrets ? system-wifi-password;
        };
      expected = {
        sameSsid = true;
        readsSecret = true;
        secret = true;
      };
    };
    server-lan = {
      expr = config.den.hosts.x86_64-linux.server.settings.system.networking.lan;
      expected = {
        address = "10.0.0.10";
        mac = "80:30:49:13:75:41";
      };
    };

    server-nix-settings = {
      expr = {
        trusted-users = lib.unique s.nix.settings.trusted-users;
        inherit (s.nix.settings) use-xdg-base-directories;
      };
      expected = {
        trusted-users = [
          "root"
          "@wheel"
        ];
        use-xdg-base-directories = true;
      };
    };

    server-search = {
      expr = s.networking.search;
      expected = [
        "colobus-bramble.ts.net"
        "lan"
      ];
    };

    server-timezone = {
      expr = s.time.timeZone;
      expected = "UTC";
    };

    # Pinned apart from nixpkgs: the world cannot be downgraded.
    server-minecraft-pinned = {
      expr = s.services.minecraft-server.package.version;
      expected = "26.3";
    };
    server-tools = {
      expr = lib.subtractLists (map lib.getName s.environment.systemPackages) [
        "efibootmgr"
        "efitools"
        "efivar"
        "fwupd"
        "jellyfin"
      ];
      expected = [ ];
    };
    # A deploy never reformats, so a layout the live disk lacks would not boot.
    server-disk-layout = {
      expr = diskLayout s;
      expected = {
        partitions = {
          boot = {
            label = "boot";
            size = "1G";
            type = "EF00";
          };
          btrfs = {
            label = "root";
            size = "100%";
            type = "8300";
          };
        };
        subvolumes = {
          "@root" = "/";
          "@nix" = "/nix";
          "@log" = "/var/log";
          "@swap" = "/swap";
          "@persist" = "/persist";
          "@home" = "/home";
          "@data" = "/data";
        };
        neededForBoot = [
          "/persist"
          "/var/log"
        ];
      };
    };
    # The boot-time rollback restores this snapshot.
    disko-snapshots-blank-root = {
      expr = lib.hasInfix ''btrfs subvolume snapshot -r "$MNTPOINT/@root" "$MNTPOINT/@root-blank"'' s.disko.devices.disk.root.content.partitions.btrfs.content.postCreateHook;
      expected = true;
    };
    # disko's install test formats twice; the second run must not snapshot again.
    disko-blank-snapshot-idempotent = {
      expr = lib.hasInfix ''btrfs subvolume show "$MNTPOINT/@root-blank" >/dev/null 2>&1 || btrfs subvolume snapshot -r'' s.disko.devices.disk.root.content.partitions.btrfs.content.postCreateHook;
      expected = true;
    };
    server-firewall = {
      expr = {
        inherit (s.networking.firewall) allowedTCPPorts allowedUDPPorts interfaces;
      };
      expected = {
        allowedTCPPorts = [
          22
          80
          443
          8200
          17348
          25565
        ];
        allowedUDPPorts = [
          1900
          17348
          25565
          41641
        ];
        interfaces = { };
      };
    };
    server-backup-paths = {
      expr = s.services.restic.backups.default.paths;
      expected = [
        "/home"
        "/root"
        "/persist"
        "/data/media/Books"
      ];
    };
    server-has-sso = {
      expr = s.services.authelia.instances.main.enable;
      expected = true;
    };
    server-authelia-rules-from-vhosts = {
      expr =
        let
          inherit (s.services.authelia.instances.main.settings.access_control) rules;
          rulesOf = name: lib.filter (r: r.domain == [ "${name}.home.sidorenko.me" ]) rules;
        in
        lib.genAttrs [ "sonarr" "qbittorrent" "minidlna" "jellyfin" ] rulesOf;
      expected =
        let
          admitAdmins = name: {
            domain = [ "${name}.home.sidorenko.me" ];
            policy = "one_factor";
            subject = [ "group:admins" ];
          };
        in
        {
          sonarr = [
            {
              domain = [ "sonarr.home.sidorenko.me" ];
              policy = "bypass";
              resources = [ "^/api([/?].*)?$" ];
            }
            (admitAdmins "sonarr")
          ];
          qbittorrent = [ (admitAdmins "qbittorrent") ];
          minidlna = [ (admitAdmins "minidlna") ];
          jellyfin = [ ];
        };
    };
    server-authelia-users = {
      expr = builtins.fromJSON s.sops.templates."authelia-users.yml".content;
      expected =
        let
          person = id: groups: {
            displayname = authelia.users.${id}.identity.profile.displayName;
            inherit (authelia.users.${id}.identity.profile) email;
            inherit groups;
            password = s.sops.placeholder."authelia-user-${id}-password";
          };
        in
        {
          users = {
            alexander = person "alexander" [ "admins" ];
            ruslana = person "ruslana" [ "family" ];
            dima = person "dima" [ "family" ];
          };
        };
    };
    server-authelia-oidc-clients = {
      expr =
        let
          main = s.services.authelia.instances.main;
          action = ''{{ secret "${s.sops.secrets.authelia-sso-client-jellyfin.path}" | printf "$plaintext$%s" | quote }}'';
          # The action stands where a quoted string would.
          parsed = map (
            f: builtins.fromJSON (lib.replaceStrings [ action ] [ ''"rendered"'' ] f.text)
          ) main.settingsFiles;
        in
        {
          clients = map (c: {
            inherit (c)
              client_id
              redirect_uris
              consent_mode
              require_pkce
              pkce_challenge_method
              client_secret
              ;
          }) (lib.concatMap (p: p.identity_providers.oidc.clients) parsed);
          inherit (main.secrets) oidcIssuerPrivateKeyFile oidcHmacSecretFile;
        };
      expected = {
        clients = [
          {
            client_id = "jellyfin";
            redirect_uris = [ "https://jellyfin.home.sidorenko.me/sso/OID/redirect/authelia" ];
            consent_mode = "implicit";
            require_pkce = true;
            pkce_challenge_method = "S256";
            client_secret = "rendered";
          }
        ];
        oidcIssuerPrivateKeyFile = "/var/lib/authelia-main/keys/oidc.pem";
        oidcHmacSecretFile = "/var/lib/authelia-main/keys/oidc-hmac";
      };
    };
    # Losing these wipes saved connections on reboot and the box drops off the LAN.
    server-persists-network = persistsAll [
      "/etc/NetworkManager/system-connections"
      "/var/lib/NetworkManager"
    ];
    server-persists-qbittorrent = persistsAll [ "/var/lib/qbittorrent" ];
    server-qbittorrent-secret = {
      expr = s.sops.secrets ? service-qbittorrent-alexander-password;
      expected = true;
    };
    server-qbittorrent-vhost-auth = {
      expr =
        lib.hasInfix "auth_request /internal/authelia/authz;"
          s.services.nginx.virtualHosts.qbittorrent.locations."/".extraConfig;
      expected = true;
    };
    server-calibre-web-vhost-auth = {
      expr =
        lib.hasInfix "auth_request /internal/authelia/authz;"
          s.services.nginx.virtualHosts.calibre.locations."/".extraConfig;
      expected = true;
    };
    server-persists-jellyfin = persistsAll [ "/var/lib/jellyfin" ];
    server-persists-minidlna = persistsAll [ "/var/cache/minidlna" ];
    server-persists-calibre-web = persistsAll [ "/var/lib/calibre-web" ];
    server-persists-sonarr = persistsAll [ "/var/lib/sonarr" ];
    server-sonarr-from-unstable = {
      expr = s.services.sonarr.package.outPath;
      expected = unstable.sonarr.outPath;
    };
    server-persists-radarr = persistsAll [ "/var/lib/radarr" ];
    server-radarr-from-unstable = {
      expr = s.services.radarr.package.outPath;
      expected = unstable.radarr.outPath;
    };
    server-persists-prowlarr = persistsAll [ "/var/lib/private/prowlarr" ];
    server-prowlarr-from-unstable = {
      expr = s.services.prowlarr.package.outPath;
      expected = unstable.prowlarr.outPath;
    };
    # Prowlarr's state lives under it, and systemd refuses a looser mode.
    server-private-state-mode = {
      expr = lib.elem "d /var/lib/private 0700 root root -" s.systemd.tmpfiles.rules;
      expected = true;
    };
    server-flaresolverr-from-unstable = {
      expr = s.services.flaresolverr.package.outPath;
      expected = unstable.flaresolverr.outPath;
    };
    server-persists-recyclarr = persistsAll [ "/var/lib/recyclarr" ];
    server-recyclarr-targets-arr-ports = {
      expr =
        let
          content = s.sops.templates."recyclarr.yml".content;
        in
        map (url: lib.hasInfix "base_url: ${url}\n" content) [
          "http://localhost:8989"
          "http://localhost:7878"
        ];
      expected = [
        true
        true
      ];
    };
    server-recyclarr-from-unstable = {
      expr = lib.elem unstable.recyclarr.outPath (map (p: p.outPath) s.environment.systemPackages);
      expected = true;
    };
    server-persists-minecraft = persistsAll [ "/var/lib/minecraft" ];
    server-minecraft-from-unstable = {
      expr = s.services.minecraft-server.package.outPath;
      expected = unstable.minecraft-server.outPath;
    };
    server-minecraft-settings = {
      expr = {
        ops = lib.importJSON (builtins.toFile "ops.json" s.environment.etc."minecraft/ops.json".text);
        difficulty = s.services.minecraft-server.serverProperties.difficulty;
        whitelist = s.services.minecraft-server.serverProperties.white-list;
        inherit (minecraft-server) gamerules;
        inherit (s.services.minecraft-server) jvmOpts;
        datapackInstalled = lib.hasInfix "datapacks/nix-gamerules" s.systemd.services.minecraft-server.preStart;
        firewall = {
          tcp = lib.elem 25565 s.networking.firewall.allowedTCPPorts;
          udp = lib.elem 25565 s.networking.firewall.allowedUDPPorts;
        };
      };
      expected = {
        ops = [
          {
            uuid = "036251c9-562e-48b6-af54-1ae7a154c01f";
            name = "s1dus";
            level = 4;
            bypassesPlayerLimit = true;
          }
        ];
        difficulty = "hard";
        whitelist = "true";
        gamerules = {
          keep_inventory = true;
          mob_griefing = true;
        };
        datapackInstalled = true;
        jvmOpts = "-Xms2G -Xmx2G";
        firewall = {
          tcp = true;
          udp = true;
        };
      };
    };
    # The live box's state, exactly: a missing path comes up empty after the first
    # reboot, an extra one is state the live box never had.
    server-persists-live-state = {
      expr = lib.sort lib.lessThan persisted;
      expected = lib.sort lib.lessThan [
        "/var/lib/acme"
        "/var/lib/authelia-main"
        "/var/lib/jellyfin"
        "/var/lib/minecraft"
        "/var/lib/sonarr"
        "/var/lib/radarr"
        "/var/lib/qbittorrent"
        "/var/lib/recyclarr"
        "/var/lib/calibre-web"
        "/var/lib/tailscale"
        "/var/lib/NetworkManager"
        "/var/lib/nixos"
        "/var/lib/systemd"
        "/var/lib/private/prowlarr"
        "/var/cache/minidlna"
        "/etc/NetworkManager/system-connections"
      ];
    };
    # The join key is an OAuth client secret, which registers only a tagged node.
    server-tailscale-tags = {
      expr = s.services.tailscale.extraUpFlags;
      expected = [ "--advertise-tags=tag:server" ];
    };
    # server-vm mirrors server's services; only the deployed host is published.
    server-publishes-dns-names = {
      expr = lib.unique (map (r: r.hostname) config.infraStacks.dns.config.locals.service_records);
      expected = [ "server" ];
    };
    server-vm-disk-like-server = {
      expr = diskLayout sv;
      expected = diskLayout s;
    };
    # The guest stands in for server in CI, so it must run what server runs.
    server-vm-like-server =
      let
        sections = c: {
          # Joins the Wi-Fi network, which the guest has no radio for.
          units = lib.remove "NetworkManager-ensure-profiles" (
            lib.attrNames (
              lib.filterAttrs (_: u: u.enable && lib.elem "multi-user.target" u.wantedBy) c.systemd.services
            )
          );
          timers = lib.attrNames c.systemd.timers;
          vhosts = lib.attrNames c.services.nginx.virtualHosts;
          users = lib.mapAttrs (_: u: lib.naturalSort u.extraGroups) c.users.users;
        };
      in
      {
        expr = sections sv;
        expected = sections s;
      };
    deploy-only-server = {
      expr = lib.attrNames config.flake.deploy.nodes;
      expected = [ "server" ];
    };
    deploy-server = {
      expr = {
        inherit (config.flake.deploy.nodes.server) hostname sshUser;
        inherit (config.flake.deploy.nodes.server.profiles.system) interactiveSudo;
      };
      expected = {
        interactiveSudo = false;
        hostname = "server";
        sshUser = "alexander";
      };
    };
  };
}
