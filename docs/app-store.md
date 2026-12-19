# App Store listing

Text for App Store Connect and the release checklist, kept here so they are reviewed like code.

## Name and subtitle

- **Name (en):** Salem: FLAC Music Player ("Salem" is taken; the name weighs most in search, and the icon still says Salem)
- **Name (es):** Salem: reproductor FLAC
- **Subtitle (en):** Your music, your server
- **Subtitle (es):** Tu música, tu servidor

## Description

**English**

Salem plays the music library you keep on your own server, on iPhone, iPad and Mac. It's organized around playlists, and each one plays its own way.

- Sync from WebDAV or Subsonic (Navidrome, Gonic and others): keep folders downloaded, or play them on demand into a cache of the size you set.
- FLAC, ALAC, AAC, MP3, WAV and AIFF, gapless, with ReplayGain from your tags.
- Every folder, album and playlist has its own shuffle, repeat and what happens when you come back to it.
- A shuffle that never repeats until every track has played, and a queue that survives restarts.
- Albums, artists, folders and playlists as lists or grids of covers; search ignoring case and accents.
- Now Playing with format and quality, AirPlay, embedded lyrics and a visualizer.
- On the Mac: the player in the toolbar, a mini player, and the output following each track's sample rate.
- Your servers, playlists and plays in sync between your devices through iCloud.

No account, no analytics, no servers of ours: Salem talks only to the servers you add.

Open source under the MIT license.

**Español**

Salem reproduce la biblioteca de música que guardas en tu propio servidor, en iPhone, iPad y Mac. Está organizada en playlists, y cada una se reproduce a su manera.

- Sincroniza desde WebDAV o Subsonic (Navidrome, Gonic y otros): mantén carpetas descargadas, o reprodúcelas al momento en un caché del tamaño que elijas.
- FLAC, ALAC, AAC, MP3, WAV y AIFF, sin pausas entre canciones, con ReplayGain de tus etiquetas.
- Cada carpeta, álbum y playlist tiene su propio aleatorio, repetición y lo que pasa cuando vuelves a ella.
- Un aleatorio que no repite hasta que suenan todas las canciones, y una cola que sobrevive a los reinicios.
- Álbumes, artistas, carpetas y playlists como listas o cuadrículas de portadas; búsqueda que ignora mayúsculas y acentos.
- Reproduciendo con formato y calidad, AirPlay, letras incrustadas y un visualizador.
- En la Mac: el reproductor en la barra de herramientas, un minirreproductor y la salida que sigue la frecuencia de muestreo de cada canción.
- Tus servidores, playlists y reproducciones sincronizados entre tus dispositivos con iCloud.

Sin cuenta, sin analíticas, sin servidores nuestros: Salem solo habla con los servidores que agregas.

Código abierto con licencia MIT.

## Keywords

Without the name's words, which the store already searches (100 characters each).

- **en:** webdav,subsonic,navidrome,playlists,gapless,replaygain,offline,lossless,alac,hi-res,aiff,wav,mp3
- **es:** webdav,subsonic,navidrome,música,playlists,sin pausas,replaygain,sin conexión,alac,aiff,wav,mp3

## App information

- **Category:** Music.
- **Platforms:** iPhone, iPad and Mac, one record with the same bundle ID (universal purchase).
- **Support URL:** https://github.com/adrhem/salem/issues
- **Privacy policy URL:** https://adrhem.github.io/salem/privacy (the website, published from `docs/` with each release, plan D37)
- **Copyright:** 2026 Adrián Hernández
- **Age rating:** every questionnaire answer is No or None.
- **Content rights:** no third-party content: Salem ships no music, and plays only what the user syncs from servers they control.
- **Price:** free, in every country or region except China mainland.

## Privacy

- **Privacy label:** Data Not Collected. iCloud sync goes to the user's own iCloud account, which the developer can't read.
- **Required-reason APIs:** [Config/PrivacyInfo.xcprivacy](../Config/PrivacyInfo.xcprivacy).
- **Export compliance:** answered by `ITSAppUsesNonExemptEncryption = NO` in the Info.plist (HTTPS only, through the system).

## Screenshots

From a Release build, the status bar at 9:41, one set per language, with public-domain recordings and generated covers: the `iPhone 18 Pro` simulator (1206 × 2622), a 13-inch iPad and the Mac. In order: an album, Now Playing, a playlist's Rules, the library as a grid, Sources.

## App Review notes

Salem plays music the user syncs from their own server (WebDAV or Subsonic). It ships no music and has no account.

To try it with Navidrome's public demo server (free-licensed music):
1. Open Sources, tap + and choose Subsonic.
2. Address: `https://demo.navidrome.org`. User: `demo`. Password: `demo`. Tap Next.
3. Choose a few folders and tap Save. Salem lists them right away; tracks download as they play.
4. Open Albums (on iPhone, in Library), pick an album and play it. In Downloads, turn on a folder to keep it downloaded.

Without a network: in Finder, select the device, open the Files tab and drag a folder of music onto Salem (on the Mac: Sources › Show Salem's Folder in Finder). Salem imports it on its next launch.

CarPlay: Salem's own CarPlay screens wait for the CarPlay audio entitlement; until then it shows in the car's Now Playing only.

## Release checklist

For the maintainer. `make archive` and `make upload` sign with the Xcode account's team; Mac alphas outside the App Store come from CI (below).

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in [Config/Shared.xcconfig](../Config/Shared.xcconfig) in a pull request. The build number only ever goes up: the Mac App Store rejects one that isn't above every earlier Mac build, of any version.
2. `make check`, then try the build on an iPhone (`make device`), an iPad and the Mac (`make run-mac`).
3. First release only:
   - In the CloudKit Console, deploy the container's schema to production.
   - In App Store Connect, *Apps > + > New App*: iOS and macOS, the name above, primary language English (U.S.), the app's bundle ID, SKU `salem`. Fill *App Information*, *Pricing and Availability* and *App Privacy* from this file, and add the Spanish (Mexico) localization. `make upload` fails until the app exists.
4. `make upload`, then wait for both builds to finish processing (App Store Connect sends an email).
5. Optional: test the builds through TestFlight. Internal testers (members of the team) get them without review.
6. Check that the demo server above still answers. On each platform's version page: screenshots, description, keywords, support URL, copyright, *What's New* (from the second version on), the build, the App Review notes above and a contact. Choose a manual release.
7. *Add for Review*, then *Submit for Review*.
8. Once approved: release it and link the App Store page from the README.

### Mac alphas (GitHub)

A pushed `v*` tag runs [.github/workflows/release.yml](../.github/workflows/release.yml): `make check`, then `make dmg` with the tag's version (`v0.2.0-alpha.1` is 0.2.0), and uploads `Salem.dmg` and `Salem.dmg.sha256` to the tag's release, created as a pre-release if it doesn't exist. So either works:

```sh
gh release create v0.2.0-alpha.1 --target main --generate-notes --prerelease
git tag v0.2.0-alpha.1 && git push origin v0.2.0-alpha.1
```

It needs these repository secrets (*Settings › Secrets and variables › Actions*):

| Secret | What it holds |
|---|---|
| `TEAM_ID` | The team ID |
| `DEVELOPER_ID_CERTIFICATE_P12` | The Developer ID Application certificate and its key, exported as `.p12`, in base64 |
| `DEVELOPER_ID_CERTIFICATE_PASSWORD` | The `.p12`'s password |
| `DEVELOPER_ID_PROFILE` | The "Salem Developer ID" provisioning profile (Developer ID, the app's bundle ID, iCloud), in base64 |
| `APP_STORE_CONNECT_API_KEY_P8` | An App Store Connect API key (Developer role) for the notary, the `.p8` file's text |
| `APP_STORE_CONNECT_API_KEY_ID` | That key's ID |
| `APP_STORE_CONNECT_API_ISSUER_ID` | The issuer ID shown above the keys |

Base64 for a secret, copied to the clipboard: `base64 -i <file> | pbcopy`. Locally, `make dmg` needs the same certificate and profile installed, and the notary's credentials saved once with `xcrun notarytool store-credentials salem`.
