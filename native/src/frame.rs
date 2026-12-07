//! Frame plumbing: `axe stream-video --format raw` framing, JPEG sniffing and RGB -> JPEG encoding.

use bytes::{Bytes, BytesMut};
use tokio::io::{AsyncRead, AsyncReadExt};

/// Upper bound for one frame; a bigger length prefix means the stream is out of sync.
const MAX_FRAME_BYTES: usize = 48 * 1024 * 1024;

/// Reads one `4-byte big-endian length + payload` frame. `Ok(None)` is a clean EOF between frames.
pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> std::io::Result<Option<Bytes>> {
    let mut head = [0u8; 4];
    let mut got = 0;
    while got < head.len() {
        let Some(rest) = head.get_mut(got..) else {
            break;
        };
        let n = r.read(rest).await?;
        if n == 0 {
            return if got == 0 {
                Ok(None)
            } else {
                Err(std::io::ErrorKind::UnexpectedEof.into())
            };
        }
        got += n;
    }
    let len = u32::from_be_bytes(head) as usize;
    if len == 0 || len > MAX_FRAME_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("bad frame length {len}"),
        ));
    }
    let mut buf = BytesMut::with_capacity(len);
    let mut limited = (&mut *r).take(len as u64);
    while buf.len() < len {
        if limited.read_buf(&mut buf).await? == 0 {
            return Err(std::io::ErrorKind::UnexpectedEof.into());
        }
    }
    Ok(Some(buf.freeze()))
}

fn be16(data: &[u8], at: usize) -> Option<u32> {
    let hi = *data.get(at)?;
    let lo = *data.get(at.checked_add(1)?)?;
    Some(u32::from(u16::from_be_bytes([hi, lo])))
}

/// Pixel size from the first start-of-frame marker; `None` when `data` is not a JPEG.
pub fn jpeg_size(data: &[u8]) -> Option<(u32, u32)> {
    if data.get(..2)? != [0xFF, 0xD8] {
        return None;
    }
    let mut i = 2usize;
    loop {
        if *data.get(i)? != 0xFF {
            return None;
        }
        // Any number of 0xFF fill bytes may precede the marker code.
        while *data.get(i)? == 0xFF {
            i = i.checked_add(1)?;
        }
        let marker = *data.get(i)?;
        i = i.checked_add(1)?;
        match marker {
            0x01 | 0xD0..=0xD8 => continue,
            0xD9 | 0xDA => return None,
            // SOF0..SOF15 except DHT (C4), JPG (C8) and DAC (CC).
            0xC0..=0xCF if !matches!(marker, 0xC4 | 0xC8 | 0xCC) => {
                let h = be16(data, i.checked_add(3)?)?;
                let w = be16(data, i.checked_add(5)?)?;
                return Some((w, h));
            }
            _ => {
                let len = be16(data, i)? as usize;
                if len < 2 {
                    return None;
                }
                i = i.checked_add(len)?;
            }
        }
    }
}

/// Encodes packed RGB888 (top row first) as a baseline JPEG.
pub fn encode_rgb_jpeg(rgb: &[u8], w: u32, h: u32, quality: u8) -> Result<Bytes, String> {
    let (Ok(w16), Ok(h16)) = (u16::try_from(w), u16::try_from(h)) else {
        return Err(format!("frame too large: {w}x{h}"));
    };
    let need = (w as usize)
        .checked_mul(h as usize)
        .and_then(|px| px.checked_mul(3))
        .ok_or_else(|| "frame size overflow".to_string())?;
    if w == 0 || h == 0 || rgb.len() != need {
        return Err(format!("unexpected frame: {w}x{h}, {} bytes", rgb.len()));
    }
    let mut out = Vec::with_capacity(need / 8 + 1024);
    let mut enc = jpeg_encoder::Encoder::new(&mut out, quality);
    enc.set_sampling_factor(jpeg_encoder::SamplingFactor::R_4_2_0);
    enc.encode(rgb, w16, h16, jpeg_encoder::ColorType::Rgb)
        .map_err(|e| e.to_string())?;
    Ok(Bytes::from(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_jpeg(w: u32, h: u32) -> Bytes {
        let rgb = vec![120u8; (w * h * 3) as usize];
        encode_rgb_jpeg(&rgb, w, h, 80).unwrap()
    }

    #[test]
    fn encodes_and_sniffs_size() {
        let jpg = sample_jpeg(37, 21);
        assert_eq!(jpg.get(..2), Some(&[0xFF, 0xD8][..]));
        assert_eq!(jpeg_size(&jpg), Some((37, 21)));
    }

    #[test]
    fn rejects_bad_input() {
        assert!(encode_rgb_jpeg(&[0; 10], 4, 4, 80).is_err());
        assert!(encode_rgb_jpeg(&[], 0, 0, 80).is_err());
        assert!(encode_rgb_jpeg(&[0; 3], 70_000, 1, 80).is_err());
        assert_eq!(jpeg_size(b"\x89PNG....."), None);
        assert_eq!(jpeg_size(&[0xFF, 0xD8, 0xFF]), None);
        assert_eq!(jpeg_size(&[]), None);
    }

    #[tokio::test]
    async fn reads_length_prefixed_frames() {
        let a = sample_jpeg(8, 8);
        let b = sample_jpeg(16, 4);
        let mut wire = Vec::new();
        for f in [&a, &b] {
            wire.extend_from_slice(&(f.len() as u32).to_be_bytes());
            wire.extend_from_slice(f);
        }
        let mut r = std::io::Cursor::new(wire);
        assert_eq!(read_frame(&mut r).await.unwrap(), Some(a));
        assert_eq!(read_frame(&mut r).await.unwrap(), Some(b));
        assert_eq!(read_frame(&mut r).await.unwrap(), None);
    }

    #[tokio::test]
    async fn rejects_truncated_and_absurd_frames() {
        let mut r = std::io::Cursor::new(vec![0, 0, 0, 9, 1, 2, 3]);
        assert!(read_frame(&mut r).await.is_err());
        let mut r = std::io::Cursor::new(vec![0, 0]);
        assert!(read_frame(&mut r).await.is_err());
        let mut r = std::io::Cursor::new(vec![0xFF, 0xFF, 0xFF, 0xFF, 0]);
        assert!(read_frame(&mut r).await.is_err());
        let mut r = std::io::Cursor::new(vec![0, 0, 0, 0]);
        assert!(read_frame(&mut r).await.is_err());
    }
}
