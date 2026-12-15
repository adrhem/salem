# Un servidor para Salem

Salem sincroniza las carpetas que elijas de un servidor que tú administras, y las reproduce desde el iPhone. Hay dos
tipos de servidores:

- **WebDAV** sirve tu carpeta de música tal como está. Dos formas de tener uno:
  - **Rápido, en casa:** [rclone](https://rclone.org) sirve una carpeta desde una computadora de tu red con un solo
    comando, sin certificado. También puede juntar varias nubes y discos en una sola carpeta (más abajo).
  - **Cifrado, en casa o en cualquier lugar:** [hacdias/webdav](https://github.com/hacdias/webdav) en Docker, de solo
    lectura, detrás de [Caddy](https://caddyserver.com) para HTTPS.
- **Subsonic**, si ya usas [Navidrome](https://www.navidrome.org), [Gonic](https://github.com/sentriz/gonic) u otro
  servidor compatible con Subsonic.

Cualquier servidor WebDAV funciona si cumple los requisitos de abajo; estos están probados con Salem, igual que
Navidrome 0.65 y Gonic 0.23.

## Lo que Salem necesita de un servidor WebDAV

- **HTTPS con un certificado de confianza pública, o HTTP simple en tu red local.** iOS rechaza los certificados
  autofirmados. El HTTP simple solo se permite hacia una IP privada (`192.168.x.x`, `10.x.x.x`, `172.16–31.x.x`), un
  nombre `.local` o un nombre sin dominio; Salem lo rechaza en cualquier otro caso.
- **Autenticación HTTP Basic, o ninguna.** Salem pide usuario y contraseña solo cuando el servidor los pide; la
  contraseña se queda en el Llavero del iPhone, solo en ese dispositivo.
- **`PROPFIND` con `Depth: 1`**, que informe el tamaño y la fecha de modificación de cada archivo (se usa el ETag
  cuando lo hay).
- **`GET` con `Range`**, para que una carpeta que no mantienes descargada muestre las etiquetas y portadas de sus
  canciones sin descargarlas.
- **Solo lectura.** Salem nunca escribe en el servidor.

## Rápido: rclone en tu red

rclone corre en macOS, Linux y Windows. En una computadora que se quede encendida y tenga tu música, crea un archivo
de contraseñas para el usuario `salem` (`htpasswd` pide la contraseña y guarda solo su hash; viene con macOS, y con
`apache2-utils` en Debian y Ubuntu), y luego sirve la carpeta:

```sh
htpasswd -B -c htpasswd salem
rclone serve webdav /path/to/music --addr :8080 --read-only --htpasswd htpasswd
```

En Salem, la dirección es la IP de la computadora y el puerto, por ejemplo `192.168.1.20:8080`: una dirección local
sin esquema significa `http://`. Encuentra la IP con `ipconfig getifaddr en0` en un Mac o `hostname -I` en Linux, y
resérvala en tu router (reserva DHCP) para que no cambie.

Sin TLS, la contraseña y la música viajan sin cifrar: cualquiera en la misma red puede leerlas. Úsalo en una red de
confianza, con una contraseña que no uses en ningún otro lado. Fuera de casa, Salem muestra el servidor como
inaccesible y vuelve a sincronizar cuando regresas.

## Cifrado: hacdias/webdav y Caddy

### Archivos

Pon estos tres archivos en una carpeta del servidor, por ejemplo `~/webdav/`.

`compose.yml`: cambia `/path/to/music` por tu carpeta de música.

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

`config.yml`: el servidor WebDAV. `R` es permiso de solo lectura.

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

`Caddyfile`: cambia `music.example.com` por un nombre tuyo que apunte al servidor.

```
music.example.com {
	reverse_proxy webdav:6065
}
```

Luego un archivo `.env` junto a ellos, con la contraseña que usará Salem (que solo tú puedas leer: `chmod 600 .env`):

```
WEBDAV_PASSWORD=a-long-random-password
```

`openssl rand -base64 24` genera una buena. Para guardar solo un hash en el servidor, pon
`password: "{bcrypt}<hash>"` en `config.yml` (mira el README de hacdias/webdav) y quita `.env` y `environment`.

### Arrancar y verificar

```sh
docker compose up -d
curl -u salem -X PROPFIND -H "Depth: 1" https://music.example.com/
```

`curl` pide la contraseña y debería imprimir un listado XML (`207 Multi-Status`) del primer nivel de tu carpeta de
música. Sin la contraseña la respuesta es `401`; un `PUT` recibe `403`.

### Certificados y servidores solo en casa

Caddy obtiene solo un certificado de Let's Encrypt cuando `music.example.com` es accesible desde internet en los
puertos 80 y 443.

Para un servidor accesible solo en casa, el certificado igual tiene que ser de confianza pública:

- Obtenlo con un reto DNS, que no necesita puertos abiertos: Caddy compilado con el módulo de tu proveedor de DNS, o un
  proxy inverso que ya uses (Traefik, Nginx Proxy Manager) con un certificado comodín.
- Apunta el nombre a la dirección del servidor en tu red con tu DNS local (tu router, Pi-hole, AdGuard Home).

Fuera de casa, el nombre no resuelve: Salem muestra el servidor como inaccesible, vuelve a sincronizar cuando regresa
y mientras tanto no borra nada.

## Varias nubes y discos en una fuente: el union de rclone

rclone llega a Google Drive, Dropbox, OneDrive, S3 y decenas más con tus propias cuentas. Su remoto `union` junta
varios de ellos, y discos locales, en una sola carpeta que sirve por WebDAV como cualquier otra: Salem ve un solo
servidor. Tus credenciales de la nube se quedan en rclone, en tu computadora; Salem nunca las ve.

Agrega cada nube una vez con `rclone config` (abre el inicio de sesión del proveedor en un navegador) y luego
júntalas. Cada origen es un remoto y una ruta, o una carpeta local; `:ro` evita que rclone escriba ahí:

```sh
rclone config create music union upstreams "gdrive:Music:ro dropbox:Music:ro /path/to/music:ro"
rclone serve webdav music: --addr :8080 --read-only --htpasswd htpasswd
```

Las carpetas con el mismo nombre se juntan: `Jazz` en Google Drive y `Jazz` en el disco aparecen como una sola
carpeta `Jazz`. Guarda cada archivo en un solo lugar: cuando dos orígenes tienen la misma ruta, Salem ve solo uno.

Cada descarga pasa por la computadora que corre rclone: baja de la nube a medida que Salem pide. No uses
`--etag-hash`, que lee cada archivo completo para calcular su hash en cada listado.

## Subsonic: Navidrome, Gonic y otros

Si ya usas un servidor Subsonic, agrégalo como tal: Salem descarga el archivo original de cada canción a través de él
(nunca un stream recomprimido), así los saltos son exactos y los álbumes sin cortes, igual que con WebDAV.

- **HTTPS, o HTTP simple en tu red local,** como con WebDAV. La dirección incluye el puerto si el servidor usa uno:
  `192.168.1.20:4533` para Navidrome, `192.168.1.20:4747` para Gonic en su configuración habitual de Docker.
- **Un usuario y contraseña** del servidor. Salem inicia sesión con un token hecho a partir de la contraseña, nunca con
  la contraseña misma; un servidor cuyos usuarios inician sesión con LDAP no acepta tokens.
- **Descargas permitidas** para ese usuario: en Navidrome, `EnableDownloads` (activado por defecto).

Lo que ves es lo que el servidor hace de tu biblioteca:

- **Gonic y Airsonic** muestran tus carpetas tal como están.
- **Navidrome** muestra artistas y luego álbumes, según las etiquetas, no tus carpetas. Para sincronizar tus carpetas
  reales, sirve la misma carpeta de música también por WebDAV (rclone, arriba) y agrega esa.
- Gonic 0.23 no indexa archivos AIFF, ni archivos directamente en su carpeta de música (fuera de cualquier subcarpeta).

Salem nota un archivo que cambió, aunque tenga el mismo tamaño (un reetiquetado), una vez que el servidor lo volvió a
escanear: en Navidrome, con un escaneo completo para archivos editados en su lugar. Una etiqueta que el servidor no
informa pasa desapercibida: Gonic no informa ReplayGain, así que agregarlo con una herramienta como rsgain no se nota
ahí.

## En Salem

Fuentes › + › WebDAV o Subsonic: la dirección (`music.example.com`, o `192.168.1.20:8080` para rclone), y el usuario y
la contraseña si el servidor los pide (un servidor Subsonic siempre los pide). Salem los verifica listando el
servidor, y luego eliges las carpetas que se sincronizan. En un iPhone, permite *Red local* cuando iOS lo pregunte si
el servidor está en tu red.
