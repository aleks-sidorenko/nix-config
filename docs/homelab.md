# Homelab

`server` is a mini PC (Intel Core i3-7020U, 8 GB RAM, 2 TB SATA SSD) on the
home Wi-Fi, running `roles.home-server`. `server-vm` runs the same role as a
test guest; CI install-tests it in place of `server`.

## Services

| Service | Aspect | Site | Port | Access | State |
| --- | --- | --- | --- | --- | --- |
| Authelia (sign-in portal) | `services.authelia` | `auth` | 9091 | own login | `/var/lib/authelia-main` |
| Jellyfin (media server) | `services.jellyfin` | `jellyfin` | 8096 | own login, SSO for `admins`, `family` | `/var/lib/jellyfin` |
| Sonarr (series) | `services.sonarr` | `sonarr` | 8989 | `admins` | `/var/lib/sonarr` |
| Radarr (movies) | `services.radarr` | `radarr` | 7878 | `admins` | `/var/lib/radarr` |
| Prowlarr (indexers) | `services.prowlarr` | `prowlarr` | 9696 | `admins` | `/var/lib/private/prowlarr` |
| qBittorrent | `services.qbittorrent` | `qbittorrent` | 8080 | `admins` | `/var/lib/qbittorrent` |
| Calibre-Web (books) | `services.calibre-web` | `calibre` | 8083 | `admins`, `family` | `/var/lib/calibre-web` |
| MiniDLNA | `services.minidlna` | `minidlna` | 8200 | `admins` | `/var/cache/minidlna` |
| FlareSolverr | `services.flaresolverr` | none | 8191, loopback only | — | none |
| Recyclarr | `services.recyclarr` | none | — | — | `/var/lib/recyclarr` |
| Minecraft | `services.minecraft-server` | none | 25565 | — | `/var/lib/minecraft` |

- **Authelia** signs in the people in `services.authelia.users`
  (`modules/hosts/home-servers.nix`), each an identity with a
  `profile.json` and a group, `admins` or `family`. Passwords are the
  `user-<id>-password` hashes the Linux accounts read; the portal can't
  reset or change them. Passkeys and TOTP are enrolled per person, after a
  one-time code mailed through the `services.authelia.smtp` account
  (password `service-authelia-smtp-password`). Its JWT, session, storage
  and OIDC keys are generated on first start under
  `/var/lib/authelia-main/keys`; the storage key decrypts the enrolled
  devices, so it is backed up with the DB.
- **Jellyfin** signs people in through Authelia over OpenID Connect with
  the SSO plugin (`packages/jellyfin-plugin-sso`, linked into its plugin
  directory at every start). The plugin's config and the login page's
  "Sign in with SSO" button (branding) are rendered from nix at every
  start, so dashboard edits to either are lost. `admins` become Jellyfin
  administrators, `family` ordinary users with every library; an existing
  account of the same name is taken over, a missing one created. The client
  secret is `service-jellyfin-sso-client-secret` (`openssl rand -hex 32`),
  read by both Authelia and Jellyfin. Authelia warns that plaintext client
  secrets are deprecated; the follow-up is a hashed copy for Authelia beside
  the plain one Jellyfin sends.
- **Sonarr and Radarr** import finished downloads by hardlink, so downloads
  and the library share `/data`. Their API keys come from SOPS
  (`service-<app>-api-key`) and are rendered into each app's `config.xml`.
- **Prowlarr** feeds indexers to Sonarr and Radarr. FlareSolverr listens on
  loopback for the indexers behind a browser challenge; Prowlarr starts only
  once it serves, since a failed proxy check at startup disables those indexers.
- **Recyclarr** syncs TRaSH quality profiles into Sonarr and Radarr daily,
  directly over loopback. It targets 720p, with 1080p as a fallback.
- **qBittorrent**'s settings are rendered from nix at every start, with the
  web password from `service-qbittorrent-<user>-password`; the web login is
  the host's `primaryUser`. Peers connect on 17348 (TCP and UDP).
- **MiniDLNA** serves Movies and Series to TVs on the LAN. TVs find it over
  SSDP (UDP 1900) and stream from port 8200 directly; only its status page
  goes through the proxy.
- **Calibre-Web** keeps its library at `/data/media/Books` and creates an
  empty one on first start. It trusts the proxy's `Remote-User` header, but
  only signs in an account that exists, so every start adds one for each
  `services.authelia.users` entry (admin role for `admins`, viewer and
  download otherwise) and never touches an existing account. The one exception is Calibre-Web's seeded `admin`: `/login` is
  not header-gated, so every start replaces its default `admin123` with a
  random password no one can type.
- **Minecraft**: operators, whitelist, difficulty and gamerules are settings
  in `modules/hosts/home-servers.nix`; gamerules apply through a datapack on
  world load. The heap is 2 GB.

### Signing in to Jellyfin

- Browsers and the official Android and iOS apps: "Sign in with SSO" on
  the login page, then the portal.
- TVs and other clients that can't open the portal: Quick Connect (on by
  default). Choose Quick Connect on the TV, then enter its code in a
  signed-in browser or phone under the profile's Quick Connect page.
- Swiftfin and other clients without Quick Connect are not supported.
- A fresh install (a rebuilt `server`, `server-vm`) starts in Jellyfin's
  first-run wizard, which stays a one-time manual step: create the admin
  account under the owner's identity id, so SSO takes it over.

## Ingress

nginx serves each proxied service at `<site>.home.sidorenko.me`, the nginx
`domain` setting. On the tailnet those names resolve to the server's tailnet
address; on the LAN the router's DNS answers them with the server's LAN address
(split-horizon). Ports 80 and 443 are open on every interface, so both are
reachable. Every site is HTTPS under one wildcard certificate for
`*.home.sidorenko.me`, which the host orders and renews itself over DNS-01
(`service-ingress-acme-token`, a Cloudflare token); plain HTTP redirects. An
unknown name is refused on both ports: 444 on 80, a failed handshake on 443.

A site whose access names groups is behind forward auth: the apps behind it
trust every request that reaches them, on the LAN as on the tailnet, so nginx
asks Authelia about each request first (`auth_request`). Without a session
the browser is sent to the portal at `auth.home.sidorenko.me`, which signs
in once for every site: its session cookie is set on `home.sidorenko.me`.
A member of none of the site's groups gets 403. The app receives the person
as `Remote-User`, `Remote-Groups` and `Remote-Email`. The vhost's `allowedGroups`
(in the `vhosts` quirk) is the single source for both nginx's check and
Authelia's rule, and its `authBypass` paths skip sign-in: Sonarr, Radarr and
Prowlarr let `/api` through, where the app checks its own API key, so mobile
clients keep working; `/initialize.json`, which hands out that key, stays
behind sign-in. Jellyfin is never behind forward auth, which would break
its apps; it signs in through the portal itself (see Jellyfin above).

Forward auth guards the proxy path only: a local process on the host can
reach the loopback Calibre-Web, *arr apps and qBittorrent directly, as before
for the last two; Calibre-Web trusts whatever `Remote-User` it receives. The
portal's session lifetimes are Authelia's defaults, so the family should tick
"remember me" when signing in, or they are asked again often.

Before `just deploy server`, apply the `dns` stack (`just infra-apply dns`)
and the `router` stack, so `auth.home.sidorenko.me` resolves on the tailnet
and the LAN: without it every guarded site redirects to a name that does not
resolve, and Jellyfin cannot fetch the portal's OIDC discovery document.

Authelia's one-time codes go out through the `services.authelia.smtp`
account; the install test writes them to a file instead. Its keys live in
`/var/lib/authelia-main/keys` (see Authelia above). Before `server` deploys,
the owner supplies the family's display names and emails
(`identities/<id>/profile.json`), the SMTP address and sender (placeholders in
`modules/hosts/home-servers.nix`), `service-authelia-smtp-password` and
`service-jellyfin-sso-client-secret`, and
checks every `user-<id>-password` is a `$6$` hash (`mkpasswd -m sha-512`).
After the deploy works, `service-ingress-htpasswd` can leave
`secrets/nixos.yaml`; nothing reads it.

The records are the `dns` stack (`modules/infra/dns.nix`,
`just infra-apply dns`), in the `sidorenko.me` zone beside the static site's
apex, `www` and the mail records. A service gets a record by being included
on a host with `deploy`: nginx publishes each of its vhosts' names, Minecraft
publishes `minecraft.<public>`. Each name is an unproxied A record at the
host's tailnet address, read from the tailnet at plan time. `server-vm`
publishes nothing, since it would claim every name `server` does.

Evaluation fails when two hosts publish the same name (DNS would round-robin
between them) or one host publishes a name twice. The plan fails when two
tailnet devices share a hostname (remove the stale one in the admin
console) or a publishing host is not on the tailnet, rather
than planning its records away.

## Storage

```
/data/torrents/{Movies,Series,Books}  qBittorrent downloads
/data/media/{Movies,Series}           the Sonarr and Radarr libraries
/data/media/Books                     the Calibre library
```

Everything under `/data` sits on its own subvolume and survives reboots.
Service state lives under `/var/lib` (or `/var/cache`), bind-mounted from
`/persist`; root itself is reset at every boot (see
[architecture](architecture.md#storage)). All media services share the
`media` group.

## Network

The box has only Wi-Fi; its address on the LAN is reserved by the router
(see [Router](#router)). NetworkManager manages it, and the saved connection
is persisted state (`/etc/NetworkManager/system-connections`), not part of
this config: losing it takes the box off the network. The LAN domain is
`lan`, and the tailnet's MagicDNS domain comes first in the search list.

Tailscale joins unattended with the `system-tailscale-auth-key` secret, an
OAuth client secret, and retries until it succeeds. The key registers only a
tagged node, so the host advertises its `services.tailscale.tags` setting
(`tag:server`); a node removed from the tailnet rejoins at the next boot.
Darwin hosts join the same way through a launchd daemon.

The tailnet ACL is the `tailnet` stack (`modules/infra/tailnet.nix`,
`just infra-apply tailnet`). Its tags are every host's
`services.tailscale.tags`, each owned by `tag:registrar`, the OAuth client's
tag. Servers (`tag:server`) are reachable from the other tags on 22, 80, 443
and 25565 only; the other tags reach each other on every port, and SSH reaches
every tag. Removing a tag from den drops it from the ACL, so first re-advertise
the live node without it (`tailscale up --advertise-tags=…`), then apply: no
device may hold a tag the ACL no longer owns.

A reinstalled guest registers a new node and leaves the old one behind, which
trips the dns stack's ambiguous-hostname guard. Remove the old node in the
Tailscale admin console (Machines): the stacks' OAuth client deliberately has
no `devices:core` write scope, so nothing here can delete devices.

The firewall is open on all interfaces for SSH (22), HTTP and HTTPS (80, 443),
MiniDLNA (8200/TCP, 1900/UDP), qBittorrent peers (17348), Minecraft (25565) and
Tailscale (41641/UDP).

## Router

A MikroTik hAP ax³ is the LAN's router, DHCP and DNS server, managed by the
`router` stack (`modules/infra/router.nix`, `just infra-plan router`).

| Device | Address |
| --- | --- |
| router | `10.0.0.1` |
| `server` | `10.0.0.10`, static lease from its `system.networking.lan` setting |
| DHCP pool | `10.0.0.100`-`10.0.0.250` |

The router has no cables: its only uplink is a Wi-Fi station on `wifi2`
joining the upstream network, and every LAN device, `server` included, joins
the `SWEET-HOME` access point. Every ethernet port is a LAN bridge port, unused.
The SSID is the `system.networking.wifi.ssid` setting and the password
`system-wifi-password` in `secrets/nixos.yaml`; the router broadcasts them and
hosts including `system.networking.wifi` (`server`) join with a NetworkManager profile
that outranks any made by hand.
The library makes `wifi2` the station master, so the access point on that
radio is a virtual interface following the station: it shares the upstream's
channel and likely does not broadcast while the station has no upstream.
`server` must associate on `wifi1`'s band. `runtimeManaged` makes the stack
ignore the station's configuration and security: the upstream's SSID and
passphrase live only on the device, set by the bootstrap script and changed by
hand:

```
/interface wifi set wifi2 configuration.mode=station configuration.ssid="<upstream>" security.authentication-types=wpa2-psk,wpa3-psk security.passphrase="<passphrase>" disabled=no
```

`wifi1` is 5 GHz and `wifi2` 2.4 GHz, so the upstream must broadcast on
2.4 GHz (`/interface wifi scan wifi2`). The Wi-Fi country is the `country`
setting, in the string form RouterOS expects (`Ukraine`).

The API is reachable from the LAN only (`/ip service set api
address=10.0.0.0/24`), so plan and apply from a machine on `SWEET-HOME`. Off
the LAN, SSH to `server` and run the recipe there; that needs the owner's PGP
key usable on `server` (gpg-agent forwarding) and a checkout with the committed
state, since `infra/router/secrets.yaml` is not encrypted to `server`.

First-time setup of the device is in [bootstrap.md](bootstrap.md#4-router).

## Backups

restic backs each `home-server` host up every night at 03:00 (with up to
30 minutes' random delay) to its own repository in the R2 bucket `backups`
(managed by the `storage` stack, `just infra-plan storage`), at
`backups/<host>`. A night the host is off is skipped, not run at boot.

- **What**: `/home`, `/root`, the whole `/persist`, and the Calibre library.
  The rest of `/data` can be fetched again and is not backed up. Jellyfin's
  cache, temporary files, logs and build artifacts are excluded. The host's
  SSH key is under `/persist`, so a restore brings back its SOPS identity.
- **Retention**: 7 daily, 4 weekly, 6 monthly and 2 yearly snapshots.
- **Credentials** (SOPS): `service-restic-password` (the repository password)
  and `service-restic-r2-access-key-id` / `service-restic-r2-secret-access-key`
  (an R2 token limited to the bucket). Rotate the token by creating a new one,
  updating both secrets, deploying, then revoking the old one.
- **Failures are silent**: check `systemctl status restic-backups-default`.
- The install test turns the timer off: its VM has no network.

### Restore

On the host, or a fresh one with the same identity:

```bash
sudo -u restic restic-default snapshots
sudo restic-default restore --no-cache <snapshot-id> --target /tmp/restore --include /persist/var/lib/<service>
```

`restic-default` wraps restic with the repository, password and R2
credentials. Read-only commands run as the `restic` user, which owns the
cache; `restore` runs as root, so it skips the cache rather than leave
root-owned files in it.

If every device is lost, a restore needs only this repository and the PGP
private key that decrypts the SOPS secrets.

## Deploys and rollback

```bash
just deploy server            # build on the box and switch now
just deploy server --boot     # build on the box; switch at the next boot
```

Use `--boot` for changes that are risky to switch live, then reboot with
someone at the keyboard. The boot menu lists the last 3 generations, so
rolling back means choosing the previous entry. nh prunes old generations
weekly but always keeps the last 5 and anything from the last 7 days.

After a deploy, check that `systemctl --failed` is empty and that the sites
answer.
