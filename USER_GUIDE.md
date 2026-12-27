# User guide

## Shared clips and replays

While recording, tap the star and choose how far back to save. Undo removes your latest mark while it is still private. The video stays intact. In Gallery, switch between Recordings and Clips. Overlapping marks appear together, even when two people saved different lengths. A session can continue past midnight when the next recording starts within ten minutes.

Choose a clip to add minutes before or after it. Save the extra footage alone or prepare the longer clip. Refresh before exporting to include any new viewpoints. Previously exported files stay as they were.

Use Import stream for a replay you own. Paste a finished Twitch or YouTube replay link and enter the player’s name. Check the suggested local start time. If the platform supplies only a publication time, this can be later than the broadcast. You can correct it before importing. Choose a saved MP4 if the site requires sign-in or cannot supply a supported format. Check the timing against shared sounds. Studio searches up to one minute either side of the suggested start using recordings and earlier imports already on this device. Gallery shows Audio synced when the sounds agree. With Estimated time, clip exports include up to 15 extra seconds at both ends on all tracks. The original highlight stays unchanged.

Prepare for CapCut creates matching timelines. Put the videos at the same starting point in your editor. A black section means that player had no footage there. An available Voices.m4a goes on a separate audio track once. Use Share Discord voices only when everyone agrees to share the audio with the entire destination. The voice mix requires a separate action for each recording.

After exporting on Windows, choose Send to another device. Connect both devices to the same Wi-Fi. Open LocalSend on the iPad and allow local network access. Select the iPad in Studio, check the files and accept on the iPad. If the iPad is missing, reopen LocalSend while Studio is looking for it.

Studio remembers completed files for that device. If a transfer stops, retry the missing files. An interrupted file may start again. If Studio lost the final confirmation, check the iPad before resending that file.

Under Settings → Storage, select an age or size target for downloads. On Windows, Download recent recordings queues the newest whole recordings that fit. Run it again for newer recordings. Automatic cleanup requires a fresh, complete Telegram scan. Originals and pending uploads can take storage over your target. Clearing downloads leaves originals, exports and Telegram’s internal cache alone.

This guide describes source version **0.3.1+4**, whose shared-code regression passed. Native compilation, genuine accounts, hardware, packages and external editors remain unverified. A feature connected in source is not proof that its target-device workflow has passed. Current release gates are in [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md).

## First launch

The short setup flow prepares the platform engine, explains/request permissions and helps select equipment. You can keep recordings local and skip sharing. Windows provisions an isolated pinned OBS; a separate explained UAC step configures firewall isolation. iPad uses the connected external capture card and an explicitly selected USB/HDMI audio route. External video does not guarantee compatible audio.

Choose only the equipment you intend to record. Internal cameras appear only after enabling **Development camera source** in Advanced settings. A missing remembered source or microphone must not be replaced silently. Test a short recording before relying on a particular device/format; no capture card or 1080p60 configuration is certified yet.

## Studio

Check the active workspace, source, quality, audio activity and sharing destination before pressing **Record**. On Windows, capture-card setup queries the selected driver's actual resolution/frame-interval/pixel-format combinations and its separate or associated audio route; passthrough marketing specifications are not used as capture settings. Standard, High and Best available choices depend on actual engine capabilities. Windows offers separate gameplay, microphone and voice-chat/application audio, with optional noise suppression and speech ducking. Configure conversation sources explicitly and let participants know that their audio is recorded/shared. iPad captures the selected HDMI audio route and does not claim to capture another app's Discord or FaceTime audio.

Windows remembers a user-selected recording folder and retains previously authorised locations for recovery. Advanced segment choices are one, two or five minutes, with five minutes as the default; file-size rotation remains independent. These are continuous output rotations, not stop/restart recording.

The remaining-recording estimate includes retained originals and prepared media on both platforms, plus an enabled sharing copy on the same Windows drive. It leaves a 3 GB working reserve for safe finalisation. Other applications and file-provider storage can change available capacity, so respond to low-storage messages.

**Stop recording** finalises pending media. A recording stays one logical item despite physical parts. Only completed validated parts enter sharing; the active file is never uploaded. Recording and streaming have independent state: a stream failure must not stop healthy local capture. Read interruption/finalisation messages before closing the app.

On Windows, the ordinary close button checks actual recording/streaming state. **Keep open** returns to the app. **Stop, save and close** finishes active recording and stops streaming before closing; if the engine cannot confirm a safe stop, the app stays open. **Continue in background** explicitly leaves the independent recording engine running: reopen the app to stop it. Automatic sharing pauses while the app is closed, pending jobs stay queued and editing preparation must be started again. An idle close shuts down only the owned idle engine. This protection concerns a normal window close; it cannot prevent a forced operating-system shutdown. The Windows close behavior still requires native-device qualification.

## Using a controller

Connect an extended gamepad to the iPad or an XInput controller to Windows. Open Studio and finish setup using touch or a mouse. A controller paired only to a console cannot send commands over the capture card.

- Use the left and right shoulder buttons to change tabs.
- Move the left stick or D-pad to highlight a control. Release it before moving again.
- Press A to activate the highlighted control, including **Go live** after you configure a destination. Use B to dismiss a dialog or go back.
- After switching apps, move the highlight before pressing A again.

Bring Studio to the front before navigating. Studio ignores controller input while the game has focus. If your game also listens in the background, pause it before navigating. Use touch or a mouse for text entry, system prompts and file pickers.

## Workspaces and sharing

Create/switch workspaces from Settings and the workspace selector. Set your display name and workspace appearance. The first workspace uses the actual device timezone when available; the timezone picker changes date grouping without breaking recordings across midnight.

Choose a local/network folder on Windows, a Files folder on iPad, or an explicitly selected private Telegram destination. Two participants may use independent local workspace IDs with access to the same destination. Enable **Automatically share completed footage** explicitly; choosing a destination leaves automatic sharing off. Existing recording/transfer associations prevent rebinding old footage to an unexpected destination—create another workspace for a new destination.

For optional Telegram sharing, open **Settings → Connected accounts**, choose **Connect Telegram**, and follow the phone/code/two-step or other verification actually requested by Telegram. Then choose an existing private destination where your account can post. The application does not create extra accounts or invite people automatically. Normal videos and files remain accessible in official Telegram clients. Channel history and actual Sponsored/Recommended content may be displayed when you explicitly view that destination; an empty service response displays nothing. Disconnecting preserves local footage and already delivered files. If a build says Telegram is not configured, its distributor must supply the registered application/native component; ordinary users do not need to understand an API ID.

Transfers show actual byte progress, speed, estimates and retry/wait state. Pause, resume, retry and cancel operate on persistent jobs. Verification can continue after copying reaches 100%. A failed import is isolated; saved bytes remain available for recovery while other jobs proceed. Foreground iPad sharing may suspend when the app is closed: keep the app open to finish sharing. Pending jobs recover when reopened; no unsupported background workaround is used.

Use **Delete local copy** in recording details only when you deliberately want to remove local media. The confirmation explains that it may be the only copy. Active/finalising recordings, exports and unfinished transfers block deletion; shared provider files are not deleted. Local originals are retained until that explicit action. Shared folders and third-party services are not guaranteed permanent backups. Local-copy deletion and shared-content deletion are separate actions. No account is required for local recording.

## Library and editing

The library combines local and indexed shared recordings, groups by workspace date, supports creator/search filters and shows availability. Refresh shared history when needed. Completion manifests distinguish finished recordings from prefixes still being shared and identify missing parts. Playback traverses saved parts as one recording; thumbnails come from actual media frames.

Select recordings or a day and choose **Prepare for editing**. The application reuses validated local files, downloads missing parts, validates/reconstructs media, extracts actual available audio tracks and writes an organised export plus manifest. Windows remembers the export parent; iPad uses its native export and Files/share-sheet paths. Progress reports actual processing phases and completed recordings; cancellation leaves originals intact. Unrelated recordings from the same day are prepared as separate sessions within the date export rather than concatenated into one timeline.

Automatic alignment starts with capture timing/clock metadata and can use common audio when recordings contain it. Independent gameplay may have none. Uncertain results require manual adjustment; negative seconds move a recording earlier. Later starts may need real black frames/silence. Reliable common-audio windows can also support a small measured clock correction, which retimes/re-encodes video and resamples audio. Its evidence and processing are recorded in the export manifest, and correction can be disabled. Originals stay intact. Clock estimates, two matched windows and synthetic fixture results do not establish frame-perfect or nonlinear drift correction.

Interrupted editing requests retain private checkpoints and the original selection/destination. Resuming can reuse completed validated recording outputs while unfinished encoding restarts. Changed originals/settings or an unrelated destination are refused rather than silently reused. Dismissing a request does not delete source footage.

Actual CapCut and Premiere compatibility is not verified. Native iPad export has not compiled/run on this host. Inspect development exports and preserve originals until target/editor acceptance passes.

Use **Share file** for finished media or a project file available through the operating system. Files within the provider limit retain their original bytes. Oversized supported videos can be prepared as ordinary playable parts; iPad's native path supports self-contained H.264/AAC MP4 and rejects a GOP or unsupported track layout that cannot fit safely. Project/archive files are never arbitrarily fragmented. The application cannot automatically access another application's private project sandbox. Native iPad preparation still needs Apple-platform qualification.

If finished-video preparation/sharing is interrupted, **Finish sharing** returns to its saved plan. Validated completed parts can be reused; a changed original or destination is refused rather than substituted. Originals remain untouched even when the transfer queue was full before sharing began.

## Streaming and settings

On Record, select **Set up streaming**. Choose YouTube or Twitch, paste your private stream key and select **Save**. For another provider choose Custom RTMP and enter its server URL too. Saving keeps you offline. Select **Go live** to start, and **Stop streaming** to finish. Recording is separate. To change destinations later, open Settings → Streaming destination.

On iPad, the live picture fits within 1280 × 720. Local recording keeps your chosen quality. Background sharing normally waits while you stream. Let pending transfers finish afterwards.

In builds configured for platform sign-in, connect YouTube or Twitch under **Connected accounts** using the platform's official browser sign-in. Optional chat, subscriber and stream-key permissions are explicit. Select an existing broadcast where applicable; the app can update permitted titles and read actual chat/counters through official APIs. Hidden/unavailable counts stay unavailable. Account eligibility, waiting periods, provider quotas and consent restrictions still apply; the app does not create/start a platform broadcast behind your back. Missing registrations are a distributor setup issue, not a request for your password or an OAuth client secret.

You can also configure a YouTube, Twitch or custom RTMP/RTMPS destination under **Streaming destination**. Keys use native secure storage. **Go live** and **Stop streaming** remain separate from recording. Custom RTMP hides unsupported account/title controls. Genuine account, callback and simultaneous recording/streaming behavior has not been verified in this environment.

Advanced settings contain audio processing, extra sources, overlays, diagnostics, engine versions and safe idle-engine closure. The overlay page manages ordered text, image, video, browser, live-chat and subscriber layers with position, visibility and size controls. Stream-only composition preserves clean gameplay by default; Windows includes a layer in recording only when explicitly selected. Its independent native stream route must verify its binding before streaming. iPad supports up to eight layers, including one silent video and one browser, through a bounded separate compositor. Browser layers load the HTTPS address you choose and can contact that website; service chat is rendered as text. Physical clean-output, browser, GPU and network behavior remains unverified. Sharing bandwidth controls and stream priority reduce competing transfers.

On Windows, Settings → Storage shows the Studio app folder and indexed recordings. These can include the same files, so do not add the two totals together. When space gets tight, a stream import can clear temporary Telegram media and verified downloads. Studio asks before removing original OBS files. Select **Keep videos for editing** to keep the playable copies. Exports stay untouched.

For Telegram, Automatic paces new uploads at up to 4 Mbps. Choose Gaming for 2 Mbps when someone else is playing. Cached retries may run faster. If iPad storage fills up, free space under Settings → Storage in Studio. If Studio cannot open, use iPad Settings → General → iPad Storage to remove an unrelated offline download. Keep Studio installed until all uploads have finished and been checked.

Clock checks are optional and explicit. A network estimate is used only after opt-in and while fresh. Redacted diagnostic exports preserve technical evidence without including passwords, stream keys or account sessions. About links and appearance follow the central branding configuration.

## Installation, updates and recovery

Consumer packages have not been produced here. Maintainer recipes for per-user Windows installation, verified offline updates/compatible rollback, an unsigned IPA for legitimate SideStore personal signing, and a signed Xcode archive are in [DISTRIBUTION.md](docs/DISTRIBUTION.md). End users should not need developer tools once a qualified package is produced.

Maintenance closes only an idle managed OBS after checking real recording/streaming state, then refuses to proceed if relevant processes remain. It never force-stops active footage. App data and originals are outside installation payloads and are not automatically removed during uninstall/update. Incompatible database rollback fails rather than discarding data.

If SQLite confirms a damaged library or transfer index, startup preserves the damaged files and rebuilds safe metadata from saved recording manifests where possible. Review workspace and sharing settings afterward: automatic sharing is not silently restored. A rebuilt transfer queue may require you to select other imported files or downloads again. Permission problems, a busy index or a newer unsupported database version show an error instead of replacing your data.

SideStore requires your own legitimate signing account and periodic renewal; free personal signing normally expires after seven days. Refresh may fail. Preserve important footage independently before removing/reinstalling an app or changing its identity. Completed media and persistent transfer/recovery metadata should survive normal interruptions; the physical failure checklist still has to verify that behavior on target hardware.

When a folder transfer is completed, its copy has been accepted by the selected workspace folder. Files or another cloud app may still be synchronising that folder. Check that app’s status before assuming another person can retrieve it; the application cannot independently confirm every cloud provider’s remote delivery.
