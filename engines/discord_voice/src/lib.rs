mod audio;
#[cfg(feature = "probe")]
#[path = "../tests/probe.rs"]
mod probe;

use async_trait::async_trait;
use audio::Audio;
use serde_json::Value;
use songbird::{
    driver::{Channels, DecodeConfig, DecodeMode, SampleRate},
    Config, ConnectionInfo, CoreEvent, Driver, Event, EventContext, EventHandler,
};
use std::{
    collections::{HashMap, HashSet},
    ffi::{c_char, CStr},
    num::NonZeroU64,
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};
use tokio::runtime::{Builder, Runtime};

struct Receiver {
    origin: Instant,
    lead_us: u64,
    ids: HashMap<u32, u64>,
    members: HashSet<u64>,
    audio: Option<Audio>,
    state: i32,
}
#[derive(Clone)]
struct Sink(Arc<Mutex<Receiver>>);

#[async_trait]
impl EventHandler for Sink {
    async fn act(&self, event: &EventContext<'_>) -> Option<Event> {
        let mut rx = self.0.lock().ok()?;
        if rx.state <= 0 || rx.audio.is_none() {
            return None;
        }
        match event {
            EventContext::SpeakingStateUpdate(s) => {
                if let Some(user) = s.user_id {
                    if rx.members.contains(&user.0) {
                        rx.ids.insert(s.ssrc, user.0);
                    } else {
                        rx.state = -2;
                    }
                }
            }
            EventContext::VoiceTick(tick) => {
                let mut data = HashMap::new();
                for (ssrc, voice) in &tick.speaking {
                    if let (Some(id), Some(pcm)) =
                        (rx.ids.get(ssrc), voice.decoded_voice.as_deref())
                    {
                        data.insert(*id, pcm);
                    }
                }
                if !data.is_empty() {
                    rx.state = 3;
                }
                let us = rx
                    .lead_us
                    .saturating_add(rx.origin.elapsed().as_micros() as u64)
                    .saturating_sub(20_000);
                if rx.audio.as_mut()?.tick_at(&data, us).is_err() {
                    rx.state = -3;
                }
            }
            EventContext::DriverDisconnect(_) => rx.state = -1,
            _ => {}
        }
        None
    }
}

struct Active {
    driver: Driver,
    sink: Sink,
}
static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);
static RT: OnceLock<Runtime> = OnceLock::new();

// Regional edge servers can carry a routing ID after the host/port.
fn voice_endpoint(raw: &str) -> Option<String> {
    let raw = raw
        .strip_prefix("wss://")
        .unwrap_or(raw)
        .trim_end_matches('/');
    let (authority, path) = raw.split_once('/').unwrap_or((raw, ""));
    // Discord can allocate a different TLS edge port per voice session.
    // Preserve the allocated port and routing path when connecting.
    let host = match authority.split_once(':') {
        Some((host, "443" | "2053" | "2083" | "2087" | "2096" | "8443")) => host,
        Some(_) => return None,
        None => authority,
    };
    if !host.ends_with(".discord.media")
        || host.split('.').any(|label| {
            label.is_empty()
                || !label
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'-')
        })
    {
        return None;
    }
    if path.is_empty() {
        return Some(authority.to_owned());
    }
    if path.len() > 256
        || !path.split('/').all(|segment| {
            !segment.is_empty()
                && segment
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
        })
    {
        return None;
    }
    Some(format!("{authority}/{path}"))
}

fn start(args: Value) -> Option<i32> {
    let origin = Instant::now();
    let lead_us = args["leadUs"].as_u64().unwrap_or(0);
    let string = |key: &str| args.get(key)?.as_str().map(String::from);
    let id = |key: &str| string(key)?.parse::<NonZeroU64>().ok();
    let raw_endpoint = string("endpoint")?;
    let Some(endpoint) = voice_endpoint(&raw_endpoint) else {
        return Some(-4);
    };
    let info = ConnectionInfo {
        user_id: id("bot")?.into(),
        channel_id: id("channel")?.into(),
        guild_id: id("guild")?.into(),
        session_id: string("session")?,
        endpoint,
        token: string("token")?,
    };
    let members: HashSet<u64> = args["members"]
        .as_array()?
        .iter()
        .map(|v| v.as_str()?.parse().ok())
        .collect::<Option<_>>()?;
    if members.is_empty() || members.len() > 4 {
        return None;
    }
    let mut active = ACTIVE.lock().ok()?;
    if active.is_some() {
        return None;
    }
    let folder = PathBuf::from(string("folder")?);
    if !folder.is_dir() || folder.read_dir().ok()?.next().is_some() {
        return None;
    }
    let rt = RT.get_or_init(|| {
        Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("voice runtime")
    });
    let _guard = rt.enter();
    let sink = Sink(Arc::new(Mutex::new(Receiver {
        origin,
        lead_us,
        ids: HashMap::new(),
        members,
        audio: Some(Audio::new(folder)),
        state: 1,
    })));
    let mode = DecodeMode::Decode(DecodeConfig::new(Channels::Mono, SampleRate::Hz48000));
    let mut driver = Driver::new(Config::default().decode_mode(mode));
    driver.mute(true);
    for ev in [
        CoreEvent::VoiceTick,
        CoreEvent::SpeakingStateUpdate,
        CoreEvent::DriverDisconnect,
    ] {
        driver.add_global_event(Event::Core(ev), sink.clone());
    }
    #[cfg(feature = "probe")]
    if args["fixture"] == true {
        {
            let mut rx = sink.0.lock().ok()?;
            probe::run(rx.audio.as_mut()?, lead_us)?;
            rx.state = 3;
        }
        *active = Some(Active { driver, sink });
        return Some(1);
    }
    let connecting = driver.connect(info);
    let state = sink.0.clone();
    rt.spawn(async move {
        let ok = matches!(
            tokio::time::timeout(Duration::from_secs(18), connecting).await,
            Ok(Ok(_))
        );
        if let Ok(mut rx) = state.lock() {
            if rx.state == 1 {
                rx.state = if ok { 2 } else { -1 };
            }
        }
    });
    *active = Some(Active { driver, sink });
    Some(1)
}

/// # Safety
/// The caller supplies a valid, NUL-terminated UTF-8 string for this call only.
#[no_mangle]
pub unsafe extern "C" fn studio_voice_start(ptr: *const c_char) -> i32 {
    if ptr.is_null() {
        return -1;
    }
    std::panic::catch_unwind(|| {
        serde_json::from_slice(CStr::from_ptr(ptr).to_bytes())
            .ok()
            .and_then(start)
    })
    .ok()
    .flatten()
    .unwrap_or(-1)
}
#[no_mangle]
pub extern "C" fn studio_voice_state() -> i32 {
    ACTIVE
        .lock()
        .ok()
        .and_then(|slot| slot.as_ref()?.sink.0.lock().ok().map(|rx| rx.state))
        .unwrap_or(0)
}
// Never wait for file I/O on the UI thread. A missed poll can be skipped.
#[no_mangle]
pub extern "C" fn studio_voice_peak() -> i32 {
    let Ok(slot) = ACTIVE.try_lock() else {
        return 0;
    };
    let Some(session) = slot.as_ref() else {
        return 0;
    };
    let Ok(mut rx) = session.sink.0.try_lock() else {
        return 0;
    };
    if rx.state != 3 {
        return 0;
    }
    rx.audio
        .as_mut()
        .map_or(0, |audio| i32::from(audio.take_peak()))
}

// Called on a worker isolate. Finalising long files must not block game capture.
#[no_mangle]
pub extern "C" fn studio_voice_stop_at(timeline_us: i64) -> i32 {
    std::panic::catch_unwind(|| {
        let Some(mut session) = ACTIVE.lock().ok().and_then(|mut slot| slot.take()) else {
            return 0;
        };
        let _guard = RT.get().map(|r| r.enter());
        session.driver.leave();
        let audio = session
            .sink
            .0
            .lock()
            .ok()
            .and_then(|mut rx| rx.audio.take());
        match audio.map(|mut a| {
            a.pad(timeline_us.max(0) as u64)?;
            a.finish()
        }) {
            Some(Ok(true)) => 1,
            Some(Ok(false)) => 0,
            _ => -1,
        }
    })
    .unwrap_or(-1)
}

#[cfg(test)]
mod endpoint_tests {
    use super::voice_endpoint;
    #[test]
    fn supports_actual_voice_ports() {
        for address in [
            "example.discord.media:8443",
            "example.discord.media:443",
            "example.discord.media",
            "example.discord.media:443/1234",
            "example.discord.media:2053",
            "c-lhr09-12345678.discord.media:2083",
            "example.discord.media:2087/1234",
            "example.discord.media:2096/route-1/1234",
        ] {
            assert_eq!(voice_endpoint(address).as_deref(), Some(address));
        }
    }
    #[test]
    fn require_known_authority() {
        for address in [
            "example.discord.media:80",
            "example.discord.media:2083:443",
            "example.discord.media:2083@other.example",
            "example.discord.media:2096/../",
            "example.discord.media:2087/route?token",
            "localhost:2053",
            "localhost:8443",
            "example.discord.media.example.org",
            "evil@example.discord.media",
            "example.discord.media:8443/../",
            "example.discord.media:8443?test",
        ] {
            assert!(voice_endpoint(address).is_none());
        }
    }
}
