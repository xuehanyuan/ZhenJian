#[repr(C)]
#[derive(Clone, Copy)]
pub struct Playback {
    elapsed: f64,
    duration: f64,
    aspect: f64,
    rate: f64,
    volume: f64,
    unmuted_volume: f64,
    selected: i64,
    count: i64,
    phase: u32,
    playing: u32,
}

const EMPTY: u32 = 0;
const LOADING: u32 = 1;
const READY: u32 = 2;
const FAILED: u32 = 3;

const SELECT: u32 = 0;
const PREPARED: u32 = 1;
const ERROR: u32 = 2;
const SIZE: u32 = 3;
const TOGGLE: u32 = 4;
const SAMPLE: u32 = 5;
const SEEK: u32 = 6;
const END: u32 = 7;
const SPEED: u32 = 8;
const VOLUME: u32 = 9;
const MUTE: u32 = 10;
const REINDEX: u32 = 11;
const CLEAR: u32 = 12;

const AUTO: u32 = 0;
const FILL: u32 = 1;
const FIT: u32 = 2;
const MIN_VISIBLE_FRACTION: f64 = 0.85;

#[unsafe(no_mangle)]
pub extern "C" fn rs_initial() -> Playback {
    Playback {
        elapsed: 0.0,
        duration: 0.0,
        aspect: 0.0,
        rate: 1.0,
        volume: 1.0,
        unmuted_volume: 1.0,
        selected: -1,
        count: 0,
        phase: EMPTY,
        playing: 0,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn rs_update(
    mut state: Playback,
    command: u32,
    index: i64,
    count: i64,
    value: f64,
    extra: f64,
) -> Playback {
    match command {
        SELECT if (0..count).contains(&index) => {
            state.selected = index;
            state.count = count;
            state.phase = LOADING;
            state.playing = 0;
            state.elapsed = 0.0;
            state.duration = 0.0;
            state.aspect = 0.0;
        }
        REINDEX if (0..count).contains(&index) && state.phase != EMPTY => {
            state.selected = index;
            state.count = count;
        }
        CLEAR => {
            state.selected = -1;
            state.count = 0;
            state.phase = EMPTY;
            state.playing = 0;
            state.elapsed = 0.0;
            state.duration = 0.0;
            state.aspect = 0.0;
        }
        PREPARED if state.phase == LOADING => {
            state.duration = positive(value);
            state.phase = READY;
            state.playing = 1;
        }
        ERROR if matches!(state.phase, LOADING | READY) => {
            state.phase = FAILED;
            state.playing = 0;
        }
        SIZE if matches!(state.phase, LOADING | READY) => {
            if value > 0.0 && extra > 0.0 {
                state.aspect = positive(value / extra);
            }
        }
        TOGGLE if state.phase == READY => {
            if state.playing == 1 {
                state.elapsed = position(value, state.duration, state.elapsed);
                state.playing = 0;
            } else {
                // The transport handles replay at the actual endpoint. Ordinary resume never seeks.
                state.playing = 1;
            }
        }
        SAMPLE if state.phase == READY => {
            state.elapsed = position(value, state.duration, state.elapsed);
        }
        SEEK if state.phase == READY && state.duration > 0.0 => {
            state.elapsed = position(value, state.duration, state.elapsed);
        }
        END if state.phase == READY => {
            state.playing = 0;
            state.elapsed = state.duration;
        }
        SPEED if (0.5..=2.0).contains(&value) => state.rate = value,
        VOLUME if value.is_finite() => state.volume = value.clamp(0.0, 1.0),
        MUTE => {
            if state.volume > 0.0 {
                state.unmuted_volume = state.volume;
                state.volume = 0.0;
            } else {
                state.volume = state.unmuted_volume;
            }
        }
        _ => {}
    }
    state
}

#[unsafe(no_mangle)]
pub extern "C" fn rs_neighbor(state: Playback, offset: i64) -> i64 {
    if state.selected < 0 {
        return -1;
    }
    state
        .selected
        .checked_add(offset)
        .filter(|index| (0..state.count).contains(index))
        .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "C" fn rs_scaling(mode: u32, source_aspect: f64, target_aspect: f64) -> u32 {
    match mode {
        AUTO if positive(source_aspect) > 0.0 && positive(target_aspect) > 0.0 => {
            let visible = source_aspect.min(target_aspect) / source_aspect.max(target_aspect);
            if visible >= MIN_VISIBLE_FRACTION {
                FILL
            } else {
                FIT
            }
        }
        FILL => FILL,
        _ => FIT,
    }
}

fn positive(value: f64) -> f64 {
    if value.is_finite() && value > 0.0 {
        value
    } else {
        0.0
    }
}

fn position(value: f64, duration: f64, previous: f64) -> f64 {
    if !value.is_finite() {
        previous
    } else if duration > 0.0 {
        value.clamp(0.0, duration)
    } else {
        value.max(0.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn playback_advances_and_keeps_common_video_ratios_filled() {
        let selected = rs_update(rs_initial(), SELECT, 0, 2, 0.0, 0.0);
        let ready = rs_update(selected, PREPARED, 0, 0, 12.0, 0.0);
        let sought = rs_update(ready, SEEK, 0, 0, 8.0, 0.0);
        assert!((sought.elapsed - 8.0).abs() < f64::EPSILON);
        assert_eq!(rs_neighbor(sought, 1), 1);
        assert_eq!(rs_scaling(AUTO, 16.0 / 9.0, 16.0 / 10.0), FILL);
    }

    #[test]
    fn resume_preserves_confirmed_pause_near_the_end() {
        let loading = rs_update(rs_initial(), SELECT, 0, 1, 0.0, 0.0);
        let ready = rs_update(loading, PREPARED, 0, 0, 12.0, 0.0);
        let paused = rs_update(ready, TOGGLE, 0, 0, 11.958, 0.0);
        let parked = rs_update(paused, SAMPLE, 0, 0, 11.961, 0.0);
        let resumed = rs_update(parked, TOGGLE, 0, 0, 0.0, 0.0);
        assert_eq!(resumed.playing, 1);
        assert_eq!(resumed.elapsed, 11.961);
    }

    #[test]
    fn failed_files_stay_stopped_and_extreme_ratios_keep_the_full_frame() {
        let selected = rs_update(rs_initial(), SELECT, 1, 2, 0.0, 0.0);
        let failed = rs_update(selected, ERROR, 0, 0, 0.0, 0.0);
        let toggled = rs_update(failed, TOGGLE, 0, 0, f64::NAN, 0.0);
        assert_eq!(toggled.playing, 0);
        assert_eq!(rs_neighbor(toggled, 1), -1);
        assert_eq!(rs_scaling(AUTO, 9.0 / 16.0, 16.0 / 9.0), FIT);
    }
}
