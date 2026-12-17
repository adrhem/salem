# Primeros pasos

## Instalar

- **iPhone y iPad:** [en el App Store](https://apps.apple.com/app/id6847888261). Salem necesita iOS 27.
- **Mac:** pronto en el App Store. Salem necesita macOS 27 en un Mac con Apple silicon.
- **Alfas para Mac, ya:** descarga `Salem.dmg` y `Salem.dmg.sha256` de
  [Releases](https://github.com/adrhem/salem/releases). Para verificar la descarga, corre
  `shasum -a 256 -c Salem.dmg.sha256` en la carpeta que tiene los dos: imprime `Salem.dmg: OK`. Abre la imagen de disco
  y arrastra Salem a Aplicaciones. Está notarizada por Apple, así que abre como cualquier otra app. No se actualiza
  sola: las alfas nuevas aparecen en Releases.

## Agrega tu música

**Desde un servidor.** En **Fuentes**, toca **+** y elige WebDAV o Subsonic: la dirección del servidor, y su usuario y
contraseña si los pide. Luego elige las carpetas que se sincronizan. ¿Todavía no tienes servidor?
[Prepara uno](/es/servers) en unos minutos.

**A mano.** Salem también reproduce lo que copies a su propia carpeta: *Archivos › En mi iPhone › Salem* en el iPhone,
la pestaña *Archivos* del iPhone en el Finder, o [arrastrándolo a la ventana del Mac](/es/mac#importar-musica).
Aparece como **En este iPhone** (o iPad, o Mac).

**Un archivo.** Abrir un solo archivo en Salem (Archivos, Finder, Abrir con) solo lo reproduce, sin agregarlo a tu
biblioteca. Compartir un archivo con Salem (la hoja de compartir, AirDrop) sí lo agrega, en una carpeta llamada
*Received*.

## Descargadas o al momento

Las carpetas de tu servidor aparecen en la biblioteca de inmediato, con sus etiquetas y portadas, sin descargar la
música.

- **Al momento:** una canción se descarga al sonar, y unas cuantas después de ella, en una caché. Elige su tamaño en
  **Descargas › Tamaño de la caché**. Cuando se llena, salen primero las canciones nunca escuchadas y luego las que
  escuchaste hace más tiempo.
- **Mantener descargadas:** para una carpeta, un álbum o una playlist que quieras en el dispositivo, desde su menú
  **···** o en **Descargas**. Un número sobre Descargas cuenta los archivos que faltan.
- **Descargar solo con Wi-Fi,** en **Ajustes › Sincronización**, espera al Wi-Fi. El Compartir Internet de un iPhone
  cuenta como datos celulares.

Sin conexión, las canciones que no están en el dispositivo se ven atenuadas y se saltan. Para ver solo lo que está
aquí, activa **Solo descargadas** en el menú **···** de Biblioteca (en el Mac, en el menú Visualización): los álbumes, las
carpetas, la búsqueda y lo que suena dejan fuera todo lo demás. Las canciones en caché cuentan, porque también suenan
sin conexión.

## Hazlo tuyo

**Ajustes › Apariencia** tiene el color de acento y el ícono de la app: elige un gato y, por separado, su fondo. En
iPhone y iPad, iOS confirma el ícono nuevo; en el Mac aparece en el Dock mientras Salem está abierta.
