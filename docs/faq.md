# Frequently asked questions

## Does Salem stream?

No. Every song plays from a file on the device. Songs you don't keep downloaded are downloaded as they play, into a
cache, and always as the original file: never a transcoded stream. That's how seeks stay exact and albums gapless.

## Which formats does it play?

FLAC, ALAC, AAC, MP3, WAV and AIFF, as iOS and macOS play them natively. FLAC is stored remuxed into MP4 (the same
audio, verified bit for bit) so it seeks exactly and plays gapless. MP3 is gapless when its encoder wrote a LAME header.

## Does it upload my music anywhere?

No. Salem only downloads from the servers you add. Syncing your devices carries your playlists and plays, never
music. See the [privacy policy](/privacy).

## Does it use ReplayGain?

Yes, from your tags (rsgain, for example): album gain in order, track gain shuffled, only ever lowering the volume. Turn
it off in **Settings › Playback**.

## Why is there no volume slider?

The buttons on your iPhone and Control Center cover it. On the Mac, Salem plays bit-perfect, so the volume belongs to
your DAC, speakers or the Mac.

## Does it work offline?

Yes, with what's on the device. Keep the music you want downloaded, and turn on **Downloaded Only** in Library's
**···** menu to see only that. See [Downloaded or on demand](/guide#downloaded-or-on-demand).

## Does it edit tags or organize my files?

No. Salem plays your library as it is. Keep tagging and organizing where your music lives; Salem picks up the changes
on its next sync.

## When does CarPlay come?

The car's Now Playing already works, with shuffle and repeat. Salem's own CarPlay screens are built and wait for
Apple's CarPlay entitlement.

## Is there an Android or Windows version?

No. Salem is built with Apple's own frameworks, for iPhone, iPad and Mac.

## How much does it cost?

Nothing, today and always. Salem is free and open source, under the MIT license.

## Something doesn't work. Where do I tell you?

[Open an issue](https://github.com/adrhem/salem/issues) on GitHub, with what you did, what you expected and your
device.
