# Studio Voice personal bot trial

Run a dedicated bot on the same Mac as the iPad simulator. It connects to one private Discord server and needs no cloud hosting. The helper does not run on a physical iPad or Windows yet. The simulator talks to the helper over loopback.

## First setup

1. Run the Mac launcher. For a source checkout, install Node 24.17.0, run `npm ci --ignore-scripts` here and then `npm start`. Build Studio for the iPad simulator with `--dart-define=STUDIO_VOICE_TRIAL=true`.
2. If you already have a bot, skip this step. Otherwise choose **Create my bot** inside Studio. In Discord’s Developer Portal create a dedicated application and review Discord’s terms. Open Bot, choose Reset Token for this new bot and copy the token. Leave privileged intents off.
3. Enter the token only in the launcher’s hidden terminal input. It stays in memory until the helper quits. Never ship it in the app or send it to anyone. Approve the invite for one private server you manage. The bot needs View Channels, Connect and Send Messages.
4. Join a voice channel from your phone. Type `/studio-pair` in that Discord server. Enter your private two-minute code in Studio. This does not start recording. The helper saves the device credential’s digest and Discord identifiers in the current Mac account’s Application Support folder. Studio uses its platform credential store. Use **Unpair this device** to disconnect.
5. Server managers can pair directly. To let someone else pair, a manager joins the designated voice channel and uses `/studio-access` with the member and Allow set to true. Set it to false to remove their grants and pairings for that channel. Managing the Discord server still grants access. A person must be in the paired voice channel with permission to view and connect to it.

## Recording

Make sure everyone agrees before recording. Choose **Record voices**. Studio posts a visible recording notice in the channel chat and joins muted. Anyone in the channel can use `/studio-stop`. A newcomer, lost access, an unknown participant or a disconnection ends capture. Closing one of two active Studio sessions leaves the other connected. Lost clients expire after 20 seconds.

The trial is limited to four people and ten minutes. Allow at least 300 MB free for the voice files alone. Check separate speaker WAVs and Voices.wav under ~/Movies/Studio Voice. All audio stays on the host Mac and is accessible to its local account. Only use a trusted host. No Telegram or remote file access is included. Timing uses packet arrival and can drift. The mix uses approximate level matching. An interrupted write can leave partial WAVs.

Run `npm test` with FFmpeg installed to exercise synthetic Opus audio, simulated Discord membership and local HTTP pairing. A real voice-channel test is still needed.

Run `node test-support/stress.mjs` for the accelerated ten-minute four-speaker test. It checks a two-second silence and decodes every output. The simulator probe in apps/studio/test/voice_simulator_probe.dart uses an isolated test helper on a high loopback port and a separate test keychain entry.
