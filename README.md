# SnoopCast

Send videos and music from your iPhone to a DLNA smart TV (Bush, Samsung, LG, Sony, Panasonic, Hisense…) on the same Wi-Fi, like **Cast to device** on Windows. The TV plays the file itself at full quality, with no laggy screen mirroring, and the phone is the remote.

- **Finds your TV** automatically, or add it by IP address. It's remembered for next time.
- **Cast from** Files, Photos, a web video link (.mp4, .mkv, .m3u8…), or share/open a file in SnoopCast from any app (SnoopBrowser downloads, SnoopInfo conversions).
- **5.1 → stereo on the fly**: Sound can be *Auto* (mixes 5.1/7.1, DTS, TrueHD and other sound TVs struggle with down to stereo), *Original* or *Stereo (2.0)*. The video is passed through untouched; only the sound is converted, live, while it plays. Dialogue from the centre channel stays clear. You can also pick which audio track to send.
- **Remote**: play/pause, seek bar, back 10 s / forward 30 s, TV volume, stop. Keeps going in the background and with the phone locked.
- Web streams (.m3u8) are turned into a stream the TV understands as they play.

When the sound is sent as it is, the TV reads the file directly and can seek by itself. When mixing to stereo, SnoopCast makes the stream live, so seeking from the app restarts it at the new point.

## How it works

- `Sources/Cast/SSDP.swift`: UPnP discovery (multicast plus a direct search of the local subnet, since iOS restricts multicast).
- `Sources/Cast/Renderer.swift`: device description and AVTransport / RenderingControl SOAP commands.
- `Sources/Cast/MediaServer.swift`: a small HTTP server on the phone: files with byte ranges, web videos passed through, live streams.
- `Sources/Stream/SnoopStream.c`: FFmpeg: probes files and makes the live MPEG-TS stream (video copied, audio copied or mixed to stereo AAC).

## Build

GitHub Actions builds an LGPL FFmpeg for iOS (cached), generates the project with XcodeGen, builds an unsigned IPA and publishes it to **Releases**. Install with LiveContainer, Sideloadly or AltStore. The icon is drawn by `Support/make_icon.py`.

FFmpeg is LGPL 2.1 (no GPL parts); source at https://github.com/FFmpeg/FFmpeg.
