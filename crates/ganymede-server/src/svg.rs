//! SVG outputs as PNG, for `ganymede mcp`: MCP image content carries
//! raster formats only, and most chart libraries (Observable Plot,
//! Vega-Lite) draw SVG. The notebook keeps the SVG; only the tool reply
//! gets the PNG.

/// SVG sources larger than this aren't rasterized.
pub const MAX_SVG_BYTES: usize = 2 * 1024 * 1024;
#[cfg(feature = "svg")]
/// The longer side of the PNG, at most; larger drawings are scaled down.
pub const MAX_SIDE: u32 = 1600;

/// `svg` as PNG bytes, scaled to fit `MAX_SIDE`. `None` when the source
/// is too large, isn't SVG, draws nothing, or the crate was built without
/// the `svg` feature.
pub fn to_png(svg: &str) -> Option<Vec<u8>> {
    if svg.len() > MAX_SVG_BYTES {
        return None;
    }
    render(svg)
}

/// The system fonts, with every generic family resolving to an installed
/// one (see `fix_generic_families`).
#[cfg(feature = "svg")]
fn system_fonts() -> resvg::usvg::fontdb::Database {
    let mut db = resvg::usvg::fontdb::Database::new();
    db.load_system_fonts();
    fix_generic_families(&mut db);
    db
}

/// Points each generic family (`serif`, `sans-serif`, `monospace`,
/// `cursive`, `fantasy`) at an installed family when it names a missing one.
///
/// `load_system_fonts` walks every `<alias>` block in fontconfig's config and
/// each one overwrites the generic with that block's first entry, installed
/// or not, so the last alias block for a generic wins (not necessarily what
/// `fc-match` returns). On a host without that family, `sans-serif` may name
/// "DejaVu Sans" with no such face, and a `<text font-family="sans-serif">`
/// then matches no face and draws nothing. A generic that already resolves
/// is left alone; an empty database is a no-op.
///
/// The preference lists are fixed: fontdb doesn't expose fontconfig's alias
/// list, so the fix can't walk it for the next installed family.
#[cfg(feature = "svg")]
fn fix_generic_families(db: &mut resvg::usvg::fontdb::Database) {
    use resvg::usvg::fontdb::{Database, Family, Query};

    fn installed(db: &Database, name: &str) -> bool {
        db.query(&Query {
            families: &[Family::Name(name)],
            ..Query::default()
        })
        .is_some()
    }
    fn resolves(db: &Database, generic: Family) -> bool {
        db.query(&Query {
            families: &[generic],
            ..Query::default()
        })
        .is_some()
    }
    fn first_installed(db: &Database, names: &[&str]) -> Option<String> {
        names
            .iter()
            .find(|n| installed(db, n))
            .map(|n| n.to_string())
    }

    if db.is_empty() {
        return;
    }
    // Sans-serif first: it is the fallback for the others.
    if !resolves(db, Family::SansSerif) {
        let name = first_installed(
            db,
            &[
                "DejaVu Sans",
                "Liberation Sans",
                "Noto Sans",
                "Arial",
                "Helvetica",
                "Ubuntu",
                "Cantarell",
                "FreeSans",
                "Bitstream Vera Sans",
                "Roboto",
                "Nimbus Sans",
                "TeX Gyre Heros",
            ],
        )
        // No listed family: any face, preferring one that isn't monospaced
        // (ttf-parser isn't reachable without a new dependency, so there is
        // no check for a glyph).
        .or_else(|| {
            db.faces()
                .find(|f| !f.monospaced)
                .or_else(|| db.faces().next())
                .map(|f| f.families[0].0.clone())
        });
        if let Some(name) = name {
            db.set_sans_serif_family(name);
        }
    }
    let sans = db.family_name(&Family::SansSerif).to_string();
    if !resolves(db, Family::Serif) {
        let name = first_installed(
            db,
            &[
                "DejaVu Serif",
                "Liberation Serif",
                "Noto Serif",
                "Times New Roman",
                "Times",
                "FreeSerif",
                "Bitstream Vera Serif",
                "Nimbus Roman",
                "TeX Gyre Termes",
            ],
        )
        .unwrap_or_else(|| sans.clone());
        db.set_serif_family(name);
    }
    if !resolves(db, Family::Monospace) {
        let name = first_installed(
            db,
            &[
                "DejaVu Sans Mono",
                "Liberation Mono",
                "Noto Sans Mono",
                "Menlo",
                "Courier New",
                "FreeMono",
                "Bitstream Vera Sans Mono",
                "Nimbus Mono PS",
                "TeX Gyre Cursor",
            ],
        )
        // Any installed monospaced face before falling back to sans.
        .or_else(|| {
            db.faces()
                .find(|f| f.monospaced)
                .map(|f| f.families[0].0.clone())
        })
        .unwrap_or_else(|| sans.clone());
        db.set_monospace_family(name);
    }
    if !resolves(db, Family::Cursive) {
        db.set_cursive_family(sans.clone());
    }
    if !resolves(db, Family::Fantasy) {
        db.set_fantasy_family(sans);
    }
}

#[cfg(feature = "svg")]
fn render(svg: &str) -> Option<Vec<u8>> {
    use resvg::usvg;
    use std::sync::OnceLock;

    // Loading system fonts reads every font file once; keep the result.
    // Load here rather than through `FontdbResolver::system()`, whose lazy
    // load would poison for good if it panicked; a panic here leaves the
    // cell empty and the next SVG tries again.
    static FONTS: OnceLock<usvg::FontdbResolver> = OnceLock::new();
    render_with_font(
        svg,
        FONTS.get_or_init(|| {
            let db = system_fonts();
            usvg::FontdbResolver::new(move || db)
        }),
    )
}

/// `render` with `font` for text.
#[cfg(feature = "svg")]
fn render_with_font(svg: &str, font: &resvg::usvg::FontdbResolver) -> Option<Vec<u8>> {
    use resvg::usvg;
    let resolvers = usvg::Resolvers {
        // usvg reads any local file an `<image href>` names (`/dev/zero`
        // would never end, and other files would be drawn for the agent).
        // Images inside the SVG come only from `data:` URLs.
        image_href: usvg::ImageHrefResolver {
            resolve_data: usvg::ImageHrefResolver::default_data_resolver(),
            resolve_string: Box::new(|_, _, _| None),
        },
        font,
    };
    render_with(svg, &resolvers)
}

#[cfg(feature = "svg")]
fn render_with(svg: &str, resolvers: &resvg::usvg::Resolvers) -> Option<Vec<u8>> {
    use resvg::{tiny_skia, usvg};
    let tree = usvg::Tree::from_str(svg, &usvg::Options::default(), resolvers).ok()?;
    let size = tree.size();
    let longest = size.width().max(size.height());
    if !longest.is_finite() || longest <= 0.0 {
        return None;
    }
    let scale = (MAX_SIDE as f32 / longest).min(1.0);
    let width = ((size.width() * scale).ceil() as u32).max(1);
    let height = ((size.height() * scale).ceil() as u32).max(1);
    let mut pixmap = tiny_skia::Pixmap::new(width, height)?;
    // Charts often leave the background transparent, which most viewers
    // show as black or a checkerboard: paint it white, as a notebook does.
    pixmap.fill(tiny_skia::Color::WHITE);
    resvg::render(
        &tree,
        tiny_skia::Transform::from_scale(scale, scale),
        &mut pixmap.as_mut(),
    );
    pixmap.encode_png().ok()
}

#[cfg(not(feature = "svg"))]
fn render(_svg: &str) -> Option<Vec<u8>> {
    None
}

#[cfg(all(test, feature = "svg"))]
mod tests {
    use super::*;

    fn png_size(png: &[u8]) -> (u32, u32) {
        assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");
        let be = |b: &[u8]| u32::from_be_bytes([b[0], b[1], b[2], b[3]]);
        (be(&png[16..20]), be(&png[20..24]))
    }

    #[test]
    fn draws_an_svg_at_its_size() {
        let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80">
            <rect x="10" y="10" width="50" height="30" fill="steelblue"/></svg>"#;
        let png = to_png(svg).expect("a PNG");
        assert_eq!(png_size(&png), (120, 80));
    }

    #[test]
    fn scales_large_drawings_down() {
        let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" width="6400" height="3200"/>"#;
        let png = to_png(svg).expect("a PNG");
        assert_eq!(png_size(&png), (MAX_SIDE, MAX_SIDE / 2));
    }

    #[test]
    fn huge_sizes_stay_within_the_cap() {
        let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" width="1e9" height="10"/>"#;
        if let Some(png) = to_png(svg) {
            let (w, h) = png_size(&png);
            assert!(w <= MAX_SIDE && h >= 1, "{w}x{h}");
        }
    }

    #[test]
    fn reads_no_local_files() {
        let dir = std::env::temp_dir().join(format!("ganymede-svg-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let inner = dir.join("secret.svg");
        std::fs::write(
            &inner,
            r#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10">
                <rect width="10" height="10" fill="black"/></svg>"#,
        )
        .unwrap();
        let blank = |png: &[u8]| {
            let p = resvg::tiny_skia::Pixmap::decode_png(png).unwrap();
            p.pixels()
                .iter()
                .all(|c| c.red() == 255 && c.green() == 255 && c.blue() == 255)
        };
        for href in [inner.to_str().unwrap(), "/dev/zero"] {
            let svg = format!(
                r#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10">
                <image href="{href}" width="10" height="10"/></svg>"#
            );
            let png = to_png(&svg).expect("a PNG");
            assert!(blank(&png), "{href} was drawn");
        }
        // A `data:` image still draws.
        let data = format!(
            "data:image/svg+xml;base64,{}",
            base64::Engine::encode(
                &base64::engine::general_purpose::STANDARD,
                std::fs::read(&inner).unwrap()
            )
        );
        let svg = format!(
            r#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10">
            <image href="{data}" width="10" height="10"/></svg>"#
        );
        assert!(!blank(&to_png(&svg).unwrap()));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn draws_text_with_system_fonts() {
        let mut db = resvg::usvg::fontdb::Database::new();
        db.load_system_fonts();
        // Name an installed family, so this test doesn't depend on the
        // generic-family fix (tested separately).
        let Some(family) = db
            .faces()
            .map(|f| f.families[0].0.clone())
            .find(|name| name.contains("Sans"))
            .or_else(|| db.faces().next().map(|f| f.families[0].0.clone()))
        else {
            eprintln!("skipping: no system fonts on this host");
            return;
        };
        let svg = format!(
            r#"<svg xmlns="http://www.w3.org/2000/svg" width="200" height="60">
            <text x="5" y="45" font-size="40" font-family="{family}" fill="black">Hello</text></svg>"#
        );
        let png = to_png(&svg).expect("a PNG");
        let p = resvg::tiny_skia::Pixmap::decode_png(&png).unwrap();
        let ink = p.pixels().iter().filter(|c| c.red() < 128).count();
        assert!(ink > 50, "text in {family} drew {ink} dark pixels");
    }

    /// Renders `svg` as `render` does, with `db` for fonts.
    fn render_with_fonts(svg: &str, db: resvg::usvg::fontdb::Database) -> Vec<u8> {
        let font = resvg::usvg::FontdbResolver::new(move || db);
        render_with_font(svg, &font).expect("a PNG")
    }

    const SANS_TEXT: &str = r#"<svg xmlns="http://www.w3.org/2000/svg" width="200" height="60">
        <text x="5" y="45" font-size="40" font-family="sans-serif" fill="black">Hello</text></svg>"#;

    fn dark_pixels(png: &[u8]) -> usize {
        let p = resvg::tiny_skia::Pixmap::decode_png(png).unwrap();
        p.pixels().iter().filter(|c| c.red() < 128).count()
    }

    fn resolves(db: &resvg::usvg::fontdb::Database, generic: resvg::usvg::fontdb::Family) -> bool {
        db.query(&resvg::usvg::fontdb::Query {
            families: &[generic],
            ..Default::default()
        })
        .is_some()
    }

    // Setting the generics to a missing family gives the state fontdb builds
    // from a fonts.conf preferring one; the end-to-end test below drives the
    // real `FONTCONFIG_FILE` path in a child process.
    #[test]
    fn generic_families_naming_missing_fonts_get_installed_ones() {
        use resvg::usvg::fontdb::{Database, Family};
        let mut db = Database::new();
        db.load_system_fonts();
        if db.is_empty() {
            eprintln!("skipping: no system fonts on this host");
            return;
        }
        db.set_serif_family("No Such Family 1131");
        db.set_sans_serif_family("No Such Family 1131");
        db.set_monospace_family("No Such Family 1131");
        db.set_cursive_family("No Such Family 1131");
        db.set_fantasy_family("No Such Family 1131");
        let all = [
            Family::Serif,
            Family::SansSerif,
            Family::Monospace,
            Family::Cursive,
            Family::Fantasy,
        ];
        for generic in all {
            assert!(!resolves(&db, generic), "{generic:?} starts missing");
        }
        fix_generic_families(&mut db);
        for generic in all {
            assert!(resolves(&db, generic), "{generic:?} resolves");
        }
        let ink = dark_pixels(&render_with_fonts(SANS_TEXT, db));
        assert!(ink > 50, "sans-serif text drew {ink} dark pixels");
    }

    /// A database of faces borrowed from one real system font file but named
    /// as the given `(family, monospaced)` pairs, in order, none on any
    /// preference list. `None` (skip) when the host has no font file.
    fn unlisted_faces(faces: &[(&str, bool)]) -> Option<resvg::usvg::fontdb::Database> {
        use resvg::usvg::fontdb::{Database, Language, Source};
        let mut all = Database::new();
        all.load_system_fonts();
        let Some(template) = all
            .faces()
            .find(|f| matches!(f.source, Source::File(_)))
            .cloned()
        else {
            eprintln!("skipping: no system font files on this host");
            return None;
        };
        let mut db = Database::new();
        for (name, monospaced) in faces {
            let mut info = template.clone();
            info.families = vec![(name.to_string(), Language::English_UnitedStates)];
            info.monospaced = *monospaced;
            db.push_face_info(info);
        }
        Some(db)
    }

    #[test]
    fn unlisted_faces_prefer_a_proportional_sans_and_a_monospaced_mono() {
        use resvg::usvg::fontdb::Family;
        // The monospaced face comes first: sans-serif must skip it.
        let Some(mut db) =
            unlisted_faces(&[("Unlisted Mono 1131", true), ("Unlisted Sans 1131", false)])
        else {
            return;
        };
        db.set_sans_serif_family("No Such Family 1131");
        db.set_serif_family("No Such Family 1131");
        db.set_monospace_family("No Such Family 1131");
        fix_generic_families(&mut db);
        assert_eq!(db.family_name(&Family::SansSerif), "Unlisted Sans 1131");
        assert_eq!(db.family_name(&Family::Monospace), "Unlisted Mono 1131");
        assert_eq!(db.family_name(&Family::Serif), "Unlisted Sans 1131");
    }

    #[test]
    fn only_unlisted_proportional_faces_monospace_falls_back_to_sans() {
        use resvg::usvg::fontdb::Family;
        let Some(mut db) = unlisted_faces(&[
            ("Unlisted Sans 1131", false),
            ("Unlisted Other 1131", false),
        ]) else {
            return;
        };
        db.set_sans_serif_family("No Such Family 1131");
        db.set_serif_family("No Such Family 1131");
        db.set_monospace_family("No Such Family 1131");
        fix_generic_families(&mut db);
        assert_eq!(db.family_name(&Family::SansSerif), "Unlisted Sans 1131");
        assert_eq!(db.family_name(&Family::Monospace), "Unlisted Sans 1131");
        assert!(resolves(&db, Family::Monospace));
    }

    #[test]
    fn only_unlisted_monospaced_faces_sans_serif_takes_one_anyway() {
        use resvg::usvg::fontdb::Family;
        let Some(mut db) = unlisted_faces(&[("Unlisted Mono 1131", true)]) else {
            return;
        };
        db.set_sans_serif_family("No Such Family 1131");
        db.set_serif_family("No Such Family 1131");
        db.set_monospace_family("No Such Family 1131");
        fix_generic_families(&mut db);
        for generic in [Family::SansSerif, Family::Serif, Family::Monospace] {
            assert_eq!(db.family_name(&generic), "Unlisted Mono 1131");
            assert!(resolves(&db, generic));
        }
    }

    #[test]
    fn generic_family_that_resolves_is_left_alone() {
        use resvg::usvg::fontdb::{Database, Family};
        let mut db = Database::new();
        db.load_system_fonts();
        let Some(name) = db.faces().next().map(|f| f.families[0].0.clone()) else {
            eprintln!("skipping: no system fonts on this host");
            return;
        };
        db.set_sans_serif_family(name.clone());
        fix_generic_families(&mut db);
        assert_eq!(db.family_name(&Family::SansSerif), name);
    }

    #[test]
    fn fixing_an_empty_database_changes_no_names() {
        use resvg::usvg::fontdb::{Database, Family};
        let generics = [
            Family::Serif,
            Family::SansSerif,
            Family::Monospace,
            Family::Cursive,
            Family::Fantasy,
        ];
        let mut db = Database::new();
        let before: Vec<String> = generics
            .iter()
            .map(|g| db.family_name(g).to_string())
            .collect();
        fix_generic_families(&mut db);
        let after: Vec<String> = generics
            .iter()
            .map(|g| db.family_name(g).to_string())
            .collect();
        assert_eq!(before, after);
    }

    /// Runs `to_png` in a child process whose `FONTCONFIG_FILE` prefers a
    /// missing family for `sans-serif` and `serif`: the real path
    /// `system_fonts` takes. A child because env vars are process-global and
    /// the `FONTS` cell loads once.
    #[cfg(target_os = "linux")]
    #[test]
    fn to_png_draws_sans_serif_when_fontconfig_prefers_a_missing_family() {
        let mut dirs: Vec<std::path::PathBuf> =
            vec!["/usr/share/fonts".into(), "/usr/local/share/fonts".into()];
        if let Some(home) = std::env::var_os("HOME") {
            dirs.push(std::path::Path::new(&home).join(".fonts"));
        }
        dirs.retain(|d| d.is_dir());
        if dirs.is_empty() {
            eprintln!("skipping: no system font directories on this host");
            return;
        }
        // Empty directories would draw nothing in the child, failing for
        // the wrong reason.
        let mut fonts = resvg::usvg::fontdb::Database::new();
        for d in &dirs {
            fonts.load_fonts_dir(d);
        }
        if fonts.is_empty() {
            eprintln!("skipping: the font directories hold no fonts");
            return;
        }
        let dir = std::env::temp_dir().join(format!("ganymede-fc-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let conf = dir.join("fonts.conf");
        let mut xml = String::from(
            "<?xml version=\"1.0\"?>\n<!DOCTYPE fontconfig SYSTEM \"fonts.dtd\">\n<fontconfig>\n",
        );
        for d in &dirs {
            let path = d
                .display()
                .to_string()
                .replace('&', "&amp;")
                .replace('<', "&lt;")
                .replace('>', "&gt;")
                .replace('"', "&quot;");
            xml.push_str(&format!("<dir>{path}</dir>\n"));
        }
        for generic in ["sans-serif", "serif"] {
            xml.push_str(&format!(
                "<alias><family>{generic}</family><prefer><family>No Such Family 1131</family></prefer></alias>\n"
            ));
        }
        xml.push_str("</fontconfig>\n");
        std::fs::write(&conf, xml).unwrap();

        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "svg::tests::fontconfig_child_draws_sans_serif",
                "--include-ignored",
                "--nocapture",
            ])
            .env("FONTCONFIG_FILE", &conf)
            .output()
            .expect("run the test binary");
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            out.status.success(),
            "child failed\nstdout:\n{stdout}\nstderr:\n{stderr}"
        );
        assert!(
            stdout.contains("1 passed"),
            "child ran no test\nstdout:\n{stdout}\nstderr:\n{stderr}"
        );
    }

    /// The child of the test above; run alone it uses the host's fontconfig.
    #[cfg(target_os = "linux")]
    #[test]
    #[ignore = "run by to_png_draws_sans_serif_when_fontconfig_prefers_a_missing_family"]
    fn fontconfig_child_draws_sans_serif() {
        let png = to_png(SANS_TEXT).expect("a PNG");
        let ink = dark_pixels(&png);
        assert!(ink > 50, "sans-serif text drew {ink} dark pixels");
    }

    #[test]
    fn refuses_what_it_cannot_draw() {
        assert_eq!(to_png("not svg"), None);
        assert_eq!(to_png("<svg"), None);
        let big = format!(
            r#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><!--{}--></svg>"#,
            "x".repeat(MAX_SVG_BYTES)
        );
        assert_eq!(to_png(&big), None);
    }
}
