# MultiSpeaker

Open build/MultiSpeaker.app on macOS 14.2 or later. In the desktop window select one to eight compatible stereo outputs, including the built-in MacBook speakers if desired. Start playback and allow system audio capture if prompted. The selected devices must already be available as outputs in macOS.

Adjust each speaker’s delay manually, or use Auto-calibrate at a comfortable volume with the Mac at the listening position. Calibration requires at least two outputs and microphone permission. Diagnostics shows the live input peak and changes in Core Audio’s reported latency. Click **It slipped** to mark when you hear a timing change. Reported latency may differ from the time sound actually comes out.

Run ./build.sh with Apple’s command line tools to build a locally signed app for this Mac.

## Host and Receive modes

Choose **Host** in the Mac app to play through local speakers or share audio. Choose **Receive** to join another Mac. Switching modes ends the current playback session. Both views follow the system appearance.

On the host Mac, start local playback in MultiSpeaker, then choose **Share over Wi-Fi**. On another device on the same trusted network, open MultiSpeaker Receiver and enter the 32-character pairing key. **Stop Wi-Fi sharing** ends the session and removes the extra local buffering. The receiver uses the host’s master volume. Calibration is unavailable while sharing. In Receive mode, expand **Diagnostics** to see buffer depth, underruns, and resyncs.

- On another Mac, run `./build.sh`, open `build/MultiSpeaker.app`, and choose **Receive**. The standalone receiver build script is also available.
- On an iPhone, open `Receiver/MultiSpeakerReceiver.xcodeproj` in Xcode, select your signing team, choose your connected iPhone, and Run. Allow local network access if prompted.

The preview schedules playback 200 ms ahead. The actual alignment depends on output latency, device clocks, and Wi-Fi conditions. Test foreground playback on a trusted local network. Each session uses a fresh 128-bit pairing key. Discovery advertises only a hash, and audio and timing packets are authenticated and encrypted with directional keys. Both devices need this version. Share the pairing key only with people you want to join.

Mac-to-Mac Wi-Fi playback was confirmed with a second MacBook. iPhone playback was confirmed on a physical device. A longer session exposed intermittent buffering or lag.

### Host from iPhone

In MultiSpeaker on iPhone, choose **Host** and pick a mono or stereo audio file from Files. Tap **Share over Wi-Fi** to show a join code, enter that code in **Receive** on the other device, then tap **Play and share** on the iPhone. The iPhone plays the file locally while sending timestamped audio to receivers. **End session** stops playback and disconnects receivers.

The iPhone app enables background audio for active Host and Receive playback when you switch apps or lock the screen. Force-quitting ends the session. On iOS 27 or later, choose **Host → Share audio from other apps**, approve the system sharing picker, connect receivers using the join code, then switch to your music app. Only audio that iOS makes available is forwarded. Protected tracks may be silent. The original app controls playback on the phone, so remote speakers may lag the phone by the receiver buffering delay.
