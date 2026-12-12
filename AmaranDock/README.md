# Amaran Dock source

Open `AmaranDock.xcodeproj` in Xcode and build the `AmaranDock` scheme for macOS. Keep your light mesh settings in `~/Library/Application Support/AmaranDock/lights.json`; start from `AmaranDock/lights.example.json` and fill in values for your own equipment.

The app's watch relay listens on localhost port 6082. Share it only through a private Tailscale Serve route with access limited by your tailnet rules. See the repository README for watch pairing and relay setup.
