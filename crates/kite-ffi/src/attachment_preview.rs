use resvg::{tiny_skia, usvg};
use std::sync::LazyLock;

pub(crate) const MAX_ATTACHMENT_BYTES: usize = 25 * 1024 * 1024;
const MAX_PREVIEW_EDGE: u32 = 4096;

static FONTS: LazyLock<usvg::FontdbResolver> = LazyLock::new(|| {
    usvg::FontdbResolver::new(|| {
        let mut fonts = usvg::fontdb::Database::new();
        fonts.load_system_fonts();
        if cfg!(target_os = "android") {
            fonts.load_fonts_dir("/system/fonts");
            fonts.set_sans_serif_family("Roboto");
            fonts.set_serif_family("Noto Serif");
            fonts.set_monospace_family("Droid Sans Mono");
        }
        fonts
    })
});

/// Draw an SVG attachment into a bounded PNG using only the supplied bytes and system fonts.
#[uniffi::export]
pub fn render_attachment_svg(bytes: Vec<u8>, max_pixels: u32) -> Option<Vec<u8>> {
    std::panic::catch_unwind(|| render_svg(&bytes, max_pixels))
        .ok()
        .flatten()
}

pub(crate) fn render_svg(bytes: &[u8], max_pixels: u32) -> Option<Vec<u8>> {
    if bytes.len() > MAX_ATTACHMENT_BYTES || max_pixels == 0 {
        return None;
    }
    let edge = max_pixels.min(MAX_PREVIEW_EDGE);
    let options = usvg::Options {
        font_family: if cfg!(target_os = "android") {
            "Roboto"
        } else {
            "Arial"
        }
        .into(),
        ..usvg::Options::default()
    };
    let resolvers = usvg::Resolvers {
        image_href: usvg::ImageHrefResolver {
            // The library otherwise treats href strings as local file paths.
            resolve_string: Box::new(|_, _, _| None),
            resolve_data: Box::new(|_, data, _, _| {
                use imagesize::ImageType;
                use usvg::ImageKind;

                let size = imagesize::blob_size(&data).ok()?;
                if size.width.max(size.height) > MAX_PREVIEW_EDGE as usize {
                    return None;
                }
                match imagesize::image_type(&data).ok()? {
                    ImageType::Png => Some(ImageKind::PNG(data)),
                    ImageType::Jpeg => Some(ImageKind::JPEG(data)),
                    ImageType::Gif => Some(ImageKind::GIF(data)),
                    ImageType::Webp => Some(ImageKind::WEBP(data)),
                    _ => None,
                }
            }),
        },
        font: &*FONTS,
    };
    let svg = usvg::Tree::from_data(bytes, &options, &resolvers).ok()?;
    let width = f64::from(svg.size().width());
    let height = f64::from(svg.size().height());
    let scale = f64::from(edge) / width.max(height);
    let transform = tiny_skia::Transform::from_scale(scale as f32, scale as f32);
    if !transform.is_valid() {
        return None;
    }
    let mut pixmap = tiny_skia::Pixmap::new(
        (width * scale).round().clamp(1.0, f64::from(edge)) as u32,
        (height * scale).round().clamp(1.0, f64::from(edge)) as u32,
    )?;
    resvg::render(&svg, transform, &mut pixmap.as_mut());
    pixmap.encode_png().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_svg_viewbox_with_css_and_preserves_transparency() {
        let svg = br#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 24">
            <style>.shape { fill: #c83c28 }</style>
            <path class="shape" d="M0 0h24v24H0z"/>
        </svg>"#;
        let png = render_svg(svg, 96).unwrap();
        let image = tiny_skia::Pixmap::decode_png(&png).unwrap();
        assert_eq!((image.width(), image.height()), (96, 48));
        let paint = image.pixel(20, 20).unwrap();
        assert_eq!((paint.red(), paint.green(), paint.blue()), (200, 60, 40));
        assert_eq!(image.pixel(70, 20).unwrap().alpha(), 0);
        assert!(render_svg(b"<svg>broken", 96).is_none());
        assert!(render_svg(svg, 0).is_none());
    }

    #[test]
    fn draws_inline_raster_data_without_opening_attachment_references() {
        use base64::{Engine, engine::general_purpose::STANDARD};

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("off-document.png");
        let mut image = tiny_skia::Pixmap::new(2, 2).unwrap();
        image.fill(tiny_skia::Color::WHITE);
        let png = image.encode_png().unwrap();
        std::fs::write(&path, &png).unwrap();
        let svg = format!(
            r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 8">
                <image href="{}" width="8" height="8"/>
                <image href="data:image/png;base64,{}" x="8" width="8" height="8"/>
            </svg>"#,
            path.display(),
            STANDARD.encode(png)
        );
        let result =
            tiny_skia::Pixmap::decode_png(&render_svg(svg.as_bytes(), 16).unwrap()).unwrap();
        assert_eq!(result.pixel(4, 4).unwrap().alpha(), 0);
        assert_eq!(result.pixel(12, 4).unwrap().alpha(), 255);
    }
}
