# iPhoneOS device kit

This standalone Capacitor shell contains Swift bridges for nearby devices, Keychain storage, NFC tags and call audio routing. The included page is a smoke test. The messenger client and its server configuration are separate.

Build on a Mac with Xcode 26, Node.js and Swift Package Manager. Run npm ci --ignore-scripts and then bash scripts/ios-device.sh from the repository root. The result is an unsigned device build for arm64.
