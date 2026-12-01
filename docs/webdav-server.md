# A WebDAV server for Salem

Salem syncs the folders you choose from a WebDAV server you run (plan D7). Two ways to get one:

- **Quick, at home:** [rclone](https://rclone.org) serves a folder from a computer on your network with one command,
  without a certificate.
- **Encrypted, at home or anywhere:** [hacdias/webdav](https://github.com/hacdias/webdav) in Docker, read-only, behind
  [Caddy](https://caddyserver.com) for HTTPS.

Any WebDAV server works if it meets the requirements below; both of these are tested with Salem.

## What Salem needs

- **HTTPS with a publicly trusted certificate, or plain HTTP on your local network.** iOS refuses self-signed
  certificates. Plain HTTP is allowed only to a private IP address (`192.168.x.x`, `10.x.x.x`, `172.16–31.x.x`), a
  `.local` name or a name without a domain; Salem refuses it anywhere else.
- **HTTP Basic authentication.** The password stays in the iPhone's Keychain, on that device only.
- **`PROPFIND` with `Depth: 1`**, reporting each file's size and modification date (an ETag is used when there is one).
- **`GET`**, ideally with `Range`, so an interrupted download resumes.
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

## In Salem

Sources › Add WebDAV Server: the address (`music.example.com`, or `192.168.1.20:8080` for rclone), the user `salem`,
and its password. Salem checks them by listing the server, then you choose the folders to sync. On an iPhone, allow
*Local Network* when iOS asks if the server is on your network.
