# Live Surface development viewer

Use a separate worktree. The LIVE_SURFACE manifest switch generates only the prototype in OpenCode.xcodeproj. Its bundle, data and signing are independent of OpenCode; run scripts/ensure-project.sh without the flag to restore the normal project. No changes to TestFlight or session storage.

```sh
cd ios
LIVE_SURFACE=1 scripts/ensure-project.sh
xcodebuild -project OpenCode.xcodeproj -scheme LiveSurface -configuration Debug \
  -destination "id=$DEVICE" -derivedDataPath /tmp/live-surface DEVELOPMENT_TEAM="$TEAM" build
xcrun devicectl device install app --device "$DEVICE" /tmp/live-surface/Build/Products/Debug-iphoneos/LiveSurface.app
```

Start the OpenCode server surface script with SURFACE_LAN set to the Mac’s private IPv4 address. With the phone unlocked and paired, set PAIRING to the printed surface.json path. This file contains the temporary server password and certificate pin; never share or commit it.

```sh
xcrun devicectl device copy to --device "$DEVICE" --domain-type appDataContainer \
  --domain-identifier ai.opencode.prototype.livesurface --source "$PAIRING" --destination Documents/surface.json
swiftc -parse-as-library LiveSurface/Transport.swift LiveSurfaceChecks.swift -o /tmp/check-surface
/tmp/check-surface "$PAIRING"
```

Allow Local Network access. Pick a surface. Pinch to zoom, take control to tap or drag, select Scroll for wheel input or Pan for local navigation. Use the keyboard and resize buttons on a supporting surface. Hand Back explicitly resumes the simulated agent. Leaving the app disconnects, and never resumes control. Only use sample text. The Mac check exercises URLSession pin rejection, authenticated discovery, decoding, control and handback on both fixtures. It does not test physical touch input. After testing, stop the server and remove the prototype app.
