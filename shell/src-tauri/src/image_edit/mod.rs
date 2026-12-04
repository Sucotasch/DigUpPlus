//! Editing a picture where it lies: rotate, flip, crop, resize and a format change. No "edited copy": when the format
//! stays, the file itself changes - the original is copied aside first for an undo, the new bytes go through a temp file
//! beside it and are renamed over (a crash never leaves half a picture). A format change writes `<name>.<ext>` and puts
//! the original in the Recycle Bin. The camera's EXIF orientation is baked into the pixels and reset to 1 (or the next
//! viewer turns them again), and the original's metadata - EXIF/XMP/ICC/comments in a JPEG, text chunks in a PNG, the
//! AI prompts of a PNG carried into a JPEG the way ComfyUI does - is kept. The index catches up by itself: the watcher
//! sees the new size and time and has the file read again.

mod exif_writer;
mod jpeg_meta;
mod png_meta;

use image::GenericImageView;
use std::io::{Cursor, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime};

/// Which way a flip goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Flip {
    Horizontal,
    Vertical,
}

/// The part of the picture to keep, in its pixels after the camera's orientation was applied.
#[derive(Debug, Clone, Copy)]
pub struct Crop {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

/// To a long side, by a percentage, or to the exact pixel size the person typed (aspect ratio kept by the window).
#[derive(Debug, Clone, Copy)]
pub enum Resize {
    LongSide(u32),
    Percent(u32),
    Exact { width: u32, height: u32 },
}

/// What the file should be when the edit is done: its own format, JPEG or PNG.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    Keep,
    Jpeg,
    Png,
}

/// One edit: every field but `target` and `quality` is optional, and they apply in this order - orientation, rotate,
/// flip, crop, resize.
#[derive(Debug, Clone, Copy)]
pub struct Edit {
    pub rotate: i32,
    pub flip: Option<Flip>,
    pub crop: Option<Crop>,
    pub resize: Option<Resize>,
    pub target: Target,
    pub quality: u8,
}

impl Default for Edit {
    fn default() -> Self {
        Edit { rotate: 0, flip: None, crop: None, resize: None, target: Target::Keep, quality: 92 }
    }
}

/// What the edit did, for the window's note.
#[derive(Debug, Clone)]
pub struct Outcome {
    pub path: PathBuf,
    pub width: u32,
    pub height: u32,
    /// The displayed size before the edit (the camera's orientation applied), for the face boxes.
    pub before_width: u32,
    pub before_height: u32,
    pub bytes_before: u64,
    pub bytes_after: u64,
    /// The file grew a new name (PNG to JPG or back); the old one is in the Recycle Bin.
    pub converted: bool,
    /// The pixels were not decoded: a JPEG rotation/flip went through libjpeg-turbo's DCT transform.
    pub lossless: bool,
}

/// What undo restored, for the shell to put the index and the faces back the same way.
#[derive(Debug)]
pub struct Undone {
    pub path: PathBuf,
    /// The edited file's new name, already in the Recycle Bin when a conversion is undone.
    pub added: Option<PathBuf>,
    pub crop: bool,
    pub rotate: i32,
    pub flip: Option<Flip>,
    pub before_width: u32,
    pub before_height: u32,
    pub after_width: u32,
    pub after_height: u32,
    /// The edited file's size and date, for the index row that follows it back to the old name.
    pub edited_size: i64,
    pub edited_mtime: f64,
}

struct UndoEntry {
    path: PathBuf,
    backup: PathBuf,
    /// A converted edit's new file: undoing it takes that away and puts the original back.
    added: Option<PathBuf>,
    /// FNV-1a 64 of the bytes this edit wrote: undo runs only while the result at its path is still those bytes.
    /// Content, not size or time - an edit and an undo both replace the file, so metadata changes every time.
    fingerprint: u64,
    crop: bool,
    rotate: i32,
    flip: Option<Flip>,
    before_width: u32,
    before_height: u32,
    after_width: u32,
    after_height: u32,
    edited_size: i64,
    edited_mtime: f64,
}

/// The last edits, newest last: a rotation is one keystroke away from being wrong, and the original is the only copy.
static UNDO: Mutex<Vec<UndoEntry>> = Mutex::new(Vec::new());
const UNDO_LIMIT: usize = 10;
static SERIAL: AtomicU64 = AtomicU64::new(0);

fn undo_folder() -> &'static Path {
    static FOLDER: OnceLock<PathBuf> = OnceLock::new();
    FOLDER.get_or_init(|| {
        let folder = std::env::temp_dir().join(format!("digupplus-edits-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&folder);
        folder
    })
}

/// Removes the undo folders left by instances that are gone: a stop or a crash never cleans them, and they hold copies of
/// the person's originals. A live instance's folder is left alone: the app is single-instance, and the three-day floor
/// keeps a second process's setup (before its mutex check) from deleting a young one.
pub fn cleanup() {
    cleanup_in(&std::env::temp_dir());
}

fn cleanup_in(temp: &Path) {
    let Ok(entries) = std::fs::read_dir(temp) else { return };
    let now = SystemTime::now();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        let age = entry.metadata().ok()
            .and_then(|meta| meta.modified().ok())
            .and_then(|modified| now.duration_since(modified).ok());
        if age.is_some_and(|age| is_stale_folder(name, age)) {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
}

/// A folder this app left behind, old enough that no live instance owns it.
fn is_stale_folder(name: &str, age: Duration) -> bool {
    name.starts_with("digupplus-edits-") && age > Duration::from_secs(3 * 24 * 3600)
}

/// This process's undo backups: undo doesn't survive a restart (the stack is in memory), and they are copies of the
/// person's originals.
pub fn cleanup_own() {
    let folder = std::env::temp_dir().join(format!("digupplus-edits-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(folder);
}

/// Rotates clockwise by `degrees` (0/90/180/270; 0 just bakes the camera's orientation in) and/or flips, in place.
pub fn edit(path: &Path, degrees: i32, flip: Option<Flip>) -> Result<Outcome, String> {
    edit_picture(path, Edit { rotate: degrees, flip, ..Edit::default() })
}

pub fn edit_picture(path: &Path, ops: Edit) -> Result<Outcome, String> {
    let bytes = std::fs::read(path).map_err(|error| format!("the picture couldn't be read: {error}"))?;
    let before = bytes.len() as u64;
    let source = format_of(path)?;
    let orientation = exif_orientation(&bytes);
    let (stored_width, stored_height) = image::image_dimensions(path)
        .map_err(|error| format!("the picture's size couldn't be read: {error}"))?;
    // The faces were found on the picture as it is shown, so a camera's 90° turns count as part of its size.
    let (before_width, before_height) = if matches!(orientation, 5 | 6 | 7 | 8) {
        (stored_height, stored_width)
    } else {
        (stored_width, stored_height)
    };
    let target_format = match ops.target {
        Target::Keep => source,
        Target::Jpeg => image::ImageFormat::Jpeg,
        Target::Png => image::ImageFormat::Png,
    };
    let rotated = ops.rotate.rem_euclid(360);
    // Nothing asked for and nothing to normalize: the file is not touched (and not re-encoded).
    if ops.crop.is_none() && ops.resize.is_none() && target_format == source
        && rotated == 0 && ops.flip.is_none() && orientation == 1 {
        return Ok(Outcome { path: path.to_path_buf(), width: stored_width, height: stored_height,
                            before_width, before_height, bytes_before: before, bytes_after: before,
                            converted: false, lossless: true });
    }
    // A JPEG turned or flipped with no crop, resize or format change: the DCT coefficients are transposed, so not one
    // pixel is decoded or re-encoded. The camera's orientation is baked by the same lossless transform, then the tag is
    // set to 1. `perfect` refuses pictures whose sides aren't whole MCU blocks; those take the pixel path below.
    if source == image::ImageFormat::Jpeg && target_format == image::ImageFormat::Jpeg
        && ops.crop.is_none() && ops.resize.is_none() {
        if let Some(encoded) = lossless_jpeg(&bytes, orientation, rotated, ops.flip) {
            let header = turbojpeg::read_header(&encoded)
                .map_err(|error| format!("the turned picture couldn't be read back: {error}"))?;
            let saved = backup(path)?;
            if let Err(error) = write_atomic(path, &encoded) {
                let _ = std::fs::remove_file(&saved);
                return Err(error);
            }
            let (width, height) = (header.width as u32, header.height as u32);
            remember(path, saved, None, fingerprint(&encoded), (before_width, before_height), (width, height),
                     rotated, ops.flip, false);
            return Ok(Outcome { path: path.to_path_buf(), width, height, before_width, before_height,
                                bytes_before: before, bytes_after: encoded.len() as u64, converted: false,
                                lossless: true });
        }
    }
    let mut image = image::load_from_memory_with_format(&bytes, source)
        .map_err(|error| format!("the picture couldn't be decoded: {error}"))?;
    image.apply_orientation(
        image::metadata::Orientation::from_exif(orientation).unwrap_or(image::metadata::Orientation::NoTransforms));
    image = match ops.rotate.rem_euclid(360) {
        0 => image,
        90 => image.rotate90(),
        180 => image.rotate180(),
        270 => image.rotate270(),
        other => return Err(format!("a rotation of {other} degrees isn't supported")),
    };
    image = match ops.flip {
        Some(Flip::Horizontal) => image.fliph(),
        Some(Flip::Vertical) => image.flipv(),
        None => image,
    };
    if let Some(crop) = ops.crop {
        if crop.width == 0 || crop.height == 0 {
            return Err("the crop is empty".into());
        }
        if crop.x.saturating_add(crop.width) > image.width() || crop.y.saturating_add(crop.height) > image.height() {
            return Err("the crop is outside the picture".into());
        }
        image = image.crop_imm(crop.x, crop.y, crop.width, crop.height);
    }
    if let Some(resize) = ops.resize {
        let (width, height) = image.dimensions();
        let (target_width, target_height) = match resize {
            Resize::LongSide(long) => {
                let long = long.clamp(16, 16384);
                if long >= width.max(height) {
                    (width, height)
                } else {
                    let scale = f64::from(long) / f64::from(width.max(height));
                    ((f64::from(width) * scale).round() as u32, (f64::from(height) * scale).round() as u32)
                }
            }
            Resize::Percent(percent) => {
                let percent = percent.clamp(1, 400);
                let scale = f64::from(percent) / 100.0;
                ((f64::from(width) * scale).round() as u32, (f64::from(height) * scale).round() as u32)
            }
            Resize::Exact { width, height } => (width.clamp(1, 16384), height.clamp(1, 16384)),
        };
        let (target_width, target_height) = (target_width.max(1), target_height.max(1));
        if (target_width, target_height) != (width, height) {
            image = image.resize_exact(target_width, target_height, image::imageops::FilterType::Lanczos3);
        }
    }
    let (width, height) = image.dimensions();
    let encoded = encode(&image, source, target_format, &bytes, path, ops.quality)?;
    let converted = target_format != source;
    let target_path = if converted {
        path.with_extension(if target_format == image::ImageFormat::Jpeg { "jpg" } else { "png" })
    } else {
        path.to_path_buf()
    };
    if converted && target_path.exists() {
        return Err(format!("{} already exists beside it - nothing was changed", target_path.file_name()
            .and_then(|name| name.to_str()).unwrap_or("a file")));
    }
    let saved = backup(path)?;
    if converted {
        if let Err(error) = write_new(&target_path, &encoded) {
            let _ = std::fs::remove_file(&saved);
            return Err(error);
        }
        if let Err(error) = crate::file_ops::recycle(path) {
            // The old file is still there: a converted copy beside it would be exactly the copy this tool doesn't make.
            let _ = std::fs::remove_file(&target_path);
            let _ = std::fs::remove_file(&saved);
            return Err(format!("the original couldn't be put in the Recycle Bin: {error}"));
        }
        remember(path, saved, Some(target_path.clone()), fingerprint(&encoded), (before_width, before_height),
                 (width, height), rotated, ops.flip, ops.crop.is_some());
    } else {
        if let Err(error) = write_atomic(path, &encoded) {
            let _ = std::fs::remove_file(&saved);
            return Err(error);
        }
        remember(path, saved, None, fingerprint(&encoded), (before_width, before_height), (width, height),
                 rotated, ops.flip, ops.crop.is_some());
    }
    Ok(Outcome { path: target_path, width, height, before_width, before_height, bytes_before: before,
                 bytes_after: encoded.len() as u64, converted, lossless: false })
}

/// The DCT coefficients of a JPEG are transposed instead of the pixels: lossless, and `perfect` refuses a picture whose
/// sides aren't whole MCU blocks (the caller then re-encodes). The camera's orientation and the person's turn are two
/// transforms rather than one: both are lossless, and the orientation tag is reset to 1 either way.
fn lossless_jpeg(original: &[u8], orientation: u8, degrees: i32, flip: Option<Flip>) -> Option<Vec<u8>> {
    use turbojpeg::TransformOp;
    let mut current = original.to_vec();
    let mut changed = false;
    if let Some(op) = match orientation {
        2 => Some(TransformOp::Hflip),
        3 => Some(TransformOp::Rot180),
        4 => Some(TransformOp::Vflip),
        5 => Some(TransformOp::Transpose),
        6 => Some(TransformOp::Rot90),
        7 => Some(TransformOp::Transverse),
        8 => Some(TransformOp::Rot270),
        _ => None,
    } {
        current = turbo_transform(op, &current)?;
        changed = true;
    }
    let mut ops = Vec::new();
    match degrees {
        90 => ops.push(TransformOp::Rot90),
        180 => ops.push(TransformOp::Rot180),
        270 => ops.push(TransformOp::Rot270),
        _ => {}
    }
    match flip {
        Some(Flip::Horizontal) => ops.push(TransformOp::Hflip),
        Some(Flip::Vertical) => ops.push(TransformOp::Vflip),
        None => {}
    }
    for op in ops {
        current = turbo_transform(op, &current)?;
        changed = true;
    }
    if !changed {
        return None;
    }
    patch_orientation_in_jpeg(&mut current);
    let segments = reset_orientation(jpeg_meta::extract_segments(original));
    Some(jpeg_meta::merge_missing_segments(&current, &segments))
}

fn turbo_transform(op: turbojpeg::TransformOp, input: &[u8]) -> Option<Vec<u8>> {
    let mut transform = turbojpeg::Transform::op(op);
    transform.perfect = true;
    turbojpeg::transform(&transform, input).ok().map(|turned| turned.to_vec())
}

/// Rewrites the orientation of the "Exif\0\0" APP1 in the file's own bytes to 1 (turbojpeg copies the markers across).
fn patch_orientation_in_jpeg(jpeg: &mut [u8]) {
    let mut at = if jpeg.starts_with(&[0xFF, 0xD8]) { 2 } else { 0 };
    while at + 1 < jpeg.len() {
        while at < jpeg.len() && jpeg[at] == 0xFF {
            at += 1;
        }
        if at >= jpeg.len() {
            break;
        }
        let marker = jpeg[at];
        at += 1;
        match marker {
            0xD8 => {}
            0x01 | 0xD0..=0xD7 => {}
            0xD9 | 0xDA => break,
            0xE0..=0xEF | 0xFE => {
                if at + 1 >= jpeg.len() {
                    break;
                }
                let len = ((jpeg[at] as usize) << 8) | jpeg[at + 1] as usize;
                if len < 2 || at + len > jpeg.len() {
                    break;
                }
                if marker == 0xE1 && &jpeg[at + 2..at + 6] == b"Exif" {
                    set_orientation_one(&mut jpeg[at + 2..at + len]);
                }
                at += len;
            }
            _ => {
                if at + 1 >= jpeg.len() {
                    break;
                }
                let len = ((jpeg[at] as usize) << 8) | jpeg[at + 1] as usize;
                if len < 2 || at + len > jpeg.len() {
                    break;
                }
                at += len;
            }
        }
    }
}

/// Puts the last edited picture back, exactly as it was; a converted edit also takes its new file away. None when there
/// is nothing to undo.
/// How many edits can still be undone: the window asks so the button is not lit over an empty stack.
pub fn undo_count() -> usize {
    UNDO.lock().unwrap().len()
}

pub fn undo() -> Result<Option<Undone>, String> {
    let Some(entry) = UNDO.lock().unwrap().pop() else { return Ok(None) };
    if let Err(error) = still_the_edit(&entry) {
        UNDO.lock().unwrap().push(entry);   // the right picture may come back; undo stays
        return Err(error);
    }
    let bytes = match std::fs::read(&entry.backup) {
        Ok(bytes) => bytes,
        Err(error) => {
            UNDO.lock().unwrap().push(entry);
            return Err(format!("the undo copy couldn't be read: {error}"));
        }
    };
    if let Err(error) = write_atomic(&entry.path, &bytes) {
        UNDO.lock().unwrap().push(entry);   // still undoable once the file lets go
        return Err(error);
    }
    if let Some(added) = &entry.added {
        if crate::file_ops::recycle(added).is_err() {
            let _ = std::fs::remove_file(added);
        }
    }
    let _ = std::fs::remove_file(&entry.backup);
    Ok(Some(Undone {
        path: entry.path, added: entry.added, crop: entry.crop, rotate: entry.rotate, flip: entry.flip,
        before_width: entry.before_width, before_height: entry.before_height,
        after_width: entry.after_width, after_height: entry.after_height,
        edited_size: entry.edited_size, edited_mtime: entry.edited_mtime,
    }))
}

/// Undo's precondition: the file this edit made is still at its path, byte for byte, and a converted edit's original
/// path is free (the restore would otherwise overwrite a file that appeared there). A moved or replaced picture is a
/// refusal, not an overwrite.
fn still_the_edit(entry: &UndoEntry) -> Result<(), String> {
    let output = entry.added.as_ref().unwrap_or(&entry.path);
    let bytes = std::fs::read(output).map_err(|_| {
        format!("{} moved or was deleted since the edit: undo would put the old picture in the wrong place",
                name_of(output))
    })?;
    if fingerprint(&bytes) != entry.fingerprint {
        return Err(format!("{} changed since the edit: undo would overwrite it", name_of(output)));
    }
    if entry.added.is_some() && entry.path.exists() {
        return Err(format!("{} is there again: undo would overwrite it", name_of(&entry.path)));
    }
    Ok(())
}

/// FNV-1a 64 of a file's bytes: cheap, content-based, and stable within a run (the undo stack is in memory only).
fn fingerprint(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in bytes {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100_0000_01b3);
    }
    hash
}

fn name_of(path: &Path) -> String {
    path.file_name().and_then(|name| name.to_str()).map(String::from)
        .unwrap_or_else(|| path.display().to_string())
}

fn format_of(path: &Path) -> Result<image::ImageFormat, String> {
    match path.extension().and_then(|name| name.to_str()).unwrap_or("").to_ascii_lowercase().as_str() {
        "jpg" | "jpeg" | "jpe" | "jfif" | "jfi" | "jif" => Ok(image::ImageFormat::Jpeg),
        "png" => Ok(image::ImageFormat::Png),
        _ => Err("Only JPEG and PNG pictures are edited for now.".into()),
    }
}

fn encode(image: &image::DynamicImage, source: image::ImageFormat, target: image::ImageFormat, original: &[u8],
          path: &Path, quality: u8) -> Result<Vec<u8>, String> {
    match target {
        image::ImageFormat::Jpeg => {
            let rgb = flatten_on_white(&image.to_rgba8());
            let mut out = Vec::new();
            let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, quality.clamp(60, 100));
            encoder.encode_image(&rgb).map_err(|error| format!("the picture couldn't be encoded: {error}"))?;
            let segments = if source == image::ImageFormat::Jpeg {
                // APPn/COM segments the encoder dropped: EXIF (its orientation now 1), XMP, ICC, comments.
                reset_orientation(jpeg_meta::extract_segments(original))
            } else {
                prompt_segments(path)?
            };
            Ok(jpeg_meta::merge_missing_segments(&out, &segments))
        }
        image::ImageFormat::Png => {
            let chunks = if source == image::ImageFormat::Png {
                png_meta::extract_text_chunks(path.to_str().ok_or("the picture's path isn't text")?)?
            } else {
                Vec::new()
            };
            let rgba = image.to_rgba8();
            png_meta::encode_png_with_text(rgba.width(), rgba.height(), rgba.as_raw(), &chunks)
        }
        _ => Err("that format isn't supported".into()),
    }
}

/// JPEG has no alpha: a transparent picture goes onto white, as Image Sorter does.
fn flatten_on_white(rgba: &image::RgbaImage) -> image::RgbImage {
    let mut rgb = image::RgbImage::new(rgba.width(), rgba.height());
    for (x, y, pixel) in rgba.enumerate_pixels() {
        let [r, g, b, a] = pixel.0;
        let alpha = f32::from(a) / 255.0;
        let mix = |channel: u8| (f32::from(channel) * alpha + 255.0 * (1.0 - alpha)).round() as u8;
        rgb.put_pixel(x, y, image::Rgb([mix(r), mix(g), mix(b)]));
    }
    rgb
}

/// A PNG's AI-generation metadata, carried into a JPEG the way ComfyUI's own save path does: prompt and workflow
/// minified into EXIF Model/Make, A1111's `parameters` into a comment. A prompt or parameters too large even minified
/// are refused rather than dropped - the PNG is the file that can hold them.
fn prompt_segments(path: &Path) -> Result<Vec<jpeg_meta::JpegSegment>, String> {
    let chunks = png_meta::extract_text_chunks(path.to_str().ok_or("the picture's path isn't text")?)?;
    let mut prompt = None;
    let mut workflow = None;
    let mut parameters = None;
    for chunk in &chunks {
        match chunk.keyword.as_str() {
            "prompt" => prompt = Some(chunk.text.clone()),
            "workflow" => workflow = Some(chunk.text.clone()),
            "parameters" => parameters = Some(chunk.text.clone()),
            _ => {}
        }
    }
    let mut segments: Vec<jpeg_meta::JpegSegment> = Vec::new();
    match exif_writer::build_exif_app1(prompt.as_deref(), workflow.as_deref()) {
        Ok(Some(data)) => segments.push(jpeg_meta::JpegSegment { marker: 0xE1, data }),
        Ok(None) => {}
        Err(_) => {
            // Over the APP1 limit: the prompt alone in EXIF, the workflow in COM parts, or nothing (never a silent drop).
            match exif_writer::build_exif_app1(prompt.as_deref(), None) {
                Ok(Some(data)) => segments.push(jpeg_meta::JpegSegment { marker: 0xE1, data }),
                Ok(None) => {}
                Err(_) => return Err("the prompts are too big for a JPEG: the PNG is the file that keeps them".into()),
            }
            if let Some(workflow) = workflow {
                let Some(minified) = exif_writer::try_minify_json(&workflow) else {
                    return Err("the prompts are too big for a JPEG: the PNG is the file that keeps them".into());
                };
                for part in split_workflow_parts(&minified) {
                    segments.push(jpeg_meta::JpegSegment { marker: 0xFE, data: part });
                }
            }
        }
    }
    if let Some(parameters) = &parameters {
        if parameters.len() >= 65_000 {
            return Err("the A1111 parameters are too big for a JPEG: the PNG is the file that keeps them".into());
        }
        segments.push(jpeg_meta::JpegSegment { marker: 0xFE, data: parameters.as_bytes().to_vec() });
    }
    Ok(segments)
}

/// Splits a minified workflow across COM payloads, each marked so the reader can reassemble them.
fn split_workflow_parts(workflow: &str) -> Vec<Vec<u8>> {
    const PART_MAX: usize = 60_000;
    let bytes = workflow.as_bytes();
    let parts = bytes.len().div_ceil(PART_MAX);
    let mut out = Vec::with_capacity(parts);
    for (index, chunk) in bytes.chunks(PART_MAX).enumerate() {
        let mut part = format!("hkis-workflow-{}-of-{}:", index + 1, parts).into_bytes();
        part.extend_from_slice(chunk);
        out.push(part);
    }
    out
}

/// The orientation tag says how the stored pixels are to be turned (1 is "as stored").
fn exif_orientation(bytes: &[u8]) -> u8 {
    exif::Reader::new()
        .read_from_container(&mut Cursor::new(bytes))
        .ok()
        .and_then(|data| {
            data.get_field(exif::Tag::Orientation, exif::In::PRIMARY)
                .and_then(|field| field.value.get_uint(0))
                .map(|value| value as u8)
        })
        .unwrap_or(1)
}

/// The edit baked the orientation into the pixels, so the tag becomes 1.
fn reset_orientation(mut segments: Vec<jpeg_meta::JpegSegment>) -> Vec<jpeg_meta::JpegSegment> {
    for segment in &mut segments {
        if segment.marker == 0xE1 && segment.data.starts_with(b"Exif\0\0") {
            set_orientation_one(&mut segment.data);
        }
    }
    segments
}

/// Rewrites the Orientation (0x0112) of IFD0 in an APP1 "Exif\0\0" payload to 1, in place.
fn set_orientation_one(data: &mut [u8]) {
    let tiff = 6;                                   // "Exif\0\0" before the TIFF header
    if data.len() < tiff + 8 { return; }
    let little = &data[tiff..tiff + 2] == b"II";
    let read16 = |bytes: &[u8], at: usize| u16::from_le_bytes([bytes[at], bytes[at + 1]]);
    let read16be = |bytes: &[u8], at: usize| u16::from_be_bytes([bytes[at], bytes[at + 1]]);
    let read32 = |bytes: &[u8], at: usize| {
        if little { u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]]) }
        else { u32::from_be_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]]) }
    };
    let short = |bytes: &[u8], at: usize| if little { read16(bytes, at) } else { read16be(bytes, at) };
    if short(data, tiff + 2) != 42 { return; }
    let ifd = tiff + read32(data, tiff + 4) as usize;
    if ifd + 2 > data.len() { return; }
    let count = short(data, ifd) as usize;
    for index in 0..count {
        let entry = ifd + 2 + index * 12;
        if entry + 12 > data.len() { return; }
        if short(data, entry) == 0x0112 {
            // SHORT, count 1: the value sits inline in the entry's 4-byte field.
            if little {
                data[entry + 8] = 1;
                data[entry + 9] = 0;
            } else {
                data[entry + 8] = 0;
                data[entry + 9] = 1;
            }
            return;
        }
    }
}

fn backup(path: &Path) -> Result<PathBuf, String> {
    let serial = SERIAL.fetch_add(1, Ordering::Relaxed);
    let target = undo_folder().join(format!("{serial}.bak"));
    std::fs::copy(path, &target).map_err(|error| format!("the undo copy couldn't be made: {error}"))?;
    Ok(target)
}

fn remember(path: &Path, saved: PathBuf, added: Option<PathBuf>, fingerprint: u64,
            before: (u32, u32), after: (u32, u32), rotate: i32, flip: Option<Flip>, crop: bool) {
    let output = added.as_deref().unwrap_or(path);
    let (edited_size, edited_mtime) = match std::fs::metadata(output) {
        Ok(metadata) => {
            let mtime = metadata.modified().ok()
                .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|since| since.as_secs_f64()).unwrap_or(0.0);
            (metadata.len() as i64, mtime)
        }
        Err(_) => (0, 0.0),
    };
    let mut undo = UNDO.lock().unwrap();
    undo.push(UndoEntry { path: path.to_path_buf(), backup: saved, added, fingerprint, crop, rotate, flip,
                          before_width: before.0, before_height: before.1,
                          after_width: after.0, after_height: after.1, edited_size, edited_mtime });
    while undo.len() > UNDO_LIMIT {
        if let Some(oldest) = undo.first() {
            let _ = std::fs::remove_file(&oldest.backup);
        }
        undo.remove(0);
    }
}

/// Writes beside the file and renames over it: a reader that holds the file open (the indexer) makes the replace fail
/// for a moment, so it is retried, and a failure leaves the original untouched with only a temp file to remove.
fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let folder = path.parent().ok_or("the picture has no folder")?;
    let name = path.file_name().and_then(|name| name.to_str()).ok_or("the picture has no name")?;
    let temp = folder.join(format!(".{name}.digup-edit-{}-{}", std::process::id(),
                                    SERIAL.fetch_add(1, Ordering::Relaxed)));
    std::fs::write(&temp, bytes).map_err(|error| format!("the edited picture couldn't be written: {error}"))?;
    for attempt in 0..20 {
        match std::fs::rename(&temp, path) {
            Ok(()) => return Ok(()),
            Err(error) if attempt < 19 => {
                let _ = error;
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            Err(error) => {
                let _ = std::fs::remove_file(&temp);
                return Err(format!("the picture couldn't be replaced: {error}"));
            }
        }
    }
    unreachable!()
}

/// A converted picture's file: create-new, so the check above can never be beaten by another writer.
fn write_new(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(path)
        .map_err(|error| format!("the converted picture couldn't be written: {error}"))?;
    file.write_all(bytes).map_err(|error| format!("the converted picture couldn't be written: {error}"))?;
    file.sync_all().map_err(|error| format!("the converted picture couldn't be written: {error}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn folder() -> tempfile::TempDir { tempfile::tempdir().unwrap() }

    /// The undo stack is one per process, so tests that edit must not overlap: another test's `undo` would pop this
    /// test's entry, whose temp folder may already be gone.
    fn serial() -> std::sync::MutexGuard<'static, ()> {
        static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
        LOCK.lock().unwrap_or_else(|error| error.into_inner())
    }

    fn jpeg_with_orientation(path: &Path, width: u32, height: u32, orientation: u16) {
        let image = image::RgbImage::from_pixel(width, height, image::Rgb([120, 60, 30]));
        let mut encoded = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut encoded, 95).encode_image(&image).unwrap();
        // A minimal Exif APP1: TIFF header, one IFD0 entry (Orientation), no next IFD.
        let mut exif = b"Exif\0\0II\x2A\0\x08\0\0\0".to_vec();
        exif.extend_from_slice(&[1, 0]);
        exif.extend_from_slice(&[0x12, 0x01, 3, 0, 1, 0, 0, 0]);
        exif.extend_from_slice(&orientation.to_le_bytes());
        exif.extend_from_slice(&[0, 0, 0, 0]);
        exif.extend_from_slice(&[0, 0, 0, 0]);
        let segment = jpeg_meta::JpegSegment { marker: 0xE1, data: exif };
        std::fs::write(path, jpeg_meta::merge_missing_segments(&encoded, &[segment])).unwrap();
    }

    fn png_with_chunks(path: &Path, width: u32, height: u32, chunks: &[(&str, &str)]) {
        let mut bytes = Vec::new();
        {
            let mut encoder = png::Encoder::new(Cursor::new(&mut bytes), width, height);
            encoder.set_color(png::ColorType::Rgba);
            encoder.set_depth(png::BitDepth::Eight);
            let mut writer = encoder.write_header().unwrap();
            writer.write_image_data(&vec![0u8; (width * height * 4) as usize]).unwrap();
            for (keyword, text) in chunks {
                writer.write_text_chunk(&png::text_metadata::TEXtChunk::new(
                    keyword.to_string(), text.to_string())).unwrap();
            }
            writer.finish().unwrap();
        }
        std::fs::write(path, bytes).unwrap();
    }

    /// All DQT payloads joined in order: the same bytes mean the file was not quantised again (turbojpeg may split or
    /// join DQT segments, so only the joined tables are compared).
    fn quantisation(jpeg: &[u8]) -> Vec<u8> {
        let mut tables = Vec::new();
        let mut at = 2;
        while at + 4 <= jpeg.len() {
            if jpeg[at] != 0xFF { at += 1; continue; }
            let marker = jpeg[at + 1];
            if marker == 0xDA { break; }
            let len = ((jpeg[at + 2] as usize) << 8) | jpeg[at + 3] as usize;
            if len < 2 { break; }
            if marker == 0xDB { tables.extend_from_slice(&jpeg[at + 4..(at + 2 + len).min(jpeg.len())]); }
            at += 2 + len;
        }
        tables
    }

    #[test]
    fn rotates_losslessly_when_the_blocks_align() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("aligned.jpg");
        let image = image::GrayImage::from_fn(64, 48, |x, y| image::Luma([((x * 5 + y * 3) % 251) as u8]));
        image.save_with_format(&path, image::ImageFormat::Jpeg).unwrap();
        let original = std::fs::read(&path).unwrap();
        let outcome = edit(&path, 90, None).unwrap();
        assert!(outcome.lossless, "a 64x48 JPEG is whole MCU blocks: no pixel was decoded");
        assert_eq!((outcome.width, outcome.height), (48, 64));
        let turned = std::fs::read(&path).unwrap();
        assert_eq!(exif_orientation(&turned), 1, "the tag must not turn it again");
        // No re-encode: the pixel path at q95 would replace the quantization tables; the lossless path keeps them.
        // No re-encode: a q95 pixel path writes a whole new table, while the lossless turn only reorders the same 64
        // divisors (TurboJPEG transposes the quantization table along with the coefficients), so the values are compared
        // as a set.
        let (mut before, mut after) = (quantisation(&original), quantisation(&turned));
        assert!(!before.is_empty(), "no quantization table was found");
        before.sort_unstable();
        after.sort_unstable();
        assert_eq!(before, after, "the quantization values changed - that is a re-encode");        // Direction, and nothing lost beyond the decoder's rounding: `image`'s zune IDCT lands one LSB away on a few
        // blocks of a transposed table (libjpeg-turbo's own decode of both is the exact same picture).
        let expected = image::load_from_memory_with_format(&original, image::ImageFormat::Jpeg)
            .unwrap().rotate90().to_luma8();
        let after = image::load_from_memory_with_format(&turned, image::ImageFormat::Jpeg).unwrap().to_luma8();
        assert_eq!(after.dimensions(), (48, 64));
        let worst = expected.as_raw().iter().zip(after.as_raw()).map(|(a, b)| a.abs_diff(*b)).max().unwrap();
        assert!(worst <= 1, "not the original turned clockwise: a pixel differs by {worst}");
    }

    #[test]
    fn falls_back_when_the_blocks_do_not_align() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("odd.jpg");
        let image = image::GrayImage::from_fn(17, 9, |x, y| image::Luma([((x * 7 + y * 11) % 251) as u8]));
        image.save_with_format(&path, image::ImageFormat::Jpeg).unwrap();
        let outcome = edit(&path, 90, None).unwrap();
        assert!(!outcome.lossless, "17x9 has partial MCU blocks: the transform must refuse");
        assert_eq!((outcome.width, outcome.height), (9, 17));
        assert_eq!(exif_orientation(&std::fs::read(&path).unwrap()), 1);
    }

    #[test]
    fn rotates_and_keeps_the_format() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("photo.jpg");
        jpeg_with_orientation(&path, 64, 48, 1);
        let outcome = edit(&path, 90, None).unwrap();
        assert_eq!((outcome.width, outcome.height), (48, 64));
        assert_eq!(outcome.path, path);
        assert!(!outcome.converted);
        assert_eq!(image::image_dimensions(&path).unwrap(), (48, 64));
        assert!(!std::fs::read_dir(dir.path()).unwrap().flatten()
            .any(|entry| entry.file_name().to_string_lossy().starts_with(".photo.jpg.digup-edit")),
                "the temp file is renamed over the picture, never left");
    }

    #[test]
    fn bakes_the_camera_orientation_and_resets_the_tag() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("turned.jpg");
        jpeg_with_orientation(&path, 64, 48, 6);      // stored 64x48, shown 48x64
        let outcome = edit(&path, 0, None).unwrap();
        assert_eq!((outcome.width, outcome.height), (48, 64), "the display orientation is baked in");
        let bytes = std::fs::read(&path).unwrap();
        assert_eq!(exif_orientation(&bytes), 1, "the tag must not turn it again");
    }

    #[test]
    fn flips_horizontally() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("flip.png");
        let mut image = image::RgbaImage::from_pixel(4, 2, image::Rgba([255, 255, 255, 255]));
        for y in 0..2 {
            image.put_pixel(0, y, image::Rgba([0, 0, 0, 255]));
        }
        image.save(&path).unwrap();
        edit(&path, 0, Some(Flip::Horizontal)).unwrap();
        let after = image::open(&path).unwrap().to_rgba8();
        assert_eq!(after.get_pixel(3, 0), &image::Rgba([0, 0, 0, 255]));
    }

    #[test]
    fn resizes_to_the_pixels_the_person_typed() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("exact.png");
        image::RgbaImage::from_pixel(640, 480, image::Rgba([9, 9, 9, 255])).save(&path).unwrap();
        let outcome = edit_picture(&path, Edit {
            resize: Some(Resize::Exact { width: 320, height: 240 }), ..Edit::default()
        }).unwrap();
        assert_eq!((outcome.width, outcome.height), (320, 240));
        assert_eq!(image::image_dimensions(&path).unwrap(), (320, 240));
    }

    #[test]
    fn a_turn_a_flip_and_a_size_are_one_write() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("combo.png");
        image::RgbaImage::from_pixel(64, 48, image::Rgba([40, 80, 120, 255])).save(&path).unwrap();
        let outcome = edit_picture(&path, Edit {
            rotate: 90, flip: Some(Flip::Horizontal),
            resize: Some(Resize::Exact { width: 24, height: 32 }), ..Edit::default()
        }).unwrap();
        assert_eq!((outcome.width, outcome.height), (24, 32));
        assert_eq!(image::image_dimensions(&path).unwrap(), (24, 32));
    }

    #[test]
    fn crops_then_resizes() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("crop.png");
        image::RgbaImage::from_pixel(64, 48, image::Rgba([9, 9, 9, 255])).save(&path).unwrap();
        let outcome = edit_picture(&path, Edit {
            crop: Some(Crop { x: 8, y: 8, width: 32, height: 24 }),
            resize: Some(Resize::Percent(50)),
            ..Edit::default()
        }).unwrap();
        assert_eq!((outcome.width, outcome.height), (16, 12));
        assert_eq!(image::image_dimensions(&path).unwrap(), (16, 12));
    }

    #[test]
    fn crop_outside_the_picture_is_refused() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("crop.png");
        image::RgbaImage::from_pixel(16, 16, image::Rgba([1, 2, 3, 255])).save(&path).unwrap();
        let original = std::fs::read(&path).unwrap();
        let error = edit_picture(&path, Edit {
            crop: Some(Crop { x: 10, y: 10, width: 20, height: 20 }),
            ..Edit::default()
        }).unwrap_err();
        assert!(error.contains("outside"), "{error}");
        assert_eq!(std::fs::read(&path).unwrap(), original);
    }

    #[test]
    fn png_text_survives_a_rotation() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("prompt.png");
        png_with_chunks(&path, 4, 2, &[("parameters", "a dog")]);
        edit(&path, 180, None).unwrap();
        let chunks = png_meta::extract_text_chunks(path.to_str().unwrap()).unwrap();
        assert_eq!(chunks.len(), 1);
        assert_eq!(chunks[0].keyword, "parameters");
        assert_eq!(chunks[0].text, "a dog");
        assert_eq!(image::image_dimensions(&path).unwrap(), (4, 2));
    }

    #[test]
    fn undo_puts_the_bytes_back() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("undo.jpg");
        jpeg_with_orientation(&path, 16, 8, 1);
        let original = std::fs::read(&path).unwrap();
        edit(&path, 90, None).unwrap();
        assert_ne!(std::fs::read(&path).unwrap(), original);
        let restored = undo().unwrap().unwrap();
        assert_eq!(restored.path, path);
        assert_eq!(std::fs::read(&path).unwrap(), original);
    }

    #[test]
    fn two_edits_undo_one_by_one() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("twice.jpg");
        jpeg_with_orientation(&path, 64, 48, 1);
        let original = std::fs::read(&path).unwrap();
        edit(&path, 90, None).unwrap();
        let once = std::fs::read(&path).unwrap();
        edit(&path, 90, None).unwrap();
        let twice = std::fs::read(&path).unwrap();
        assert_ne!(once, twice);
        // The fingerprint is content: the undo of the second edit restores the first edit's bytes, so the first entry
        // still matches even though the write changed the file's size/mtime.
        assert_eq!(std::fs::read(undo().unwrap().unwrap().path).unwrap(), once);
        assert_eq!(std::fs::read(undo().unwrap().unwrap().path).unwrap(), original);
    }

    #[test]
    fn undo_refuses_a_picture_replaced_at_the_same_path() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("photo.jpg");
        jpeg_with_orientation(&path, 64, 48, 1);
        let original = std::fs::read(&path).unwrap();
        edit(&path, 90, None).unwrap();
        std::fs::rename(&path, dir.path().join("elsewhere.jpg")).unwrap();
        std::fs::write(&path, b"another picture").unwrap();
        let error = undo().unwrap_err();
        assert!(error.contains("changed since the edit"), "{error}");
        assert_eq!(std::fs::read(&path).unwrap(), b"another picture", "the other file is untouched");
        // The right picture comes back: undo works again (the entry stayed on the stack).
        std::fs::remove_file(&path).unwrap();
        std::fs::rename(dir.path().join("elsewhere.jpg"), &path).unwrap();
        assert_eq!(std::fs::read(undo().unwrap().unwrap().path).unwrap(), original);
    }

    #[test]
    fn cleanup_removes_only_old_undo_folders() {
        let dir = folder();
        let fresh = dir.path().join("digupplus-edits-1");
        let other = dir.path().join("some-other-folder");
        std::fs::create_dir(&fresh).unwrap();
        std::fs::create_dir(&other).unwrap();
        cleanup_in(dir.path());
        assert!(fresh.exists(), "a young folder may belong to a live instance");
        assert!(other.exists());
        let old = std::time::Duration::from_secs(4 * 24 * 3600);
        assert!(is_stale_folder("digupplus-edits-9", old));
        assert!(!is_stale_folder("digupplus-edits-9", std::time::Duration::from_secs(3600)));
        assert!(!is_stale_folder("some-other-folder", old));
    }

    #[test]
    fn a1111_parameters_too_big_for_a_jpeg_are_refused() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("a1111.png");
        let big = "x".repeat(65_000);
        png_with_chunks(&path, 4, 4, &[("parameters", big.as_str())]);
        let original = std::fs::read(&path).unwrap();
        let error = edit_picture(&path, Edit { target: Target::Jpeg, ..Edit::default() }).unwrap_err();
        assert!(error.contains("parameters are too big"), "{error}");
        assert_eq!(std::fs::read(&path).unwrap(), original, "the PNG is untouched");
        assert!(!dir.path().join("a1111.jpg").exists());
    }

    #[cfg(windows)]
    #[test]
    fn converts_png_to_jpg_with_its_prompts() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("comfy.png");
        png_with_chunks(&path, 4, 4, &[
            ("prompt", r#"{"3":{"inputs":{"text":"dog"},"class_type":"CLIPTextEncode"}}"#),
            ("workflow", r#"{"nodes":[]}"#),
        ]);
        let outcome = edit_picture(&path, Edit { target: Target::Jpeg, ..Edit::default() }).unwrap();
        assert!(outcome.converted);
        assert_eq!(outcome.path, dir.path().join("comfy.jpg"));
        assert!(!path.exists(), "the PNG went to the Recycle Bin");
        assert_eq!(image::image_dimensions(&outcome.path).unwrap(), (4, 4));
        // The prompts live in EXIF Make (workflow) and Model (prompt), as ComfyUI writes them.
        let bytes = std::fs::read(&outcome.path).unwrap();
        let data = exif::Reader::new().read_from_container(&mut Cursor::new(&bytes)).unwrap();
        let make = data.get_field(exif::Tag::Make, exif::In::PRIMARY)
            .map(|field| field.display_value().to_string()).unwrap_or_default();
        let model = data.get_field(exif::Tag::Model, exif::In::PRIMARY)
            .map(|field| field.display_value().to_string()).unwrap_or_default();
        assert!(make.contains("workflow"), "make: {make}");
        assert!(model.contains("prompt"), "model: {model}");
    }

    #[cfg(windows)]
    #[test]
    fn conversion_refuses_an_existing_target() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("taken.png");
        png_with_chunks(&path, 4, 4, &[]);
        std::fs::write(dir.path().join("taken.jpg"), b"already here").unwrap();
        let original = std::fs::read(&path).unwrap();
        let error = edit_picture(&path, Edit { target: Target::Jpeg, ..Edit::default() }).unwrap_err();
        assert!(error.contains("already exists"), "{error}");
        assert_eq!(std::fs::read(&path).unwrap(), original);
        assert_eq!(std::fs::read(dir.path().join("taken.jpg")).unwrap(), b"already here");
    }

    #[cfg(windows)]
    #[test]
    fn undo_takes_a_converted_file_away() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("back.png");
        png_with_chunks(&path, 4, 4, &[("prompt", "{}")]);
        let original = std::fs::read(&path).unwrap();
        let outcome = edit_picture(&path, Edit { target: Target::Jpeg, ..Edit::default() }).unwrap();
        assert!(outcome.path.exists());
        let restored = undo().unwrap().unwrap();
        assert_eq!(restored.path, path);
        assert_eq!(std::fs::read(&path).unwrap(), original);
        assert!(!outcome.path.exists(), "the converted file is gone");
    }

    #[cfg(windows)]
    #[test]
    fn undo_refuses_to_overwrite_a_file_at_the_converted_pictures_old_name() {
        let _serial = serial();
        let dir = folder();
        let path = dir.path().join("back.png");
        png_with_chunks(&path, 4, 4, &[]);
        let original = std::fs::read(&path).unwrap();
        let outcome = edit_picture(&path, Edit { target: Target::Jpeg, ..Edit::default() }).unwrap();
        assert!(outcome.converted);
        std::fs::write(&path, b"a new file").unwrap();
        let error = undo().unwrap_err();
        assert!(error.contains("is there again"), "{error}");
        assert_eq!(std::fs::read(&path).unwrap(), b"a new file", "the new file is untouched");
        assert!(outcome.path.exists(), "the converted file is untouched");
        // Free the name: undo restores the PNG and takes the converted file away.
        std::fs::remove_file(&path).unwrap();
        assert_eq!(undo().unwrap().unwrap().path, path);
        assert_eq!(std::fs::read(&path).unwrap(), original);
        assert!(!outcome.path.exists());
    }
}
