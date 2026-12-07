//! Frame plumbing: latest-wins hand-over between a frame reader and its encoder, and JPEG encoding.

use bytes::Bytes;
use std::sync::Mutex;
use tokio::sync::Notify;

/// Layout of the packed pixels handed to [`encode_jpeg`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pixels {
    Rgb,
    Bgra,
}

impl Pixels {
    fn bytes(self) -> usize {
        match self {
            Pixels::Rgb => 3,
            Pixels::Bgra => 4,
        }
    }

    fn color(self) -> jpeg_encoder::ColorType {
        match self {
            Pixels::Rgb => jpeg_encoder::ColorType::Rgb,
            Pixels::Bgra => jpeg_encoder::ColorType::Bgra,
        }
    }
}

/// Latest-wins hand-over: the reader never waits for the encoder, stale frames are dropped.
pub struct Latest<T> {
    item: Mutex<Option<T>>,
    ready: Notify,
}

impl<T> Default for Latest<T> {
    fn default() -> Self {
        Latest {
            item: Mutex::new(None),
            ready: Notify::new(),
        }
    }
}

impl<T> Latest<T> {
    /// Publishes `item`; returns the unconsumed item it replaced.
    pub fn put(&self, item: T) -> Option<T> {
        let old = self.item.lock().ok().and_then(|mut g| g.replace(item));
        self.ready.notify_one();
        old
    }

    pub async fn take(&self) -> T {
        loop {
            let taken = self.item.lock().ok().and_then(|mut g| g.take());
            if let Some(item) = taken {
                return item;
            }
            self.ready.notified().await;
        }
    }
}

/// Encodes tightly packed pixels (top row first) as a baseline 4:2:0 JPEG.
pub fn encode_jpeg(
    data: &[u8],
    w: u32,
    h: u32,
    pixels: Pixels,
    quality: u8,
) -> Result<Bytes, String> {
    let (Ok(w16), Ok(h16)) = (u16::try_from(w), u16::try_from(h)) else {
        return Err(format!("frame too large: {w}x{h}"));
    };
    let need = (w as usize)
        .checked_mul(h as usize)
        .and_then(|px| px.checked_mul(pixels.bytes()))
        .ok_or_else(|| "frame size overflow".to_string())?;
    if w == 0 || h == 0 || data.len() != need {
        return Err(format!("unexpected frame: {w}x{h}, {} bytes", data.len()));
    }
    let mut out = Vec::with_capacity(need / 8 + 1024);
    let mut enc = jpeg_encoder::Encoder::new(&mut out, quality);
    enc.set_sampling_factor(jpeg_encoder::SamplingFactor::R_4_2_0);
    enc.encode(data, w16, h16, pixels.color())
        .map_err(|e| e.to_string())?;
    Ok(Bytes::from(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Pixel size from the first baseline start-of-frame marker.
    fn sof_size(data: &[u8]) -> Option<(u32, u32)> {
        let at = data.windows(2).position(|m| m == [0xFF, 0xC0])?;
        let be = |i: usize| -> Option<u32> {
            Some(u32::from(u16::from_be_bytes([
                *data.get(i)?,
                *data.get(i + 1)?,
            ])))
        };
        Some((be(at + 7)?, be(at + 5)?))
    }

    #[test]
    fn encodes_rgb_and_bgra() {
        let rgb = vec![120u8; 37 * 21 * 3];
        let jpg = encode_jpeg(&rgb, 37, 21, Pixels::Rgb, 80).unwrap();
        assert_eq!(jpg.get(..2), Some(&[0xFF, 0xD8][..]));
        assert_eq!(sof_size(&jpg), Some((37, 21)));
        let bgra = vec![200u8; 64 * 5 * 4];
        let jpg = encode_jpeg(&bgra, 64, 5, Pixels::Bgra, 80).unwrap();
        assert_eq!(sof_size(&jpg), Some((64, 5)));
    }

    #[test]
    fn rejects_bad_input() {
        assert!(encode_jpeg(&[0; 10], 4, 4, Pixels::Rgb, 80).is_err());
        assert!(encode_jpeg(&[0; 48], 4, 4, Pixels::Bgra, 80).is_err());
        assert!(encode_jpeg(&[], 0, 0, Pixels::Rgb, 80).is_err());
        assert!(encode_jpeg(&[0; 3], 70_000, 1, Pixels::Rgb, 80).is_err());
    }

    #[tokio::test]
    async fn latest_drops_stale_items() {
        let slot = Latest::default();
        assert_eq!(slot.put(1), None);
        assert_eq!(slot.put(2), Some(1));
        assert_eq!(slot.take().await, 2);
        assert_eq!(slot.put(3), None);
        assert_eq!(slot.take().await, 3);
    }
}
