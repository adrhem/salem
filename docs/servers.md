# A server for Salem

Salem syncs the folders you choose from a server you run, and plays them from the iPhone. Two kinds of servers:

- **WebDAV** serves your music folder as it is (plan D7). Two ways to get one:
  - **Quick, at home:** [rclone](https://rclone.org) serves a folder from a computer on your network with one command,
    without a certificate. It can also join several clouds and disks into one folder (below).
  - **Encrypted, at home or anywhere:** [hacdias/webdav](https://github.com/hacdias/webdav) in Docker, read-only,
    behind [Caddy](https://caddyserver.com) for HTTPS.
- **Subsonic**, if you already run [Navidrome](https://www.navidrome.org), [Gonic](https://github.com/sentriz/gonic)
  or another Subsonic-compatible server (plan D29).

Any WebDAV server works if it meets the requirements below; these are tested with Salem, as are Navidrome 0.65 and
Gonic 0.23.

## What Salem needs from a WebDAV server

- **HTTPS with a publicly trusted certificate, or plain HTTP on your local network.** iOS refuses self-signed
  certificates. Plain HTTP is allowed only to a private IP address (`192.168.x.x`, `10.x.x.x`, `172.16–31.x.x`), a
  `.local` name or a name without a domain; Salem refuses it anywhere else.
- **HTTP Basic authentication, or none.** Salem asks for a user and password only when the server asks for them; the
  password stays in the iPhone's Keychain, on that device only.
- **`PROPFIND` with `Depth: 1`**, reporting each file's size and modification date (an ETag is used when there is one).
- **`GET` with `Range`**, so a folder you don't keep downloaded shows its tracks' tags and covers without downloading
  them.
- **Read access only.** Salem never writes to the server.

## Quick: rclone on your network

rclone runs on macOS, Linux and Windows. On a computer that stays on and holds your music, make a password file for
the user `salem` (`htpasswd` asks for the password and stores only its hash; it comes with macOS, and with
`apache2-utils` on Debian and Ubuntu), then serve the folder:

```sh
htpasswd -B -c htpasswd salem
rclone serve webdav /path/to/music --addr :8080 --read-only --htpasswd htpasswd
```

In Salem, the address is the computer's IP and the port, e.g. `192.168.1.20:8080`: a local address without a scheme
means `http://`. Find the IP with `ipconfig getifaddr en0` on a Mac or `hostname -I` on Linux, and reserve it in your
router (DHCP reservation) so it doesn't change.

Without TLS, the password and the music travel unencrypted: anyone on the same network can read them. Use it on a
network you trust, with a password you use nowhere else. Away from home, Salem reports the server as unreachable and
syncs again once you're back.

## Encrypted: hacdias/webdav and Caddy

### Files

Put these three files in one folder on the server, for example `~/webdav/`.

`compose.yml`: replace `/path/to/music` with your music folder.

```yaml
services:
  webdav:
    image: ghcr.io/hacdias/webdav:v5.18.0
    command: -c /config.yml
    environment:
      WEBDAV_PASSWORD: ${WEBDAV_PASSWORD}
    volumes:
      - ./config.yml:/config.yml:ro
      - /path/to/music:/data:ro # read-only for the container too
    restart: unless-stopped

  caddy:
    image: caddy:2.10
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy-data:/data # certificates
    restart: unless-stopped

volumes:
  caddy-data:
```

`config.yml`: the WebDAV server. `R` is read-only permission.

```yaml
address: 0.0.0.0
port: 6065
directory: /data
permissions: R
behindProxy: true
users:
  - username: salem
    password: "{env}WEBDAV_PASSWORD"
```

`Caddyfile`: replace `music.example.com` with a name you own that points to the server.

```
music.example.com {
	reverse_proxy webdav:6065
}
```

Then a `.env` file next to them, with the password Salem will use (readable only by you: `chmod 600 .env`):

```
WEBDAV_PASSWORD=a-long-random-password
```

`openssl rand -base64 24` makes a good one. To keep only a hash on the server instead, put
`password: "{bcrypt}<hash>"` in `config.yml` (see hacdias/webdav's README) and leave out `.env` and `environment`.

### Run and check

```sh
docker compose up -d
curl -u salem -X PROPFIND -H "Depth: 1" https://music.example.com/
```

`curl` asks for the password and should print an XML listing (`207 Multi-Status`) of your music folder's top level.
Without the password the answer is `401`; a `PUT` gets `403`.

### Certificates and home-only servers

Caddy gets a Let's Encrypt certificate on its own when `music.example.com` is reachable from the internet on ports
80 and 443.

For a server reachable only at home, the certificate still has to be publicly trusted:

- Get it with a DNS challenge, which needs no open ports: Caddy built with your DNS provider's module, or a reverse
  proxy you already run (Traefik, Nginx Proxy Manager) with a wildcard certificate.
- Point the name to the server's address on your network in your local DNS (your router, Pi-hole, AdGuard Home).

Away from home, the name doesn't resolve: Salem reports the server as unreachable and syncs again once it's back, and
deletes nothing meanwhile.

## Several clouds and disks in one source: rclone's union

rclone reaches Google Drive, Dropbox, OneDrive, S3 and dozens more with your own accounts. Its `union` remote joins
several of them, and local disks, into one folder that it serves as WebDAV like any other: Salem sees one server.
Your cloud credentials stay in rclone, on your computer; Salem never sees them.

Add each cloud once with `rclone config` (it opens the provider's sign-in in a browser), then join them. Each
upstream is a remote and a path, or a local folder; `:ro` keeps rclone from ever writing there:

```sh
rclone config create music union upstreams "gdrive:Music:ro dropbox:Music:ro /path/to/music:ro"
rclone serve webdav music: --addr :8080 --read-only --htpasswd htpasswd
```

Folders with the same name merge: `Jazz` on Google Drive and `Jazz` on the disk show up as one `Jazz` folder. Keep
each file in one place only: when two upstreams hold the same path, Salem sees just one of them.

Every download goes through the computer running rclone: it fetches from the cloud as Salem asks. Leave out
`--etag-hash`, which reads every file whole to hash it on each listing.

## Subsonic: Navidrome, Gonic and others

If you already run a Subsonic server, add it as one: Salem downloads each track's original file through it (never a
transcoded stream), so seeks stay exact and albums gapless, as with WebDAV.

- **HTTPS, or plain HTTP on your local network,** as for WebDAV. The address includes the port if the server uses
  one: `192.168.1.20:4533` for Navidrome, `192.168.1.20:4747` for Gonic in its usual Docker setup.
- **A user and password** of the server. Salem signs in with a token made from the password, never the password
  itself; a server whose users sign in through LDAP doesn't accept tokens.
- **Downloads allowed** for that user: on Navidrome, `EnableDownloads` (on by default).

What you see is what the server makes of your library:

- **Gonic and Airsonic** list your folders as they are.
- **Navidrome** lists artists, then albums, from the tags, not your folders. To sync your real folders, serve the same
  music folder over WebDAV as well (rclone, above) and add that instead.
- Gonic 0.23 doesn't index AIFF files, nor files directly in its music folder (outside any subfolder).

Salem notices a file that changed, even with the same size (a retag), once the server has scanned it again: on
Navidrome, a full scan for files edited in place. A tag the server doesn't report goes unnoticed: Gonic reports no
ReplayGain, so adding it with a tool like rsgain isn't seen there.

## In Salem

Sources › + › WebDAV or Subsonic: the address (`music.example.com`, or `192.168.1.20:8080` for rclone), and the user
and password if the server asks for them (a Subsonic server always does). Salem checks them by listing the server,
then you choose the folders to sync. On an iPhone, allow *Local Network* when iOS asks if the server is on your
network.
