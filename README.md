# MultiSpeaker

Open build/MultiSpeaker.app on macOS 14.2 or later. In the desktop window select one to eight compatible stereo outputs, including the built-in MacBook speakers if desired. Start playback and allow system audio capture if prompted. The selected devices must already be available as outputs in macOS.

Adjust each speaker’s delay manually, or use Auto-calibrate at a comfortable volume with the Mac at the listening position. Calibration requires at least two outputs and microphone permission. Diagnostics shows the live input peak and changes in Core Audio’s reported latency. Click **It slipped** to mark when you hear a timing change. Reported latency may differ from the time sound actually comes out.

Run ./build.sh with Apple’s command line tools to build a locally signed app for this Mac.

## Wi-Fi receiver preview

On the host Mac, start local playback in MultiSpeaker, then choose **Share over Wi-Fi**. On another device on the same trusted network, open MultiSpeaker Receiver and enter the eight-digit code. **Stop Wi-Fi sharing** ends the session and removes the extra local buffering. The receiver uses the host’s master volume. Calibration is unavailable while sharing.

- On another Mac, run `Receiver/build-mac.sh` and open `build/MultiSpeakerReceiver.app`.
- On an iPhone, open `Receiver/MultiSpeakerReceiver.xcodeproj` in Xcode, select your signing team, choose your connected iPhone, and Run. Allow local network access if prompted.

The preview schedules playback 200 ms ahead. The actual alignment depends on output latency, device clocks, and Wi-Fi conditions. Test foreground playback on a trusted local network. The session code is a pairing convenience; this preview has not been hardened for untrusted networks.

Mac-to-Mac Wi-Fi playback was confirmed with a second MacBook. iPhone playback was confirmed on a physical device. During a longer session, the receiver started buffering or fell behind.
