# Amaran Pebble Control

Control a compatible Amaran light from a Pebble watch, with a Mac menu-bar app providing the Bluetooth Mesh connection. The watch sends changes through its paired phone to a Mac you control. The Mac reaches the light over Bluetooth.

This project is for Pebble Time 2 watches using Emery, a Mac running macOS 12 or newer, an Amaran 200x S, and a working Pebble SDK 4.44 setup. Other fixtures may use different mesh credentials or commands.

## What it does

- Adjust brightness and color temperature from the watch or Mac.
- Toggle power, switch control views, and use repeatable button holds.
- Connect the watch through a private Tailscale Serve relay hosted by your Mac.
- Keep your mesh credentials in a local file on the Mac.

## 1. Build the Mac app

Install Xcode, then build the universal Mac app with:

```sh
xcodebuild -project AmaranDock/AmaranDock.xcodeproj -scheme AmaranDock -configuration Release -destination 'generic/platform=macOS' -derivedDataPath AmaranDock/build/DerivedData CODE_SIGNING_ALLOWED=NO build
open AmaranDock/build/DerivedData/Build/Products/Release/AmaranDock.app
```

The app needs Bluetooth access to connect to a compatible light or nearby mesh proxy.

Create your local light settings file from the example:

```sh
mkdir -p "$HOME/Library/Application Support/AmaranDock"
cp AmaranDock/AmaranDock/lights.example.json "$HOME/Library/Application Support/AmaranDock/lights.json"
```

Edit that local file with credentials and device details from your own light setup. The example values are placeholders. Keep real mesh credentials out of chat and public repositories.

## 2. Make the relay available to your phone

Install and sign in to Tailscale on the Mac and the phone paired with your Pebble. Keep the service private to your tailnet; do not use Tailscale Funnel or expose port 6082 to the public internet.

With Amaran Dock running, configure Tailscale Serve to forward a private URL path to the local relay:

```sh
tailscale serve --bg --set-path=/amaran 6082
```

Use the HTTPS machine name shown by Tailscale Serve for your own Mac. The relay listens on localhost port 6082. Check your tailnet access rules so only trusted devices can reach it. Read the [Tailscale Serve command guide](https://tailscale.com/docs/reference/tailscale-cli/serve).

## 3. Set and build the Pebble app

In `PebbleWatch/src/js/pebble-js-app.js`, set `BASE` to `https://YOUR-MAC.YOUR-TAILNET.ts.net/amaran`. In `PebbleWatch/appinfo.json`, replace the `example.invalid` domain with your Mac's exact HTTPS hostname. These two values must match. They are local setup values and should not be committed after being personalized.

Install Pebble SDK 4.44 and run:

```sh
cd PebbleWatch
./build.sh
```

The package appears at `PebbleWatch/build/PebbleWatch.pbw`. Pair your watch with the phone, enable **Dev Connection** in the Pebble app, then install with:

```sh
pebble install --cloudpebble PebbleWatch/build/PebbleWatch.pbw
```

## 4. Verify the path

Keep the phone connected to your tailnet. Confirm the Mac app reports a connected light, then open Amaran on the watch and check that it shows the current state. Change brightness by one step and confirm the light responds. If the relay is unreachable, check Tailscale Serve status, the paired phone's tailnet connection, and the two URL settings.

## AI-assisted setup

Give your coding agent this repository and ask it to read this guide, build the Mac and watch apps, and configure a private Tailscale Serve route. Keep your mesh keys in a local editor; do not paste them into chat or ask the agent to read the real settings file. Have the agent verify the setup using placeholders or a harmless brightness change that you approve.

The desktop app source and Pebble app source are in `AmaranDock/` and `PebbleWatch/`.
