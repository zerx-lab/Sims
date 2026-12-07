//! Pure geometry: page view sizing, frame scale quantisation, rotation-aware coordinate mapping,
//! and the virtual finger that turns wheel events into touch gestures.

const STEP_PX: f64 = 64.0;
const MIN_LONG_PX: f64 = 256.0;
const MAX_LONG_PX: f64 = 4096.0;
/// Long-edge size used until a page reports its view.
pub const DEFAULT_LONG_PX: u32 = 1280;

/// The displayed canvas of one page, in CSS pixels, plus its device pixel ratio.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct View {
    pub w: f64,
    pub h: f64,
    pub dpr: f64,
}

impl View {
    /// `None` for non-finite or non-positive sizes (a hidden page reports 0x0).
    pub fn new(w: f64, h: f64, dpr: f64) -> Option<View> {
        if !(w.is_finite() && h.is_finite() && w >= 1.0 && h >= 1.0) {
            return None;
        }
        let dpr = if dpr.is_finite() {
            dpr.clamp(1.0, 4.0)
        } else {
            1.0
        };
        Some(View { w, h, dpr })
    }

    /// Device pixels the longer edge of the frame must have to look sharp at this size, rounded
    /// up to a coarse step so tiny resizes do not restart the upstream stream.
    pub fn long_edge_px(&self) -> u32 {
        let px = self.w.max(self.h) * self.dpr;
        ((px / STEP_PX).ceil() * STEP_PX).clamp(MIN_LONG_PX, MAX_LONG_PX) as u32
    }
}

/// Whether a running stream (made for `current` long-edge pixels) must be restarted for `wanted`.
/// Growing always restarts; shrinking only when at least half the pixels are wasted.
pub fn needs_restart(current: u32, wanted: u32) -> bool {
    wanted > current || wanted.saturating_mul(2) <= current
}

/// Scale factor in (0, 1] that brings a frame whose long edge is `device_long` down to `target_long`.
pub fn scale_for(target_long: u32, device_long: u32) -> f64 {
    if device_long == 0 || target_long >= device_long {
        return 1.0;
    }
    (f64::from(target_long) / f64::from(device_long)).clamp(0.1, 1.0)
}

/// Normalized coordinate guard: `None` for NaN/inf, otherwise clamped to 0..=1.
pub fn unit(v: f64) -> Option<f64> {
    if v.is_finite() {
        Some(v.clamp(0.0, 1.0))
    } else {
        None
    }
}

/// Normalized 0..=1 position to a pixel index inside `0..extent`.
pub fn to_pixel(n: f64, extent: u32) -> i32 {
    if extent == 0 {
        return 0;
    }
    let max = f64::from(extent - 1);
    (n * f64::from(extent)).floor().clamp(0.0, max) as i32
}

/// Android's coarse screen rotation, as reported with every frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rotation {
    Portrait,
    Landscape,
    ReversePortrait,
    ReverseLandscape,
}

impl Rotation {
    pub fn from_proto(v: i32) -> Rotation {
        match v {
            1 => Rotation::Landscape,
            2 => Rotation::ReversePortrait,
            3 => Rotation::ReverseLandscape,
            _ => Rotation::Portrait,
        }
    }

    pub fn is_landscape(self) -> bool {
        matches!(self, Rotation::Landscape | Rotation::ReverseLandscape)
    }
}

/// Size of the displayed frame given the panel's native size and the current rotation.
pub fn oriented(native_w: u32, native_h: u32, rot: Rotation) -> (u32, u32) {
    if rot.is_landscape() {
        (native_h, native_w)
    } else {
        (native_w, native_h)
    }
}

/// Maps a point on the displayed (rotated) frame to the panel's native, unrotated space.
/// The emulator takes touch coordinates in native panel pixels no matter how the skin is rotated:
/// landscape (device top at the left) maps `(u, v)` to `(1 - v, u)`; reverse landscape to `(v, 1 - u)`.
pub fn displayed_to_native(rot: Rotation, u: f64, v: f64) -> (f64, f64) {
    match rot {
        Rotation::Portrait => (u, v),
        Rotation::Landscape => (1.0 - v, u),
        Rotation::ReversePortrait => (1.0 - u, 1.0 - v),
        Rotation::ReverseLandscape => (v, 1.0 - u),
    }
}

/// One step of a synthetic finger.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Step {
    Down(f64, f64),
    Move(f64, f64),
    Up(f64, f64),
}

/// Turns wheel deltas into a continuous one-finger drag: the finger lands where the pointer is,
/// follows the deltas, and the caller lifts it (`finish`) once the wheel has been quiet for a
/// moment, so there is no fling. When the finger would leave the screen it is lifted and put down
/// again under the pointer.
#[derive(Debug, Default)]
pub struct Scroller {
    finger: Option<(f64, f64)>,
}

const MARGIN: f64 = 0.04;

impl Scroller {
    pub fn is_active(&self) -> bool {
        self.finger.is_some()
    }

    /// `dx`/`dy` are wheel deltas as a fraction of the displayed frame (positive = scroll down/right,
    /// which drags the content up/left, so the finger moves the other way).
    pub fn wheel(&mut self, x: f64, y: f64, dx: f64, dy: f64, out: &mut Vec<Step>) {
        let (fx, fy) = match self.finger {
            Some(p) => p,
            None => {
                out.push(Step::Down(x, y));
                (x, y)
            }
        };
        let (mut tx, mut ty) = (fx - dx, fy - dy);
        if !(MARGIN..=1.0 - MARGIN).contains(&tx) || !(MARGIN..=1.0 - MARGIN).contains(&ty) {
            if self.finger.is_some() {
                out.push(Step::Up(fx, fy));
                out.push(Step::Down(x, y));
            }
            tx = x - dx;
            ty = y - dy;
        }
        let tx = tx.clamp(MARGIN, 1.0 - MARGIN);
        let ty = ty.clamp(MARGIN, 1.0 - MARGIN);
        out.push(Step::Move(tx, ty));
        self.finger = Some((tx, ty));
    }

    /// Lifts the finger if it is down.
    pub fn finish(&mut self) -> Option<Step> {
        self.finger.take().map(|(x, y)| Step::Up(x, y))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn view_rejects_hidden_and_garbage() {
        assert!(View::new(0.0, 100.0, 2.0).is_none());
        assert!(View::new(f64::NAN, 100.0, 2.0).is_none());
        let v = View::new(390.0, 844.0, 2.0).unwrap();
        assert_eq!(v.long_edge_px(), 1728);
        assert_eq!(View::new(10.0, 10.0, 1.0).unwrap().long_edge_px(), 256);
        assert_eq!(View::new(1.0e6, 10.0, 1.0).unwrap().long_edge_px(), 4096);
        assert_eq!(View::new(100.0, 100.0, f64::NAN).unwrap().dpr, 1.0);
    }

    #[test]
    fn restart_hysteresis() {
        assert!(needs_restart(640, 704));
        assert!(!needs_restart(704, 640));
        assert!(needs_restart(1280, 640));
        assert!(!needs_restart(1280, 704));
    }

    #[test]
    fn scale_is_capped() {
        assert_eq!(scale_for(2000, 1000), 1.0);
        assert_eq!(scale_for(500, 1000), 0.5);
        assert_eq!(scale_for(10, 1000), 0.1);
        assert_eq!(scale_for(10, 0), 1.0);
    }

    #[test]
    fn pixel_mapping_stays_in_range() {
        assert_eq!(to_pixel(0.0, 1080), 0);
        assert_eq!(to_pixel(1.0, 1080), 1079);
        assert_eq!(to_pixel(0.5, 1080), 540);
        assert_eq!(to_pixel(0.5, 0), 0);
        assert_eq!(unit(1.4), Some(1.0));
        assert_eq!(unit(f64::NAN), None);
    }

    fn close(a: (f64, f64), b: (f64, f64)) -> bool {
        (a.0 - b.0).abs() < 1e-9 && (a.1 - b.1).abs() < 1e-9
    }

    #[test]
    fn rotation_maps_displayed_to_native() {
        // Phone icon seen on a landscape skin at (0.8775, 0.876) sits at (0.124, 0.8775) natively.
        assert!(close(
            displayed_to_native(Rotation::Landscape, 0.8775, 0.876),
            (0.124, 0.8775)
        ));
        // Digit 5 on a reverse landscape skin at (0.7325, 0.4667) is natively (0.4667, 0.2675).
        assert!(close(
            displayed_to_native(Rotation::ReverseLandscape, 0.7325, 0.4667),
            (0.4667, 0.2675)
        ));
        assert!(close(
            displayed_to_native(Rotation::Portrait, 0.3, 0.9),
            (0.3, 0.9)
        ));
        assert!(close(
            displayed_to_native(Rotation::ReversePortrait, 0.3, 0.9),
            (0.7, 0.1)
        ));
        assert_eq!(Rotation::from_proto(3), Rotation::ReverseLandscape);
        assert_eq!(Rotation::from_proto(9), Rotation::Portrait);
        assert_eq!(oriented(1080, 1920, Rotation::Landscape), (1920, 1080));
        assert_eq!(
            oriented(1080, 1920, Rotation::ReversePortrait),
            (1080, 1920)
        );
    }

    #[test]
    fn scroller_drags_and_regrips() {
        let mut s = Scroller::default();
        let mut out = Vec::new();
        s.wheel(0.5, 0.5, 0.0, 0.1, &mut out);
        assert_eq!(out, vec![Step::Down(0.5, 0.5), Step::Move(0.5, 0.4)]);
        assert!(s.is_active());
        out.clear();
        s.wheel(0.5, 0.5, 0.0, 0.2, &mut out);
        assert_eq!(out.len(), 1);
        assert!(matches!(out.first(), Some(Step::Move(_, y)) if (*y - 0.2).abs() < 1e-9));
        out.clear();
        // Next delta would push the finger off the top: lift, land under the pointer, keep moving.
        s.wheel(0.5, 0.5, 0.0, 0.3, &mut out);
        assert!(
            matches!(out.first(), Some(Step::Up(x, y)) if (*x - 0.5).abs() < 1e-9 && (*y - 0.2).abs() < 1e-9)
        );
        assert_eq!(out.get(1), Some(&Step::Down(0.5, 0.5)));
        assert!(matches!(out.get(2), Some(Step::Move(_, y)) if (*y - 0.2).abs() < 1e-9));
        assert!(
            matches!(s.finish(), Some(Step::Up(x, y)) if (x - 0.5).abs() < 1e-9 && (y - 0.2).abs() < 1e-9)
        );
        assert_eq!(s.finish(), None);
        assert!(!s.is_active());
    }
}
