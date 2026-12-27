use std::time::{Duration, Instant};
use hound::{SampleFormat, WavReader, WavSpec, WavWriter};
use std::{collections::HashMap, fs::File, io::BufWriter, path::PathBuf};
const RATE: u32 = 48000;
const FRAME: usize = 960;
type Writer = WavWriter<BufWriter<File>>;

fn create(path: PathBuf) -> hound::Result<Writer> {
    WavWriter::new(
        BufWriter::new(File::create_new(path)?),
        WavSpec {
            channels: 1,
            sample_rate: RATE,
            bits_per_sample: 16,
            sample_format: SampleFormat::Int,
        },
    )
}

struct Track {
    file: PathBuf,
    out: Writer,
    energy: f64,
    count: u64,
}

pub struct Audio {
    folder: PathBuf,
    tracks: HashMap<u64, Track>,
    frames: usize,
    peak: u16,
    window: Instant,
}

impl Audio {
    pub fn new(folder: PathBuf) -> Self {
        Self {
            folder,
            tracks: HashMap::new(),
            frames: 0,
            peak: 0,
            window: Instant::now(),
        }
    }

    // Share only the loudest recorded sample since the last display poll.
    // Expire stale windows if the UI paused or voice ticks stopped.
    pub fn take_peak(&mut self) -> u16 {
        let fresh = self.window.elapsed() < Duration::from_millis(250);
        self.window = Instant::now();
        let peak = std::mem::take(&mut self.peak);
        if fresh {
            peak
        } else {
            0
        }
    }

    // Convert monotonic playout time, not network packet counts, to mono samples.
    fn position(us: u64) -> hound::Result<usize> {
        let n = us.saturating_mul(RATE as u64) / 1_000_000;
        if n > (u32::MAX as u64 - 44) / 2 - FRAME as u64 {
            return Err(hound::Error::FormatError("WAV size limit"));
        }
        Ok(n as usize)
    }

    pub fn pad(&mut self, us: u64) -> hound::Result<()> {
        let target = Self::position(us)?;
        if target > self.frames {
            for track in self.tracks.values_mut() {
                for _ in self.frames..target {
                    track.out.write_sample(0i16)?;
                }
            }
            self.frames = target;
        }
        Ok(())
    }

    pub fn tick_at(&mut self, samples: &HashMap<u64, &[i16]>, us: u64) -> hound::Result<()> {
        let target = Self::position(us)?;
        // Absorb ordinary scheduler jitter. Re-anchor after a missed interval,
        // and ignore stale catch-up ticks until playout catches up.
        if self.frames > target + 3 * FRAME {
            return Ok(());
        }
        if self.frames == 0 || target > self.frames + 3 * FRAME {
            self.pad(us)?;
        }
        self.tick(samples)
    }

    // Songbird clocks all speakers on the same 20 ms playout timeline.
    pub fn tick(&mut self, samples: &HashMap<u64, &[i16]>) -> hound::Result<()> {
        for user in samples.keys() {
            if self.tracks.contains_key(user) {
                continue;
            }
            if self.tracks.len() >= 4 {
                return Err(hound::Error::FormatError("Too many tracks"));
            }
            let file = self
                .folder
                .join(format!("Speaker-{}.wav", self.tracks.len() + 1));
            let mut out = create(file.with_extension("partial"))?;
            for _ in 0..self.frames {
                out.write_sample(0i16)?;
            }
            self.tracks.insert(
                *user,
                Track {
                    file,
                    out,
                    energy: 0.,
                    count: 0,
                },
            );
        }
        if self.window.elapsed() >= Duration::from_millis(250) {
            self.take_peak();
        }
        let mut peak = 0;
        for (user, t) in &mut self.tracks {
            let data = samples.get(user).copied().unwrap_or_default();
            for i in 0..FRAME {
                let v = data.get(i).copied().unwrap_or(0);
                t.out.write_sample(v)?;
                peak = peak.max(v.unsigned_abs());
                if v.unsigned_abs() > 200 {
                    t.energy += (v as f64).powi(2);
                    t.count += 1;
                }
            }
            if self.frames % (RATE as usize * 5) < FRAME {
                t.out.flush()?;
            }
        }
        self.peak = self.peak.max(peak);
        self.frames += FRAME;
        Ok(())
    }

    pub fn finish(self) -> hound::Result<bool> {
        if self.tracks.is_empty() {
            return Ok(false);
        }
        let mut readers = vec![];
        for (_, t) in self.tracks {
            t.out.finalize()?;
            let tmp = t.file.with_extension("partial");
            let reader = WavReader::open(&tmp)?;
            if reader.duration() as usize != self.frames {
                return Err(hound::Error::FormatError("Duration mismatch"));
            }
            std::fs::rename(tmp, t.file)?;
            let gain = if t.count == 0 {
                1.
            } else {
                (3200. / (t.energy / t.count as f64).sqrt()).min(6.)
            };
            readers.push((reader, gain));
        }
        let tmp = self.folder.join("Voices.partial");
        let mut mix = create(tmp.clone())?;
        for _ in 0..self.frames {
            let mut sum = 0.;
            for (r, gain) in &mut readers {
                sum += r
                    .samples::<i16>()
                    .next()
                    .ok_or(hound::Error::FormatError("Short track"))??
                    as f64
                    * *gain;
            }
            mix.write_sample((32767. * (sum / 32767.).tanh()).round() as i16)?;
        }
        mix.finalize()?;
        if WavReader::open(&tmp)?.duration() as usize != self.frames {
            return Err(hound::Error::FormatError("Short mix"));
        }
        std::fs::rename(tmp, self.folder.join("Voices.wav"))?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn meter_tracks_recorded_pcm_and_expires_without_ticks() {
        let dir = std::env::temp_dir().join(format!("voice-meter-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let mut audio = Audio::new(dir.clone());
        assert_eq!(audio.take_peak(), 0);
        let mut signal = [0i16; FRAME];
        signal[7] = i16::MIN;
        audio.tick(&HashMap::from([(1, &signal[..])])).unwrap();
        audio.tick(&HashMap::new()).unwrap();
        assert_eq!(audio.take_peak(), 32768);
        assert_eq!(audio.take_peak(), 0);
        signal[7] = 1400;
        audio.tick(&HashMap::from([(1, &signal[..])])).unwrap();
        audio.window -= Duration::from_secs(1);
        assert_eq!(audio.take_peak(), 0);
        audio.tick(&HashMap::from([(1, &signal[..])])).unwrap();
        assert_eq!(audio.take_peak(), 1400);
        drop(audio);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn balances_quiet_and_loud_speakers_and_limits_overlapping_peaks() {
        let dir = std::env::temp_dir().join(format!("voice-levels-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let mut audio = Audio::new(dir.clone());
        let mut quiet = [800i16; FRAME];
        let mut loud = [8000i16; FRAME];
        audio.tick(&HashMap::from([(1, &quiet[..])])).unwrap();
        audio.tick(&HashMap::from([(2, &loud[..])])).unwrap();

        // After gain, these coincident peaks would overflow i16 in either
        // direction without the limiter.
        quiet[..2].copy_from_slice(&[8000, -8000]);
        loud[..2].copy_from_slice(&[i16::MAX, -i16::MAX]);
        audio
            .tick(&HashMap::from([(1, &quiet[..]), (2, &loud[..])]))
            .unwrap();
        assert!(audio.finish().unwrap());
        let mix = WavReader::open(dir.join("Voices.wav"))
            .unwrap()
            .into_samples::<i16>()
            .collect::<hound::Result<Vec<_>>>()
            .unwrap();
        std::fs::remove_dir_all(dir).unwrap();

        assert_eq!(mix.len(), 3 * FRAME);
        let (solo, overlap) = mix.split_at(2 * FRAME);
        assert!(solo.iter().all(|s| (3000..=3200).contains(s)));
        assert!(overlap[2..].iter().all(|s| (5900..=6400).contains(s)));
        assert!((28000..i16::MAX).contains(&overlap[0]));
        assert_eq!(overlap[1], -overlap[0]);
    }

    #[test]
    fn writes_past_ten_minutes_and_keeps_markers_in_time() {
        let dir = std::env::temp_dir().join(format!("voice-duration-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let mut a = Audio::new(dir.clone());
        let tone = [5000i16; FRAME];
        let marker = HashMap::from([(1, &tone[..])]);
        let silent = HashMap::new();
        for i in 0..30500 {
            let us = i * 20000;
            a.tick_at(
                if i == 0 || i == 30499 {
                    &marker
                } else {
                    &silent
                },
                us,
            )
            .unwrap();
        }
        assert!(a.finish().unwrap());
        for name in ["Voices.wav", "Speaker-1.wav"] {
            let mut r = WavReader::open(dir.join(name)).unwrap();
            assert_eq!(r.duration(), 610 * RATE);
            r.seek(610 * RATE - FRAME as u32 - 1).unwrap();
            let mut it = r.samples::<i16>();
            assert_eq!(it.next().unwrap().unwrap(), 0);
            assert!(it.next().unwrap().unwrap() > 0);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn two_hour_clock_ignores_small_jitter_and_recovers_after_stall() {
        let mut a = Audio::new(PathBuf::new());
        for i in 0..360000 {
            if (20000..20100).contains(&i) {
                continue;
            }
            a.tick_at(&HashMap::new(), i * 20000 + (i % 2) * 3000)
                .unwrap();
        }
        assert_eq!(a.frames, 7200 * RATE as usize);
    }
}
