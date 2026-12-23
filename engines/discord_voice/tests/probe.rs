use super::*;
use songbird::driver::opus::{Application, Channels as Layout, Decoder, Encoder};
pub fn run(audio: &mut Audio, lead_us: u64) -> Option<()> {
    let mut encoder = Encoder::new(48000, Layout::Mono, Application::Audio).ok()?;
    let mut decoder = Decoder::new(48000, Layout::Mono).ok()?;
    let mut input = [0i16; 960];
    let mut decoded = [0i16; 960];
    let mut quiet = [0i16; 960];
    for (i, x) in input.iter_mut().enumerate() {
        *x = ((i as f64 * std::f64::consts::PI / 40.).sin() * 12000.) as i16;
    }
    for index in 0..500 {
        let packet = encoder.encode_vec(&input, 1500).ok()?;
        if decoder.decode(&packet, &mut decoded, false).ok()? != 960 {
            return None;
        }
        for (d, q) in decoded.iter().zip(quiet.iter_mut()) {
            *q = *d / 6;
        }
        let mut values = HashMap::new();
        if !(200..250).contains(&index) {
            values.insert(1, &decoded[..]);
            if index >= 50 {
                values.insert(2, &quiet[..]);
            }
        }
        audio
            .tick_at(
                &values,
                lead_us + index * 20_000 + if index >= 350 { 500_000 } else { 0 },
            )
            .ok()?;
    }
    Some(())
}
