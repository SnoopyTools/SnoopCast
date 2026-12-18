# SnoopCast

Send videos and music from your iPhone to a DLNA smart TV (Bush, Samsung, LG, Sony, Panasonic, Hisense…) on the same Wi-Fi, like **Cast to device** on Windows. The TV plays the file itself at full quality, with no laggy screen mirroring, and the phone is the remote.

- **Finds your TV** automatically, or add it by IP address. It's remembered for next time.
- **Cast from** Files, Photos, a web video link (.mp4, .mkv, .m3u8…), or share/open a file in SnoopCast from any app (SnoopBrowser downloads, SnoopInfo conversions).
- **5.1 → stereo on the fly**: Sound can be *Auto* (mixes 5.1/7.1, DTS, TrueHD and other sound TVs struggle with down to stereo), *Original* or *Stereo (2.0)*. The video is passed through untouched; only the sound is converted, live, while it plays. Dialogue from the centre channel stays clear. You can also pick which audio track to send.
- **Remote**: play/pause, seek bar, back 10 s / forward 30 s, TV volume, stop. Keeps going in the background and with the phone locked.
- Web streams (.m3u8) are turned into a stream the TV understands as they play.
- **Mirror iPhone Screen**: tap it, then *Start Broadcast*, and the TV shows your screen and app sound while you use any app (1080p, hardware H.264 + AAC). DLNA TVs buffer, so the TV runs 2–5 seconds behind: good for photos, videos and browsing, not games. Locking the phone pauses it; DRM apps (Netflix etc.) show black. Stop from SnoopCast or the red status bar. Needs SnoopCast installed directly (signed), not inside LiveContainer, as iOS runs mirroring as an app extension.

When the sound is sent as it is, the TV reads the file directly and can seek by itself. When mixing to stereo, SnoopCast makes the stream live, so seeking from the app restarts it at the new point.

## How it works

- `Sources/Cast/SSDP.swift`: UPnP discovery (multicast plus a direct search of the local subnet, since iOS restricts multicast).
- `Sources/Cast/Renderer.swift`: device description and AVTransport / RenderingControl SOAP commands.
- `Sources/Cast/MediaServer.swift`: a small HTTP server on the phone: files with byte ranges, web videos passed through, live streams.
- `Mirror/`: the ReplayKit broadcast extension: rotate/letterbox to 1080p, VideoToolbox H.264, app audio to AAC (silence filled), a small MPEG-TS muxer and live HTTP server.
- `Sources/Stream/SnoopStream.c`: FFmpeg: probes files and makes the live MPEG-TS stream (video copied, audio copied or mixed to stereo AAC).

## Build

GitHub Actions builds an LGPL FFmpeg for iOS (cached), generates the project with XcodeGen, builds an unsigned IPA and publishes it to **Releases**. Install with LiveContainer, Sideloadly or AltStore. The icon is drawn by `Support/make_icon.py`.

FFmpeg is LGPL 2.1 (no GPL parts); source at https://github.com/FFmpeg/FFmpeg.

## TV not found?

iOS doesn't let sideloaded apps send the network-wide "who's there?" search that Windows uses, so SnoopCast also checks every address on your Wi-Fi at the ports DLNA TVs use (Bush/Vestel TVs: port 2870, `/dmr.xml`). The TV must be switched on, not in standby. If it still isn't found, enter its IP address under **Your TV › Add by address**. SnoopCast then checks the TV's ports to find its DLNA player.

If that still fails, get the TV's exact DLNA address from a Windows PC that can cast to it. Paste this into **PowerShell**:

```powershell
$u=New-Object Net.Sockets.UdpClient(0);$u.Client.ReceiveTimeout=3000;$m=[Text.Encoding]::ASCII.GetBytes("M-SEARCH * HTTP/1.1`r`nHOST: 239.255.255.250:1900`r`nMAN: `"ssdp:discover`"`r`nMX: 2`r`nST: urn:schemas-upnp-org:device:MediaRenderer:1`r`n`r`n");[void]$u.Send($m,$m.Length,"239.255.255.250",1900);$e=New-Object Net.IPEndPoint([Net.IPAddress]::Any,0);try{while($true){[Text.Encoding]::ASCII.GetString($u.Receive([ref]$e))|Select-String "LOCATION"}}catch{}
```

It prints a line like `LOCATION: http://192.168.0.249:12345/dmr.xml`. Type that full address (starting `http://`) into **Add by address**.
