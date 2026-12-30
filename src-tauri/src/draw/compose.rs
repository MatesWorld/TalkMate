//! Compose Draw screenshots and their references in a dictation.
use crate::audio_toolkit::audio::SpeechRanges;
use image::{imageops, Pixel, Rgba, RgbaImage};

const MAX_SIDE: u32 = 2048;

pub(super) fn letter(id: u32) -> char {
    char::from(b'A' + ((id - 1) % 26) as u8)
}

/// Fit the whole display to the saved picture while the user is drawing.
/// This also bounds the background kept in memory between strokes.
pub(super) fn background(screen: RgbaImage) -> RgbaImage {
    if screen.width().max(screen.height()) > MAX_SIDE {
        image::DynamicImage::ImageRgba8(screen)
            .resize(MAX_SIDE, MAX_SIDE, imageops::FilterType::Triangle)
            .into_rgba8()
    } else {
        screen
    }
}

// Composite the same transparent artwork that was visible on screen.
// The webview never receives the full desktop.
pub(super) fn render(screen: RgbaImage, ink: &[u8]) -> Result<RgbaImage, String> {
    let mut reader =
        image::ImageReader::with_format(std::io::Cursor::new(ink), image::ImageFormat::Png);
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(MAX_SIDE);
    limits.max_image_height = Some(MAX_SIDE);
    reader.limits(limits);
    let ink = reader.decode().map_err(|e| e.to_string())?.into_rgba8();
    // Both images span the full display. Overlay at the origin so
    // window edges cannot clip or shift the mark.
    let mut pixels = background(screen);
    let (width, height) = pixels.dimensions();
    let layer = if ink.dimensions() == (width, height) {
        ink
    } else {
        imageops::resize(&ink, width, height, imageops::FilterType::Triangle)
    };
    // Almost all of the display is transparent ink. Only blend the mark.
    for (pixel, mark) in pixels.pixels_mut().zip(layer.pixels()) {
        if mark[3] != 0 {
            pixel.blend(mark);
        }
    }
    Ok(pixels)
}

/// Menu pastes need a single native picture. Keep the original PNG
/// when possible, otherwise stack the shots in marker order. A file list
/// would make Chromium hide the transcript.
pub(super) fn clipboard_picture(
    paths: &[std::path::PathBuf],
) -> anyhow::Result<crate::paste_tx::Image> {
    use crate::paste_tx::Image;
    if let [path] = paths {
        return Image::from_png(std::fs::read(path)?).map_err(anyhow::Error::msg);
    }
    let sizes = paths
        .iter()
        .map(image::image_dimensions)
        .collect::<Result<Vec<_>, _>>()?;
    anyhow::ensure!(
        !sizes.is_empty()
            && sizes
                .iter()
                .all(|&(w, h)| (1..=MAX_SIDE).contains(&w) && (1..=MAX_SIDE).contains(&h)),
        "Invalid screenshot dimensions"
    );
    // Bound the bitmap size even with a full tray of large screenshots.
    const GAP: u32 = 12;
    let scale = (8192. / sizes.iter().map(|&(_, h)| h).sum::<u32>() as f64).min(1.);
    let scaled = |n: u32| ((n as f64 * scale).round() as u32).max(1);
    let width = sizes.iter().map(|&(w, _)| scaled(w)).max().unwrap();
    let height = sizes.iter().map(|&(_, h)| scaled(h) + GAP).sum::<u32>() - GAP;
    let mut strip = RgbaImage::from_pixel(width, height, Rgba([255; 4]));
    let mut y = 0;
    for (path, (w, h)) in paths.iter().zip(sizes) {
        let shot = image::open(path)?.into_rgba8();
        let shot = if scale < 1. {
            imageops::resize(&shot, scaled(w), scaled(h), imageops::FilterType::Triangle)
        } else {
            shot
        };
        imageops::replace(&mut strip, &shot, 0, i64::from(y));
        y += scaled(h) + GAP;
    }
    Image::from_rgba(&strip).map_err(anyhow::Error::msg)
}

// The finalized text can differ from the words heard (cleanup, shortcuts).
// Estimate word positions using only time spent speaking, ignoring pauses.
pub(crate) fn annotate(
    text: &str,
    marks: &[(usize, Option<char>)],
    speech: &SpeechRanges,
    samples: usize,
    word_starts: &[usize],
) -> String {
    let text = text.trim();
    if marks.is_empty() || text.is_empty() {
        return text.to_owned();
    }
    let mut ends: Vec<_> = text
        .split_whitespace()
        .map(|word| word.as_ptr() as usize - text.as_ptr() as usize + word.len())
        .collect();
    if ends.len() == 1 && text.chars().any(|c| matches!(c, '\u{3040}'..='\u{9fff}')) {
        ends = text.char_indices().map(|(i, c)| i + c.len_utf8()).collect();
    }
    let mut result = String::new();
    let mut cursor = 0;
    let timed = word_starts.len() > 1
        && word_starts.is_sorted()
        && word_starts.first() != word_starts.last();
    let total = speech.spoken_samples(samples);
    for (i, &(at, letter)) in marks.iter().enumerate() {
        let fraction = if timed {
            word_starts.partition_point(|&start| start <= at) as f64 / word_starts.len() as f64
        } else {
            speech.spoken_samples(at.min(samples)) as f64 / total.max(1) as f64
        };
        let word = (fraction * ends.len() as f64).round() as usize;
        let end = if word == 0 && letter.is_some() {
            cursor
        } else {
            ends[word.saturating_sub(1)].max(cursor)
        };
        result.push_str(&text[cursor..end]);
        if let Some(letter) = letter {
            if !result.is_empty() && !result.ends_with(char::is_whitespace) {
                result.push(' ');
            }
            result.push_str(&format!("[image {}: {letter}]", i + 1));
            if end == 0 {
                result.push(' ');
            }
        } else {
            result.push_str(&format!(" [image {}]", i + 1));
        }
        cursor = end;
    }
    result.push_str(&text[cursor..]);
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn clipboard_picture_keeps_screenshot_order_and_the_whole_image() {
        let dir = tempfile::tempdir().unwrap();
        let paths = [dir.path().join("first.png"), dir.path().join("second.png")];
        let red = Rgba([255, 0, 0, 255]);
        let blue = Rgba([0, 0, 255, 255]);
        RgbaImage::from_pixel(2, 3, red).save(&paths[0]).unwrap();
        RgbaImage::from_pixel(4, 1, blue).save(&paths[1]).unwrap();
        let single = clipboard_picture(&paths[1..]).unwrap();
        assert_eq!(single.png, std::fs::read(&paths[1]).unwrap());
        let stacked = clipboard_picture(&paths).unwrap();
        let image = image::load_from_memory(&stacked.png).unwrap().into_rgba8();
        assert_eq!(image.width(), 4);
        assert_eq!(image[(1, 2)], red);
        assert_eq!(image[(3, 2)], Rgba([255; 4]));
        assert_eq!(image[(3, image.height() - 1)], blue);
    }

    #[test]
    fn keeps_the_entire_display_and_places_ink_over_the_same_pixels() {
        let desktop = RgbaImage::from_fn(500, 330, |x, y| Rgba([x as u8, y as u8, 12, 255]));
        let blue = Rgba([0, 139, 195, 255]);
        let mut layer = RgbaImage::new(500, 330);
        layer.put_pixel(416, 267, blue);
        layer.put_pixel(0, 129, blue);
        let ink = crate::paste_tx::encode_png(&layer, 'B').unwrap();
        let shot = render(desktop.clone(), &ink).unwrap();
        let mut expected = desktop;
        expected.put_pixel(416, 267, blue);
        expected.put_pixel(0, 129, blue);
        assert_eq!(shot, expected);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("shot.png");
        std::fs::write(&path, ink).unwrap();
        assert_eq!(crate::paste_tx::draw_letter(&path), Some('B'));
    }

    #[test]
    fn keeps_marks_aligned_on_scaled_and_portrait_displays() {
        let blue = Rgba([0, 139, 195, 255]);
        let paper = Rgba([255; 4]);
        for (width, height) in [(3200, 1800), (1440, 2560)] {
            let mut layer = RgbaImage::new(width / 2, height / 2);
            let mut screen = RgbaImage::from_pixel(width, height, paper);
            // The mark covers the centre of the target but leaves its edges visible.
            let target = Rgba([0, 0, 0, 255]);
            imageops::replace(
                &mut screen,
                &RgbaImage::from_pixel(64, 64, target),
                i64::from(width * 3 / 4 - 32),
                i64::from(height / 4 - 32),
            );
            imageops::replace(
                &mut layer,
                &RgbaImage::from_pixel(12, 12, blue),
                i64::from(width * 3 / 8 - 6),
                i64::from(height / 8 - 6),
            );
            let ink = crate::paste_tx::encode_png(&layer, 'A').unwrap();
            let shot = render(screen, &ink).unwrap();
            let (w, h) = shot.dimensions();
            assert_eq!(w.max(h), MAX_SIDE);
            assert_eq!(w * height, h * width);
            let (x, y) = (w * 3 / 4, h / 4);
            assert_eq!(shot[(x, y)], blue);
            assert_eq!(shot[(x + 14, y)], target);
            assert_eq!(shot[(x, y - 14)], target);
            assert_eq!(shot[(w - 1, h - 1)], paper);
        }
    }

    #[test]
    fn letters_survive_deleted_shots_and_marks_before_speech() {
        assert_eq!(
            annotate(
                "Make this bigger",
                &[(0, Some('B')), (90, Some('D'))],
                &SpeechRanges::UNKNOWN,
                100,
                &[]
            ),
            "[image 1: B] Make this bigger [image 2: D]"
        );
    }
    #[test]
    fn uses_word_times_even_when_speech_is_uneven() {
        assert_eq!(
            annotate(
                "Start this then wait",
                &[(27, None)],
                &SpeechRanges::UNKNOWN,
                100,
                &[2, 10, 21, 88]
            ),
            "Start this then [image 1] wait"
        );
    }
    #[test]
    fn keeps_order_and_formatting() {
        assert_eq!(
            annotate(
                "Move this.\nRemove that.",
                &[(45, None), (98, None)],
                &SpeechRanges::UNKNOWN,
                100,
                &[]
            ),
            "Move this. [image 1]\nRemove that. [image 2]"
        );
        assert_eq!(
            annotate(
                "écho",
                &[(0, None), (0, None)],
                &SpeechRanges::UNKNOWN,
                0,
                &[]
            ),
            "écho [image 1] [image 2]"
        );
        assert_eq!(
            annotate("", &[(50, None)], &SpeechRanges::UNKNOWN, 100, &[]),
            ""
        );
    }
}
