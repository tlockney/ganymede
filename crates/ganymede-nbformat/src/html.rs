//! Exporting a notebook as one self-contained HTML page to read and share:
//! nbconvert's `html` format, with its own design rather than nbconvert's
//! templates.
//!
//! The page holds the notebook's content and nothing else: cell sources
//! and outputs, never cell or notebook metadata beyond the kernel's
//! display name and, for a journal, who kept it. It makes no network
//! requests and runs no script from the notebook:
//!
//! - Markdown is rendered with raw HTML escaped, links limited to
//!   `http`, `https`, `mailto` and relative targets, and images limited
//!   to the notebook's own (`data:` URIs, attachments); any other image
//!   becomes a link.
//! - SVG and bitmap outputs go in as `<img>` with a `data:` URI, so an
//!   SVG's scripts don't run.
//! - `text/html` outputs go in `<iframe sandbox srcdoc>` frames without
//!   `allow-scripts`. The page's one script sizes those frames.
//! - Table output (`application/vnd.dataresource+json`, from cdp-kernel's
//!   `jupyter.table` and `jupyter.sql`) is drawn from its JSON rows as a
//!   plain HTML table, every value escaped.
//! - Outputs that need JavaScript to show (Vega-Lite, widgets) fall back
//!   to another entry in their bundle, or to a short note.
//!
//! [`HtmlOptions::redact`] replaces text the caller knows to be private,
//! such as the server's root directory, wherever it appears.
//!
//! With [`HtmlOptions::download`], the page also carries a copy of the
//! notebook, inert JSON in a `<script type="application/json">`, and a
//! button that saves it. The copy keeps to the page's rules: the same
//! redactions, applied to every text in it but base64 images, and no
//! metadata beyond the kernel, `metadata.ganymede.journal = true` when
//! set, a raw cell's format, an agent cell's `by` and `mode`, and
//! outputs' display hints (width, height and the like). Recorded parameters
//! are left out. Outputs keep every entry of their bundles, also ones the
//! page doesn't show.

use crate::export::decode_base64;
use crate::highlight::highlight;
use crate::{Cell, Export, MimeBundle, Notebook, Output};
use base64::Engine as _;
use pulldown_cmark::{CodeBlockKind, CowStr, Event, HeadingLevel, Options, Parser, Tag, TagEnd};
use serde_json::{json, Map, Value};
use std::borrow::Cow;
use std::collections::{BTreeSet, HashSet};

/// How code cells show in the page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CodeMode {
    /// Each cell's code above its output.
    Shown,
    /// Each cell's code folded above its output, opened with a click.
    #[default]
    Folded,
    /// No code; code cells without output are left out.
    Hidden,
}

impl CodeMode {
    /// The name `--code` and the server's `code` option take.
    pub fn name(self) -> &'static str {
        match self {
            CodeMode::Shown => "shown",
            CodeMode::Folded => "folded",
            CodeMode::Hidden => "hidden",
        }
    }
}

impl std::str::FromStr for CodeMode {
    type Err = String;

    /// Any case, so `Hidden` works wherever a mode is taken.
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.to_ascii_lowercase().as_str() {
            "shown" => Ok(CodeMode::Shown),
            "folded" => Ok(CodeMode::Folded),
            "hidden" => Ok(CodeMode::Hidden),
            _ => Err(format!("code must be shown, folded or hidden, not {s:?}")),
        }
    }
}

/// How a page [`to_html`] made begins its generator tag, so a tool can
/// tell such a page from another HTML file before replacing it.
pub const HTML_GENERATOR_MARK: &str = "<meta name=\"generator\" content=\"Ganymede ";

/// Options for [`to_html`].
#[derive(Debug, Clone, Default)]
pub struct HtmlOptions {
    pub code: CodeMode,
    /// A line under the title, such as the date it was published.
    pub byline: Option<String>,
    /// `(text, replacement)` pairs: every occurrence of `text` in the
    /// notebook's sources and outputs is replaced before it goes in the
    /// page. Longer texts are replaced first, so a path under the home
    /// directory is matched before the home directory. Empty texts are
    /// ignored.
    pub redact: Vec<(String, String)>,
    /// Put a copy of the notebook in the page, with a button that saves
    /// it as `<name>.ipynb` (see the module notes for what the copy
    /// leaves out).
    pub download: bool,
}

/// The notebook as one HTML page. `name` is the notebook's file name
/// without `.ipynb`, the title when the notebook has no `# ` heading at
/// the top.
pub fn to_html(nb: &Notebook, name: &str, opts: &HtmlOptions) -> Export {
    let mut page = Page::new(nb, opts);
    let title = page.body(nb, name);
    let body = page.finish(nb, &title, name);
    Export {
        body,
        extension: ".html".to_owned(),
        mimetype: "text/html".to_owned(),
        resources: Vec::new(),
        skipped: page.skipped,
    }
}

/// Table output: Table Schema fields and JSON rows (ganymede#747).
const TABLE_MIME: &str = "application/vnd.dataresource+json";
/// Rows of a table output the page shows; the rest stay in the notebook.
const TABLE_ROWS: usize = 100;
/// Longest value a published table cell shows, in characters.
const TABLE_CELL: usize = 1000;
/// Values longer than this wrap in a block of bounded width.
const TABLE_WRAP: usize = 48;

/// Output MIME types in the order the page prefers them. Unlike the
/// Markdown export, images come before HTML: an image shows the same in
/// every reader and needs no frame.
const PRIORITY: &[&str] = &[
    "image/svg+xml",
    "image/png",
    "image/jpeg",
    "image/gif",
    "image/webp",
    "text/html",
    "text/markdown",
    "text/latex",
    "text/plain",
];

struct Page<'a> {
    opts: &'a HtmlOptions,
    /// Redactions, longest first.
    redact: Vec<(&'a str, &'a str)>,
    /// Whether any cell carries agent provenance: then cells without it
    /// were written by a person, and are marked.
    journal: bool,
    /// Whether the page marks any cell as a person's.
    person: bool,
    language: String,
    out: String,
    toc: Vec<(String, String)>,
    slugs: HashSet<String>,
    skipped: Vec<String>,
}

impl<'a> Page<'a> {
    fn new(nb: &Notebook, opts: &'a HtmlOptions) -> Self {
        let mut redact: Vec<(&str, &str)> = opts
            .redact
            .iter()
            .filter(|(t, _)| !is_root_like(t))
            .map(|(t, r)| (t.as_str(), r.as_str()))
            .collect();
        redact.sort_by_key(|(t, _)| std::cmp::Reverse(t.len()));
        let language = nb
            .metadata
            .get("language_info")
            .and_then(|li| li.get("name"))
            .or_else(|| {
                nb.metadata
                    .get("kernelspec")
                    .and_then(|k| k.get("language"))
            })
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_owned();
        Page {
            opts,
            redact,
            journal: nb.cells.iter().any(|c| agent(c).is_some()),
            person: false,
            language,
            out: String::new(),
            toc: Vec::new(),
            slugs: HashSet::new(),
            skipped: Vec::new(),
        }
    }

    /// Text with the redactions applied.
    fn r<'s>(&self, s: &'s str) -> Cow<'s, str> {
        let mut out = Cow::Borrowed(s);
        for (text, with) in &self.redact {
            if out.contains(text) {
                out = Cow::Owned(replace_bounded(&out, text, with));
            }
        }
        out
    }

    /// Renders the cells into `out` and returns the page title.
    fn body(&mut self, nb: &Notebook, name: &str) -> String {
        let mut title = None;
        for (index, cell) in nb.cells.iter().enumerate() {
            match cell {
                Cell::Markdown(c) => {
                    let mut source = self.r(c.source.as_str()).into_owned();
                    if title.is_none() && index == 0 {
                        if let Some((t, rest)) = split_title(&source) {
                            title = Some(t);
                            source = rest;
                        }
                    }
                    for (file, bundle) in c.attachments.iter().flatten() {
                        if let Some(uri) = self.attachment_uri(index, file, bundle) {
                            source = crate::replace_attachment_refs(&source, file, &uri);
                        }
                    }
                    if source.trim().is_empty() {
                        continue;
                    }
                    let html = self.markdown(&source, true);
                    // The title cell's rest is the notebook's own lead,
                    // whoever made the cell.
                    let class = if index == 0 && title.is_some() {
                        "cell note".to_owned()
                    } else {
                        self.cell_class("note", cell)
                    };
                    self.out
                        .push_str(&format!("<section class=\"{class}\">{html}</section>\n"));
                }
                Cell::Raw(c) => {
                    let mime = raw_mimetype(&c.metadata);
                    let source = self.r(c.source.as_str()).into_owned();
                    if source.trim().is_empty() {
                        continue;
                    }
                    let html = match mime.as_str() {
                        "text/markdown" => self.markdown(&source, true),
                        "text/html" => frame(&source),
                        "" | "text/plain" => pre("raw", &source),
                        _ => continue,
                    };
                    let class = self.cell_class("note", cell);
                    self.out
                        .push_str(&format!("<section class=\"{class}\">{html}</section>\n"));
                }
                Cell::Code(c) => {
                    let source = self.r(c.source.as_str()).into_owned();
                    let mut outputs = String::new();
                    for (o, output) in c.outputs.iter().enumerate() {
                        outputs.push_str(&self.output(index, o, output));
                    }
                    let code = source.trim_end_matches(['\n', '\r']);
                    let has_code = !code.trim().is_empty();
                    let code_html = match (self.opts.code, has_code) {
                        (_, false) | (CodeMode::Hidden, _) => String::new(),
                        (CodeMode::Shown, true) => self.code(code),
                        (CodeMode::Folded, true) => format!(
                            "<details class=\"code\"><summary>{}</summary>{}</details>",
                            esc(&self.code_label()),
                            self.code(code)
                        ),
                    };
                    if code_html.is_empty() && outputs.is_empty() {
                        continue;
                    }
                    let class = self.cell_class("run", cell);
                    self.out.push_str(&format!(
                        "<section class=\"{class}\">{code_html}{}</section>\n",
                        if outputs.is_empty() {
                            String::new()
                        } else {
                            format!("<div class=\"outputs\">{outputs}</div>")
                        }
                    ));
                }
                Cell::Unknown(_) => {}
            }
        }
        title.unwrap_or_else(|| self.r(name).into_owned())
    }

    fn code_label(&self) -> String {
        if self.language.is_empty() {
            "Code".to_owned()
        } else {
            format!("Code · {}", language_label(&self.language))
        }
    }

    fn code(&self, code: &str) -> String {
        format!(
            "<pre class=\"source\"><code>{}</code></pre>",
            highlight(code, &self.language)
        )
    }

    /// `cell <kind>`, plus `by-person` for a journal cell a person wrote
    /// and `recorded` for a step that ran outside the kernel.
    fn cell_class(&mut self, kind: &str, cell: &Cell) -> String {
        let mut class = format!("cell {kind}");
        match agent(cell) {
            Some(a) if a.get("mode").and_then(Value::as_str) == Some("recorded") => {
                class.push_str(" recorded")
            }
            Some(_) => {}
            None if self.journal => {
                self.person = true;
                class.push_str(" by-person")
            }
            None => {}
        }
        class
    }

    /// An attachment's first image entry as a `data:` URI.
    fn attachment_uri(&mut self, cell: usize, file: &str, bundle: &MimeBundle) -> Option<String> {
        bundle.iter().find_map(|(mime, value)| {
            let text = value.as_str()?;
            match mime.as_str() {
                "image/svg+xml" => Some(svg_uri(&self.r(text))),
                m if is_bitmap(m) => match decode_base64(text) {
                    Some(bytes) => Some(bitmap_uri(m, &bytes)),
                    None => {
                        self.skipped
                            .push(format!("cell {cell}, attachment {file}: {m}"));
                        None
                    }
                },
                _ => None,
            }
        })
    }

    fn output(&mut self, cell: usize, index: usize, output: &Output) -> String {
        let data = match output {
            Output::Stream(s) => {
                let text = crate::overwrite_returns(&crate::strip_ansi(s.text.as_str()));
                let text = self.r(text.trim_end()).into_owned();
                if text.trim().is_empty() {
                    return String::new();
                }
                let class = if s.name == "stderr" {
                    "stream stderr"
                } else {
                    "stream"
                };
                return pre(class, &text);
            }
            Output::Error(e) => {
                let lines: Vec<String> = e.traceback.iter().map(|l| crate::strip_ansi(l)).collect();
                let text = if lines.is_empty() {
                    format!("{}: {}", e.ename, e.evalue)
                } else {
                    lines.join("\n")
                };
                let text = self.r(text.trim_end()).into_owned();
                return pre("error", &text);
            }
            Output::DisplayData(d) => &d.data,
            Output::ExecuteResult(r) => &r.data,
            Output::Unknown(_) => return String::new(),
        };
        if let Some(table) = data.get(TABLE_MIME).and_then(|v| self.table(v)) {
            return table;
        }
        let alt = data
            .get_str("text/plain")
            .map(|t| self.r(t.trim()).into_owned())
            .filter(|t| !t.is_empty() && t.chars().count() <= 200)
            .unwrap_or_else(|| "Output image".to_owned());
        for mime in PRIORITY {
            let Some(value) = data.get_str(mime) else {
                continue;
            };
            match *mime {
                "image/svg+xml" => {
                    return figure(&svg_uri(&self.r(value)), &alt);
                }
                m if is_bitmap(m) => match decode_base64(value) {
                    Some(bytes) => return figure(&bitmap_uri(m, &bytes), &alt),
                    None => {
                        self.skipped
                            .push(format!("cell {cell}, output {index}: {m}"));
                        continue;
                    }
                },
                "text/html" => {
                    let html = self.r(value);
                    if html.trim().is_empty() {
                        return String::new();
                    }
                    return format!("<div class=\"html\">{}</div>", frame(&html));
                }
                "text/markdown" => {
                    let md = self.r(value).into_owned();
                    if md.trim().is_empty() {
                        return String::new();
                    }
                    return format!(
                        "<div class=\"rendered\">{}</div>",
                        self.markdown(&md, false)
                    );
                }
                _ => {
                    let text = self.r(&crate::strip_ansi(value)).trim_end().to_owned();
                    if text.trim().is_empty() {
                        return String::new();
                    }
                    return pre("text", &text);
                }
            }
        }
        // Nothing the page can show without running the output's code.
        let kinds: BTreeSet<&str> = data.iter().map(|(m, _)| m.as_str()).collect();
        if kinds.is_empty() {
            return String::new();
        }
        let kinds: Vec<&str> = kinds.into_iter().collect();
        format!(
            "<p class=\"left-out\">An interactive output ({}) is left out: it needs the notebook to show.</p>",
            esc(&kinds.join(", "))
        )
    }

    /// A table output as an HTML table: its first [`TABLE_ROWS`] rows,
    /// each column's type under its name, and how many rows there are.
    /// `None` when the entry isn't a table, so the bundle's other entries
    /// show instead.
    fn table(&self, resource: &Value) -> Option<String> {
        let fields = resource.get("schema")?.get("fields")?.as_array()?;
        let rows = resource.get("data")?.as_array()?;
        let fields: Vec<(String, String)> = fields
            .iter()
            .map(|f| {
                // pandas writes labels as they are, so a column may be
                // named 0; its rows then key it "0".
                let name = match f.get("name") {
                    Some(Value::String(s)) => s.clone(),
                    None | Some(Value::Null) => String::new(),
                    Some(v) => v.to_string(),
                };
                let kind = f.get("type").and_then(Value::as_str).unwrap_or_default();
                (name, kind.to_owned())
            })
            .collect();
        if fields.is_empty() {
            return None;
        }
        let numeric = |kind: &str| matches!(kind, "integer" | "number");
        let extra = resource.get("ganymede");
        // Only cdp-kernel says how many rows the source has; pandas embeds
        // up to its max_rows and doesn't.
        let total = extra
            .and_then(|g| g.get("rows"))
            .and_then(Value::as_u64)
            .map(|n| (n as usize).max(rows.len()));
        let mut html = String::from("<div class=\"table\"><div class=\"table-scroll\"><table>");
        if let Some(title) = extra.and_then(|g| g.get("title")).and_then(Value::as_str) {
            html.push_str(&format!("<caption>{}</caption>", esc(&self.r(title))));
        }
        html.push_str("<thead><tr>");
        for (name, kind) in &fields {
            let class = if numeric(kind) { " class=\"num\"" } else { "" };
            html.push_str(&format!("<th{class}>{}", esc(&self.r(name))));
            if !kind.is_empty() {
                html.push_str(&format!("<span class=\"type\">{}</span>", esc(kind)));
            }
            html.push_str("</th>");
        }
        html.push_str("</tr></thead><tbody>");
        for row in rows.iter().take(TABLE_ROWS) {
            html.push_str("<tr>");
            for (i, (name, kind)) in fields.iter().enumerate() {
                let value = match row {
                    Value::Array(cells) => cells.get(i),
                    Value::Object(cells) => cells.get(name),
                    _ => None,
                };
                let (text, null) = match value {
                    None => (String::new(), false),
                    Some(Value::Null) => ("null".to_owned(), true),
                    Some(Value::String(s)) => (s.clone(), false),
                    Some(v) => (v.to_string(), false),
                };
                let mut classes = Vec::new();
                if numeric(kind) {
                    classes.push("num");
                }
                if null {
                    classes.push("null");
                }
                let class = if classes.is_empty() {
                    String::new()
                } else {
                    format!(" class=\"{}\"", classes.join(" "))
                };
                let mut text = self.r(&text).into_owned();
                if text.chars().nth(TABLE_CELL).is_some() {
                    let (cut, _) = text.char_indices().nth(TABLE_CELL - 1).unwrap_or_default();
                    text.truncate(cut);
                    text.push('…');
                }
                // A long value wraps inside a block, since a cell's own
                // max-width isn't reliable; short ones keep the column wide.
                if text.chars().count() > TABLE_WRAP {
                    html.push_str(&format!(
                        "<td{class}><div class=\"wrap\">{}</div></td>",
                        esc(&text)
                    ));
                } else {
                    html.push_str(&format!("<td{class}>{}</td>", esc(&text)));
                }
            }
            html.push_str("</tr>");
        }
        html.push_str("</tbody></table></div>");
        let shown = rows.len().min(TABLE_ROWS);
        let count = |n: usize| {
            let digits = n.to_string();
            let mut out = String::new();
            for (i, c) in digits.chars().enumerate() {
                if i > 0 && (digits.len() - i).is_multiple_of(3) {
                    out.push(',');
                }
                out.push(c);
            }
            out
        };
        let rows_word = |n: usize| if n == 1 { "row" } else { "rows" };
        let note = match total {
            Some(total) if total > shown => format!("{} of {} rows", count(shown), count(total)),
            Some(total) => format!("{} {}", count(total), rows_word(total)),
            None if rows.len() > shown => {
                format!("{} of {} rows embedded", count(shown), count(rows.len()))
            }
            None => format!("{} {} embedded", count(shown), rows_word(shown)),
        };
        html.push_str(&format!("<p class=\"table-rows\">{note}</p></div>"));
        Some(html)
    }

    /// Markdown as HTML: raw HTML escaped, links and images checked, and,
    /// for cells (`sections`), headings given ids and listed in the
    /// contents. Headings start at `<h2>`, under the page title.
    fn markdown(&mut self, source: &str, sections: bool) -> String {
        let options = Options::ENABLE_TABLES
            | Options::ENABLE_STRIKETHROUGH
            | Options::ENABLE_TASKLISTS
            | Options::ENABLE_MATH;
        let source = escape_currency_math(source, options);
        let mut events: Vec<Event> = Vec::new();
        // For each open image: whether it was turned into a link.
        let mut images: Vec<bool> = Vec::new();
        let mut heading: Option<(usize, String)> = None;
        // An open code block: its fence's language and its text so far.
        let mut block: Option<(String, String)> = None;
        for event in Parser::new_ext(&source, options) {
            match (&mut block, &event) {
                (None, Event::Start(Tag::CodeBlock(kind))) => {
                    let lang = match kind {
                        CodeBlockKind::Fenced(info) => info.to_string(),
                        CodeBlockKind::Indented => String::new(),
                    };
                    block = Some((lang, String::new()));
                    continue;
                }
                (Some((_, text)), Event::Text(t)) => {
                    text.push_str(t);
                    continue;
                }
                (Some(_), Event::End(TagEnd::CodeBlock)) => {
                    let (lang, text) = block.take().unwrap_or_default();
                    // The fence's first word as pulldown-cmark gives it.
                    let class = match lang.split_whitespace().next() {
                        Some(l) => format!(" class=\"language-{}\"", esc(l)),
                        None => String::new(),
                    };
                    events.push(Event::Html(CowStr::from(format!(
                        "<pre><code{class}>{}</code></pre>\n",
                        highlight(&text, &lang)
                    ))));
                    continue;
                }
                _ => {}
            }
            let event = match event {
                // The page can't typeset TeX (no network), so it keeps
                // the source intact as code.
                Event::InlineMath(m) => Event::Code(m),
                Event::DisplayMath(m) => Event::InlineHtml(CowStr::from(format!(
                    "<code class=\"math\">{}</code>",
                    esc(&m)
                ))),
                Event::Html(h) | Event::InlineHtml(h) => match inline_img(&h) {
                    Some(img) => Event::InlineHtml(CowStr::from(img)),
                    None => Event::Text(h),
                },
                Event::Start(Tag::Image {
                    link_type,
                    dest_url,
                    title,
                    id,
                }) => {
                    if is_inline_image(&dest_url) {
                        images.push(false);
                        Event::Start(Tag::Image {
                            link_type,
                            dest_url,
                            title,
                            id,
                        })
                    } else {
                        images.push(true);
                        Event::Start(Tag::Link {
                            link_type,
                            dest_url: safe_link(dest_url),
                            title,
                            id,
                        })
                    }
                }
                Event::End(TagEnd::Image) => {
                    if images.pop().unwrap_or(false) {
                        Event::End(TagEnd::Link)
                    } else {
                        Event::End(TagEnd::Image)
                    }
                }
                Event::Start(Tag::Link {
                    link_type,
                    dest_url,
                    title,
                    id,
                }) => Event::Start(Tag::Link {
                    link_type,
                    dest_url: safe_link(dest_url),
                    title,
                    id,
                }),
                Event::Start(Tag::Heading { level, .. }) => {
                    heading = Some((events.len(), String::new()));
                    Event::Start(Tag::Heading {
                        level: level.max(HeadingLevel::H2),
                        id: None,
                        classes: Vec::new(),
                        attrs: Vec::new(),
                    })
                }
                Event::End(TagEnd::Heading(level)) => {
                    if let Some((at, text)) = heading.take() {
                        let level = level.max(HeadingLevel::H2);
                        if sections {
                            let slug = self.slug(&text);
                            if level == HeadingLevel::H2 {
                                self.toc.push((slug.clone(), text.trim().to_owned()));
                            }
                            events[at] = Event::Start(Tag::Heading {
                                level,
                                id: Some(CowStr::from(slug)),
                                classes: Vec::new(),
                                attrs: Vec::new(),
                            });
                        }
                        Event::End(TagEnd::Heading(level))
                    } else {
                        Event::End(TagEnd::Heading(level))
                    }
                }
                other => other,
            };
            if let (Some((_, text)), Event::Text(t) | Event::Code(t)) = (&mut heading, &event) {
                text.push_str(t);
            }
            events.push(event);
        }
        let mut html = String::new();
        pulldown_cmark::html::push_html(&mut html, events.into_iter());
        html
    }

    /// A unique heading id from its text.
    fn slug(&mut self, text: &str) -> String {
        let mut base = String::from("s-");
        let mut dash = false;
        for c in text.chars().flat_map(char::to_lowercase) {
            if c.is_alphanumeric() {
                base.push(c);
                dash = false;
            } else if !dash && base.len() > 2 {
                base.push('-');
                dash = true;
            }
        }
        let base = base.trim_end_matches('-').to_owned();
        let mut slug = base.clone();
        let mut n = 2;
        while !self.slugs.insert(slug.clone()) {
            slug = format!("{base}-{n}");
            n += 1;
        }
        slug
    }

    /// The whole page around the rendered cells.
    fn finish(&self, nb: &Notebook, title: &str, name: &str) -> String {
        let kernel = nb
            .metadata
            .get("kernelspec")
            .and_then(|k| k.get("display_name"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let mut kept_by: Vec<String> = nb
            .cells
            .iter()
            .filter_map(|c| agent(c)?.get("by")?.as_str().map(str::to_owned))
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        let person = self.person;
        let mut meta: Vec<String> = Vec::new();
        if let Some(byline) = &self.opts.byline {
            meta.push(esc(byline));
        }
        if !kept_by.is_empty() {
            if person {
                kept_by.push("a person".to_owned());
            }
            let who = match kept_by.len() {
                1 => kept_by[0].clone(),
                n => format!("{} and {}", kept_by[..n - 1].join(", "), kept_by[n - 1]),
            };
            meta.push(format!("Journal kept by {}", esc(&who)));
        }
        if let Some(k) = kernel {
            meta.push(esc(k));
        }
        let meta = if meta.is_empty() {
            String::new()
        } else {
            format!(
                "<p class=\"meta\">{}</p>",
                meta.join("<span class=\"dot\" aria-hidden=\"true\">·</span>")
            )
        };
        let legend = if person {
            "<p class=\"legend\"><span class=\"swatch\" aria-hidden=\"true\"></span>Marked cells were written by a person; the rest by the agent.</p>"
        } else {
            ""
        };
        let toc = if self.toc.len() >= 2 {
            let items: String = self
                .toc
                .iter()
                .map(|(id, text)| format!("<li><a href=\"#{id}\">{}</a></li>", esc(text)))
                .collect();
            format!(
                "<nav class=\"toc\" aria-label=\"Contents\"><p class=\"toc-title\">Contents</p><ol>{items}</ol></nav>"
            )
        } else {
            String::new()
        };
        let file = format!("{}.ipynb", self.r(name));
        let (button, copy) = if self.opts.download {
            (
                format!(
                    "<p class=\"download\"><button type=\"button\" id=\"download\" data-file=\"{}\" hidden>Download notebook</button>\
                     <span id=\"download-status\" role=\"status\"></span></p>\n",
                    esc(&file)
                ),
                format!(
                    "<script type=\"application/json\" id=\"notebook\">{}</script>\n",
                    self.notebook_copy(nb)
                ),
            )
        } else {
            (String::new(), String::new())
        };
        format!(
            "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n\
             <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n\
             {HTML_GENERATOR_MARK}{version}\">\n\
             <meta name=\"ganymede-code\" content=\"{code}\">\n\
             <title>{title_text}</title>\n<style>{CSS}</style>\n</head>\n<body>\n\
             <div class=\"layout{has_toc}\">\n{toc}\n<main>\n<header class=\"masthead\">\n\
             <h1>{title_html}</h1>\n{meta}\n{legend}\n{button}</header>\n<article>\n{body}</article>\n\
             <footer class=\"colophon\">Exported from <span class=\"file\">{file}</span> by Ganymede.</footer>\n{copy}\n\
             </main>\n</div>\n<script>{SCRIPT}</script>\n</body>\n</html>\n",
            version = env!("CARGO_PKG_VERSION"),
            code = self.opts.code.name(),
            title_text = esc(&plain_title(title)),
            title_html = self.inline_markdown(title),
            has_toc = if toc.is_empty() { "" } else { " with-toc" },
            body = self.out,
            file = esc(&file),
        )
    }

    /// The notebook to download, as JSON safe inside a `<script>`
    /// element: only what the page may show, redacted.
    fn notebook_copy(&self, nb: &Notebook) -> String {
        let mut metadata = Map::new();
        for key in ["kernelspec", "language_info"] {
            if let Some(v) = nb.metadata.get(key) {
                metadata.insert(key.to_owned(), self.redact_value(v.clone()));
            }
        }
        if nb
            .metadata
            .get("ganymede")
            .and_then(|g| g.get("journal"))
            .and_then(Value::as_bool)
            == Some(true)
        {
            metadata.insert("ganymede".to_owned(), json!({ "journal": true }));
        }
        let cells: Vec<Value> = nb.cells.iter().filter_map(|c| self.cell_copy(c)).collect();
        let copy = json!({
            "nbformat": nb.nbformat,
            "nbformat_minor": nb.nbformat_minor,
            "metadata": metadata,
            "cells": cells,
        });
        script_json(&copy.to_string())
    }

    /// A cell for the copy: its type, id, source, attachments, outputs
    /// and execution count, and of its metadata only a raw cell's format
    /// and an agent cell's `by` and `mode`.
    fn cell_copy(&self, cell: &Cell) -> Option<Value> {
        // The page leaves out cells it can't type; so does the copy.
        if matches!(cell, Cell::Unknown(_)) {
            return None;
        }
        let Value::Object(full) = serde_json::to_value(cell).ok()? else {
            return None;
        };
        let mut out = Map::new();
        for key in [
            "cell_type",
            "id",
            "source",
            "attachments",
            "execution_count",
            "outputs",
        ] {
            if let Some(v) = full.get(key) {
                out.insert(key.to_owned(), self.redact_value(v.clone()));
            }
        }
        if let Some(Value::Array(outputs)) = out.get_mut("outputs") {
            for o in outputs.iter_mut().filter_map(Value::as_object_mut) {
                if let Some(Value::Object(m)) = o.get_mut("metadata") {
                    *m = display_hints(m);
                }
            }
        }
        let mut metadata = Map::new();
        if let Cell::Raw(c) = cell {
            for key in ["format", "raw_mimetype"] {
                if let Some(v) = c.metadata.get(key).filter(|v| v.is_string()) {
                    metadata.insert(key.to_owned(), self.redact_value(v.clone()));
                }
            }
        }
        if let Some(a) = agent(cell) {
            let kept: Map<String, Value> = ["by", "mode"]
                .into_iter()
                .filter_map(|k| {
                    let v = a.get(k).filter(|v| v.is_string())?;
                    Some((k.to_owned(), self.redact_value(v.clone())))
                })
                .collect();
            metadata.insert("ganymede".to_owned(), json!({ "agent": kept }));
        }
        out.insert("metadata".to_owned(), Value::Object(metadata));
        Some(Value::Object(out))
    }

    /// `value` with the redactions applied to every string in it, but
    /// not to a bitmap entry that decodes as base64, as the page
    /// re-encodes it; one that doesn't decode is redacted like text.
    fn redact_value(&self, value: Value) -> Value {
        match value {
            Value::String(s) => Value::String(self.r(&s).into_owned()),
            Value::Array(a) => Value::Array(a.into_iter().map(|v| self.redact_value(v)).collect()),
            Value::Object(o) => Value::Object(
                o.into_iter()
                    .map(|(k, v)| {
                        let base64 =
                            is_bitmap(&k) && v.as_str().is_some_and(|t| decode_base64(t).is_some());
                        let v = if base64 { v } else { self.redact_value(v) };
                        (k, v)
                    })
                    .collect(),
            ),
            other => other,
        }
    }

    /// One line of Markdown as inline HTML, for the title.
    fn inline_markdown(&self, text: &str) -> String {
        let text = escape_block_start(text);
        let events = Parser::new(&text).filter_map(|e| match e {
            Event::Text(t) => Some(Event::Text(t)),
            Event::Code(t) => Some(Event::Code(t)),
            Event::Html(h) | Event::InlineHtml(h) => Some(Event::Text(h)),
            Event::Start(t @ (Tag::Emphasis | Tag::Strong)) => Some(Event::Start(t)),
            Event::End(t @ (TagEnd::Emphasis | TagEnd::Strong)) => Some(Event::End(t)),
            _ => None,
        });
        let mut html = String::new();
        pulldown_cmark::html::push_html(&mut html, events);
        html
    }
}

/// Escape single-`$` currency collisions that `pulldown_cmark`'s `ENABLE_MATH`
/// misparses as `Event::InlineMath` because `pulldown_cmark` does not enforce
/// Pandoc's rule that a closing `$` cannot be followed by an ASCII digit
/// (e.g. `($0 and $78,990), Inspire ($1.20M)`).
///
/// Only `range.start` of a span is ever escaped (never `range.end - 1`
/// directly): `pulldown_cmark` parses fenced/indented code blocks, closed
/// inline code spans, autolinks, and inline HTML left-to-right before visiting
/// any `$` inside them, so `range.start` is always in inline Markdown where `\$`
/// renders as a literal `$`, whereas `range.end - 1` can fall inside a raw
/// construct like `` `echo ($1)` `` or `<https://example.com/$1>`.
///
/// The rules, applied to each `InlineMath` span:
///
/// - A span whose closing `$` is followed by an ASCII digit is currency: its
///   opening `$` is escaped, and its closing `$` is remembered in
///   `digit_dollars`. If that closing `$` is in inline Markdown it is visited
///   as a `range.start` on a later pass; if it sits in a raw construct it never is.
/// - A span (not closed before a digit) that opens at a remembered dollar `D`
///   and closes at `C` is decided by a trial: with `D` escaped, what would
///   `C` do as an opening `$`? `D` is escaped, because it was currency that
///   opened a bogus span against what follows, if (a) a valid math span
///   (one not closed before a digit) starts at `C`
///   (`($0), ($1.20M), ($x + 1$)`), or (b) `C` is followed by an ASCII
///   alphanumeric, so it looks like currency or a variable itself
///   (`$N`, `$HOME`, `$x`, `$12`, as in `($0), ($12/mo), ($N/seat, min $50)`),
///   whether or not a span starts there. Rule (a) does not count when the byte
///   after `C` is whitespace or closing punctuation (`) ] } , . ; : ! ?`):
///   `$), ($` after `($1 + 2$)` is a bogus pairing, not an opening. Otherwise
///   `D..C` is real math that merely starts with a digit
///   (`($0), ($1 + 2$), ($3 + 4$)`): it is left alone and `D` is forgotten.
///   When the rest of the block after `C` (`current[C..block_end]`, where
///   `block_end` is the end of the innermost enclosing block) is on one line
///   and the span's text `current[D..C]` holds no backtick, `<` or `]`, the trial
///   parses just that slice, which keeps the cost linear in the block rather
///   than the cell. That equals re-parsing the whole cell with `D` escaped:
///   `C` is a closing `$` in inline Markdown, nothing opened before `D`
///   encloses it, and inline math never crosses the block end. Once `D` is
///   escaped, though, a backtick, `<` or `]` between `D` and `C` can open a
///   code span, inline HTML, an autolink, or a link or image destination or
///   title that encloses `C` (`($0), ($1 + `x$`) and ($y$)`,
///   `($0), ($1 + [x](u/$-y$z) w`), and a slice with a newline would lose
///   the line prefixes (`> ` of a blockquote, list indentation) that the full
///   parse strips. In either case the trial re-parses the whole cell with `D`
///   escaped.
///
/// Passes re-parse the cell until one changes nothing. Inline math never
/// crosses a block boundary, so each pass takes at most one decision (an escape
/// or a trial) per block, the leftmost, and the blocks are independent: trials
/// are evaluated against the pre-pass text and all of a pass's escapes are
/// applied together, from the end, shifting `digit_dollars` by the backslashes
/// inserted before each entry. Within a block only the leftmost decision is
/// taken per pass, because an escape changes how the later `$` pair. Passes are
/// capped at 256, which bounds a chain of collisions inside one block (the cell
/// as a whole needs no more passes than its longest chain). A single block
/// with more than 256 chained collisions therefore still leaves its tail
/// misparsed as math.
fn escape_currency_math(source: &str, options: Options) -> Cow<'_, str> {
    escape_currency_math_counted(source, options).0
}

/// [`escape_currency_math`], also returning the number of passes that ran.
fn escape_currency_math_counted(source: &str, options: Options) -> (Cow<'_, str>, usize) {
    const MAX_PASSES: usize = 256;
    if !source.contains('$') {
        return (Cow::Borrowed(source), 0);
    }
    let mut passes = 0;
    let mut current: Cow<'_, str> = Cow::Borrowed(source);
    let mut digit_dollars: HashSet<usize> = HashSet::new();
    for _ in 0..MAX_PASSES {
        passes += 1;
        let mut escapes: Vec<usize> = Vec::new();
        let mut forgotten: Vec<usize> = Vec::new();
        let mut added: Vec<usize> = Vec::new();
        {
            let bytes = current.as_bytes();
            let mut block = 0usize;
            let mut block_ends: Vec<usize> = Vec::new();
            let mut decided_block: Option<usize> = None;
            for (event, range) in Parser::new_ext(&current, options).into_offset_iter() {
                match &event {
                    Event::Start(tag) if !is_inline_tag(tag) => {
                        block += 1;
                        block_ends.push(range.end);
                    }
                    Event::End(tag) if !is_inline_tag_end(tag) => {
                        block += 1;
                        block_ends.pop();
                    }
                    Event::InlineMath(_) if decided_block != Some(block) => {
                        if bytes.get(range.start) != Some(&b'$') || range.end <= range.start {
                            continue;
                        }
                        if bytes.get(range.end).is_some_and(u8::is_ascii_digit) {
                            escapes.push(range.start);
                            if bytes.get(range.end - 1) == Some(&b'$') {
                                added.push(range.end - 1);
                            }
                            decided_block = Some(block);
                        } else if digit_dollars.contains(&range.start) {
                            let block_end = block_ends.last().copied().unwrap_or(bytes.len());
                            if trial_reopens_math(
                                &current,
                                options,
                                range.start,
                                range.end - 1,
                                block_end,
                            ) {
                                escapes.push(range.start);
                            } else {
                                forgotten.push(range.start);
                            }
                            // Conservative, not required: a forget changes nothing
                            // in this pass, so a later decision here would be sound.
                            decided_block = Some(block);
                        }
                    }
                    _ => {}
                }
            }
        }
        if escapes.is_empty() && forgotten.is_empty() {
            break;
        }
        for p in &forgotten {
            digit_dollars.remove(p);
        }
        digit_dollars.extend(added);
        escapes.sort_unstable();
        let mut next = String::with_capacity(current.len() + escapes.len());
        let mut last = 0;
        for &pos in &escapes {
            next.push_str(&current[last..pos]);
            next.push('\\');
            last = pos;
        }
        next.push_str(&current[last..]);
        // Dropping escaped entries is hygiene, not behavior: a kept entry would
        // shift onto the inserted `\`, and only a `$` byte is ever acted on.
        digit_dollars = digit_dollars
            .into_iter()
            .filter(|p| escapes.binary_search(p).is_err())
            .map(|p| p + escapes.partition_point(|&e| e < p))
            .collect();
        current = Cow::Owned(next);
    }
    (current, passes)
}

/// Whether `tag` is an inline container (inline math cannot cross any other tag).
fn is_inline_tag(tag: &Tag<'_>) -> bool {
    matches!(
        tag,
        Tag::Emphasis
            | Tag::Strong
            | Tag::Strikethrough
            | Tag::Superscript
            | Tag::Subscript
            | Tag::Link { .. }
            | Tag::Image { .. }
    )
}

/// [`is_inline_tag`] for the closing event.
fn is_inline_tag_end(tag: &TagEnd) -> bool {
    matches!(
        tag,
        TagEnd::Emphasis
            | TagEnd::Strong
            | TagEnd::Strikethrough
            | TagEnd::Superscript
            | TagEnd::Subscript
            | TagEnd::Link
            | TagEnd::Image
    )
}

/// The trial for a math span `open..=close` that opens at a remembered dollar
/// (see [`escape_currency_math`]): does `close` look like currency or a
/// variable itself, or does a valid math span start there once `open` is
/// escaped?
fn trial_reopens_math(
    text: &str,
    options: Options,
    open: usize,
    close: usize,
    block_end: usize,
) -> bool {
    let after = text.as_bytes().get(close + 1).copied();
    // Rule (b): `$N`, `$HOME`, `$x`, `$12` after the closing `$`.
    if after.is_some_and(|b| b.is_ascii_alphanumeric()) {
        return true;
    }
    // Rule (a) needs an opening `$`: not before whitespace or closing punctuation.
    if after.is_none_or(|b| b.is_ascii_whitespace() || b")]},.;:!?".contains(&b)) {
        return false;
    }
    let block_end = block_end.min(text.len()).max(close);
    // The slice is equivalent only when escaping `open` cannot open a raw
    // construct (code span, inline HTML, autolink, or a link or image
    // destination or title after a `]`) between `open` and `close` that would
    // enclose `close`.
    if text[close..block_end].contains('\n') || text[open..close].contains(['`', '<', ']']) {
        let mut trial = String::with_capacity(text.len() + 1);
        trial.push_str(&text[..open]);
        trial.push('\\');
        trial.push_str(&text[open..]);
        let bytes = trial.as_bytes();
        // The old closing `$` is now at `close + 1`.
        return Parser::new_ext(&trial, options)
            .into_offset_iter()
            .any(|(event, range)| {
                matches!(event, Event::InlineMath(_) | Event::DisplayMath(_))
                    && range.start == close + 1
                    && !bytes.get(range.end).is_some_and(u8::is_ascii_digit)
            });
    }
    let slice = &text[close..block_end];
    let bytes = slice.as_bytes();
    Parser::new_ext(slice, options)
        .into_offset_iter()
        .any(|(event, range)| {
            matches!(event, Event::InlineMath(_) | Event::DisplayMath(_))
                && range.start == 0
                && !bytes.get(range.end).is_some_and(u8::is_ascii_digit)
        })
}

/// The cell's `metadata.ganymede.agent`, set on cells an agent wrote.
fn agent(cell: &Cell) -> Option<&Map<String, Value>> {
    let metadata = match cell {
        Cell::Code(c) => &c.metadata,
        Cell::Markdown(c) => &c.metadata,
        Cell::Raw(c) => &c.metadata,
        Cell::Unknown(_) => return None,
    };
    metadata.get("ganymede")?.get("agent")?.as_object()
}

/// Whether a redaction would rewrite text it shouldn't: empty, or a
/// filesystem root such as `/`, `C:\\` or `\\`, which every path contains.
fn is_root_like(text: &str) -> bool {
    let trimmed = text.trim_end_matches(['/', '\\']);
    trimmed.is_empty() || (trimmed.len() == 2 && trimmed.ends_with(':'))
}

/// Whether `c` can continue a file or directory name, so a match that
/// it follows or precedes is part of a longer name.
fn name_char(c: char) -> bool {
    c.is_alphanumeric() || matches!(c, '_' | '-')
}

/// `text` replaced by `with` wherever it stands on its own: not inside a
/// longer name (`/home/tom` in `/home/tommy`, `/srv/nb` in
/// `/srv/nb-old`). A `.` after it ends the match only when no name
/// character follows the dot, so a sentence can end on the path but
/// `/srv/nb.bak` is left alone.
fn replace_bounded(s: &str, text: &str, with: &str) -> String {
    let separator_led = text.starts_with(['/', '\\']);
    let mut out = String::with_capacity(s.len());
    let mut from = 0;
    while let Some(i) = s[from..].find(text) {
        let at = from + i;
        let end = at + text.len();
        let mut next = s[end..].chars();
        let ends = match next.next() {
            None => true,
            Some('.') => !next.next().is_some_and(name_char),
            Some(c) => !name_char(c),
        };
        // A path is inside a longer one (`/mnt` + `/srv/nb`) when the
        // name run before it follows a separator; after a flag or word
        // (`-I/home/tom`, `-v/srv/nb`) it stands on its own.
        let head = &s[..at];
        let starts = if separator_led {
            // Dots count here: `/mnt/v1.2` and `/mnt/.cache` are directories.
            let run = head.trim_end_matches(|c| name_char(c) || c == '.');
            let prefix = &head[run.len()..];
            // A dots-only prefix (`../home/tom`, `.../home/tom`) can still
            // reach the directory, so it doesn't protect the match.
            let dots = prefix.chars().all(|c| c == '.');
            dots || !run.ends_with(['/', '\\'])
        } else {
            !head.ends_with(name_char)
        };
        out.push_str(&s[from..at]);
        out.push_str(if ends && starts { with } else { text });
        from = end;
    }
    out.push_str(&s[from..]);
    out
}

/// A raw cell's target MIME type.
fn raw_mimetype(metadata: &Map<String, Value>) -> String {
    metadata
        .get("raw_mimetype")
        .or_else(|| metadata.get("format"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase()
}

/// A leading `# Title` line split from the rest of the cell.
fn split_title(source: &str) -> Option<(String, String)> {
    let trimmed = source.trim_start();
    let (first, rest) = trimmed.split_once('\n').unwrap_or((trimmed, ""));
    let mut title = first.strip_prefix("# ")?.trim();
    // A closing run of `#` goes only after a space, as CommonMark's.
    let closed = title.trim_end_matches('#');
    if closed.len() < title.len() && (closed.is_empty() || closed.ends_with(' ')) {
        title = closed.trim_end();
    }
    (!title.is_empty()).then(|| (title.to_owned(), rest.to_owned()))
}

/// A line with what would start a block (`1. `, `- `, `> `, `#`) escaped,
/// so it parses as one inline paragraph.
fn escape_block_start(text: &str) -> String {
    let digits = text.chars().take_while(char::is_ascii_digit).count();
    if digits > 0 && text[digits..].starts_with(['.', ')']) {
        return format!("{}\\{}", &text[..digits], &text[digits..]);
    }
    if text.starts_with(['-', '+', '*', '>', '#', '=', '|']) {
        return format!("\\{text}");
    }
    text.to_owned()
}

/// The title as plain text, for `<title>`.
fn plain_title(title: &str) -> String {
    title.replace(['*', '`'], "").replace("__", "")
}

fn language_label(name: &str) -> String {
    match name.to_ascii_lowercase().as_str() {
        "typescript" => "TypeScript".to_owned(),
        "javascript" => "JavaScript".to_owned(),
        "python" => "Python".to_owned(),
        _ => name.to_owned(),
    }
}

/// An output's metadata cut to the display hints frontends read
/// (`width`, `height`, `isolated`, `needs_background`, `unconfined`), at
/// the top or under a MIME type: a kernel can put anything else there.
fn display_hints(metadata: &Map<String, Value>) -> Map<String, Value> {
    const HINTS: &[&str] = &[
        "width",
        "height",
        "isolated",
        "needs_background",
        "unconfined",
    ];
    let hint = |k: &str, v: &Value| {
        HINTS.contains(&k)
            && (v.is_number() || v.is_boolean() || v.is_string() && k == "needs_background")
    };
    metadata
        .iter()
        .filter_map(|(k, v)| match v {
            Value::Object(per_mime) if k.contains('/') => {
                let kept: Map<String, Value> = per_mime
                    .iter()
                    .filter(|(k, v)| hint(k, v))
                    .map(|(k, v)| (k.clone(), v.clone()))
                    .collect();
                (!kept.is_empty()).then(|| (k.clone(), Value::Object(kept)))
            }
            v if hint(k, v) => Some((k.clone(), v.clone())),
            _ => None,
        })
        .collect()
}

/// JSON text that can sit inside a `<script>` element: `<`, `>` and `&`
/// only occur inside JSON strings, where `\u` escapes mean the same.
fn script_json(json: &str) -> String {
    json.replace('<', "\\u003c")
        .replace('>', "\\u003e")
        .replace('&', "\\u0026")
}

fn is_bitmap(mime: &str) -> bool {
    matches!(
        mime,
        "image/png" | "image/jpeg" | "image/gif" | "image/webp"
    )
}

fn svg_uri(svg: &str) -> String {
    format!(
        "data:image/svg+xml;base64,{}",
        base64::engine::general_purpose::STANDARD.encode(standalone_svg(svg).as_bytes())
    )
}

/// SVG as a file needs it: kernels serialize SVG from an HTML DOM (as
/// Observable Plot's does), which leaves out the namespace an `<img>`
/// needs to draw it.
fn standalone_svg(svg: &str) -> Cow<'_, str> {
    let Some(start) = svg.find("<svg") else {
        return Cow::Borrowed(svg);
    };
    let Some(end) = svg[start..].find('>').map(|e| start + e) else {
        return Cow::Borrowed(svg);
    };
    let tag = &svg[start..end];
    let mut add = String::new();
    if !tag.contains("xmlns=") {
        add.push_str(" xmlns=\"http://www.w3.org/2000/svg\"");
    }
    if !tag.contains("xmlns:xlink=") && svg.contains("xlink:") {
        add.push_str(" xmlns:xlink=\"http://www.w3.org/1999/xlink\"");
    }
    if add.is_empty() {
        return Cow::Borrowed(svg);
    }
    let at = start + "<svg".len();
    Cow::Owned(format!("{}{add}{}", &svg[..at], &svg[at..]))
}

/// Bytes decoded from the notebook and encoded again, so nothing but
/// base64 reaches the attribute.
fn bitmap_uri(mime: &str, bytes: &[u8]) -> String {
    format!(
        "data:{mime};base64,{}",
        base64::engine::general_purpose::STANDARD.encode(bytes)
    )
}

fn figure(uri: &str, alt: &str) -> String {
    format!(
        "<figure class=\"image\"><img src=\"{}\" alt=\"{}\" loading=\"lazy\"></figure>",
        esc(uri),
        esc(alt)
    )
}

fn pre(class: &str, text: &str) -> String {
    format!("<pre class=\"{class}\">{}</pre>", esc(text))
}

/// HTML in a frame that can't run scripts, submit forms or navigate the
/// page. `allow-same-origin` lets the page's script read its height; the
/// frame runs no script of its own to use it.
fn frame(html: &str) -> String {
    let doc = format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"{FRAME_CSP}\"><style>{FRAME_CSS}</style></head><body>{html}</body></html>"
    );
    format!(
        "<iframe class=\"frame\" sandbox=\"allow-same-origin\" referrerpolicy=\"no-referrer\" title=\"Output\" srcdoc=\"{}\"></iframe>",
        esc(&doc)
    )
}

/// Whether a Markdown image stays an image: only the notebook's own
/// (`data:` image URIs), so the page fetches nothing.
fn is_inline_image(url: &str) -> bool {
    let lower = url.trim().to_ascii_lowercase();
    [
        "data:image/png",
        "data:image/jpeg",
        "data:image/gif",
        "data:image/webp",
        "data:image/svg+xml",
    ]
    .iter()
    .any(|p| {
        lower
            .strip_prefix(p)
            .is_some_and(|r| r.starts_with([';', ',']))
    })
}

/// A raw `<img>` tag whose `src` is an inline image (a cell attachment,
/// after its `attachment:` link was pointed at its data), as a tag of
/// the page's own making: only `src` and `alt` are kept. Any other raw
/// HTML is shown as text.
fn inline_img(html: &str) -> Option<String> {
    let tag = html.trim();
    if !tag.get(..4)?.eq_ignore_ascii_case("<img") || !tag.ends_with('>') || tag[1..].contains('<')
    {
        return None;
    }
    let attr = |name: &str| -> Option<String> {
        let lower = tag.to_ascii_lowercase();
        let mut from = 0;
        while let Some(i) = lower[from..].find(name) {
            let at = from + i;
            from = at + name.len();
            if !lower[..at].ends_with(char::is_whitespace) {
                continue;
            }
            // `srcset` when looking for `src`: try the next one.
            let Some(rest) = tag[at + name.len()..].trim_start().strip_prefix('=') else {
                continue;
            };
            let rest = rest.trim_start();
            // Unquoted values aren't read; such a tag shows as text.
            let quote = rest.chars().next().filter(|c| *c == '"' || *c == '\'')?;
            let value = &rest[1..];
            return Some(value[..value.find(quote)?].to_owned());
        }
        None
    };
    let src = attr("src")?;
    if !is_inline_image(&src) {
        return None;
    }
    let alt = attr("alt").unwrap_or_default();
    Some(format!("<img src=\"{}\" alt=\"{}\">", esc(&src), esc(&alt)))
}

/// A link target, or `#` when its scheme could run code (`javascript:`)
/// or isn't one a reader follows.
fn safe_link(url: CowStr<'_>) -> CowStr<'_> {
    let lower = url.trim().to_ascii_lowercase();
    let scheme_end = lower.find(':');
    let path_start = lower.find(['/', '?', '#']);
    let has_scheme = match (scheme_end, path_start) {
        (Some(c), Some(p)) => c < p,
        (Some(_), None) => true,
        _ => false,
    };
    if !has_scheme
        || lower.starts_with("http:")
        || lower.starts_with("https:")
        || lower.starts_with("mailto:")
    {
        url
    } else {
        CowStr::from("#")
    }
}

/// `text` escaped for HTML text and double-quoted attributes.
pub(crate) fn esc(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            c => out.push(c),
        }
    }
    out
}

/// The policy inside output frames, set before the output so a policy the
/// output adds can only narrow it: nothing loads from anywhere but the
/// frame's own `data:` images and inline styles, and no form submits.
const FRAME_CSP: &str = "default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:; form-action 'none'";

/// The page's one script: sizes output frames, and with a notebook copy
/// shows the download button. In a claude.ai artifact the save goes
/// through its `downloads` capability, which takes no `.ipynb`, so the
/// file goes in a zip there; elsewhere it is a plain `.ipynb` download.
/// Last, image zoom: a click, tap, Enter or Space on an article image
/// (one not inside a link) opens it over the page at the largest size
/// that fits, SVG scaled up and bitmaps no larger than their own size;
/// below 640px wide an image shows at its own size where the height
/// allows, and its frame scrolls sideways. The caption is the alt text, unless it is the exporter's
/// stand-in "Output image". A click anywhere or Escape closes it and
/// focus goes back. Focus goes to the dialog, not its button, so the key
/// that opened it can't close it.
const SCRIPT: &str = r#"for(const f of document.querySelectorAll('iframe.frame')){const fit=()=>{try{const d=f.contentDocument;if(d&&d.documentElement){f.style.height=Math.ceil(d.body.getBoundingClientRect().height+4)+'px';}}catch(e){}};f.addEventListener('load',fit);fit();}
{const nb=document.getElementById('notebook'),dl=document.getElementById('download'),st=document.getElementById('download-status');
if(nb&&dl&&st){const file=dl.dataset.file;
const host=window.claude&&window.claude.use?Promise.resolve(window.claude.use('downloads')).catch(()=>null):Promise.resolve(null);
const crc=b=>{let c=-1;for(let i=0;i<b.length;i++){c^=b[i];for(let k=0;k<8;k++)c=(c>>>1)^(0xEDB88320&-(c&1));}return(c^-1)>>>0;};
const zip=(name,data)=>{const n=new TextEncoder().encode(name),c=crc(data),z=data.length;
const h=new Uint8Array(30+n.length),hv=new DataView(h.buffer);
hv.setUint32(0,0x04034b50,true);hv.setUint16(4,20,true);hv.setUint16(6,0x800,true);hv.setUint16(12,0x21,true);hv.setUint32(14,c,true);hv.setUint32(18,z,true);hv.setUint32(22,z,true);hv.setUint16(26,n.length,true);h.set(n,30);
const e=new Uint8Array(46+n.length),ev=new DataView(e.buffer);
ev.setUint32(0,0x02014b50,true);ev.setUint16(4,20,true);ev.setUint16(6,20,true);ev.setUint16(8,0x800,true);ev.setUint16(14,0x21,true);ev.setUint32(16,c,true);ev.setUint32(20,z,true);ev.setUint32(24,z,true);ev.setUint16(28,n.length,true);e.set(n,46);
const t=new Uint8Array(22),tv=new DataView(t.buffer);
tv.setUint32(0,0x06054b50,true);tv.setUint16(8,1,true);tv.setUint16(10,1,true);tv.setUint32(12,e.length,true);tv.setUint32(16,h.length+z,true);
return new Blob([h,data,e,t],{type:'application/zip'});};
dl.hidden=false;
dl.addEventListener('click',async()=>{st.textContent='';
const text=JSON.stringify(JSON.parse(nb.textContent),null,1)+'\n';
const d=await host;
if(d){dl.disabled=true;try{await d.save({filename:file+'.zip',data:zip(file,new TextEncoder().encode(text))});st.textContent='Saved.';}
catch(err){const code=err&&err.code;st.textContent=code==='declined'?'Not saved.':code==='rate_limited'?'A save prompt is already open.':'Downloads are not available here.';}
finally{dl.disabled=false;}return;}
const link=document.createElement('a');link.href=URL.createObjectURL(new Blob([text],{type:'application/x-ipynb+json'}));link.download=file;
document.body.append(link);link.click();link.remove();setTimeout(()=>URL.revokeObjectURL(link.href),60000);});}}
{const imgs=[...document.querySelectorAll('article img')].filter(i=>!i.closest('a'));
if(imgs.length){const box=document.createElement('div');box.className='lightbox';box.hidden=true;box.tabIndex=-1;
box.setAttribute('role','dialog');box.setAttribute('aria-modal','true');box.setAttribute('aria-label','Image');
box.innerHTML='<button type="button" class="lightbox-close">Close</button><div class="lightbox-frame"><img alt=""></div><p class="lightbox-cap"></p>';
document.body.append(box);
const big=box.querySelector('img'),cap=box.querySelector('p'),close=box.querySelector('button');let from=null;
const shut=()=>{if(box.hidden)return;box.hidden=true;big.removeAttribute('src');document.documentElement.classList.remove('zoomed');if(from)from.focus();from=null;};
const fit=()=>{if(!from)return;const w=from.naturalWidth,h=from.naturalHeight;big.style.width=big.style.height='';if(!w||!h)return;
const kh=(innerHeight-96-(cap.hidden?0:cap.offsetHeight+12)-24)/h;let k=Math.min((Math.min(innerWidth-32,1600)-24)/w,kh);
if(!big.src.startsWith('data:image/svg'))k=Math.min(k,1);if(innerWidth<640)k=Math.max(k,Math.min(1,kh));
big.style.width=Math.round(w*k+24)+'px';big.style.height=Math.round(h*k+24)+'px';};
const show=img=>{from=img;big.src=img.currentSrc||img.src;big.alt=img.alt;
cap.textContent=img.alt;cap.hidden=!img.alt||img.alt==='Output image';box.hidden=false;fit();if(!img.complete)img.addEventListener('load',()=>{if(from===img)fit();},{once:true});document.documentElement.classList.add('zoomed');box.focus();};
addEventListener('resize',fit);
for(const img of imgs){img.classList.add('zoomable');img.tabIndex=0;img.setAttribute('role','button');
img.setAttribute('aria-label',img.alt?'Zoom image: '+img.alt:'Zoom image');
img.addEventListener('click',()=>show(img));
img.addEventListener('keydown',e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();show(img);}});}
box.addEventListener('click',shut);
document.addEventListener('keydown',e=>{if(box.hidden)return;if(e.key==='Escape'){e.preventDefault();shut();}else if(e.key==='Tab'){e.preventDefault();close.focus();}});}}"#;

/// The style inside output frames: tables as the page sets them.
const FRAME_CSS: &str = "\
:root{color-scheme:light dark;--fg:#1b1f24;--soft:#4a525c;--line:#dedad0;--alt:#f2f0ea}\
@media (prefers-color-scheme:dark){:root{--fg:#e6e8ea;--soft:#a4adb6;--line:#2a3238;--alt:#171c20}}\
html,body{margin:0;background:transparent;color:var(--fg);font:15px/1.5 system-ui,-apple-system,'Segoe UI',sans-serif}\
body{padding:2px 0;overflow-x:auto}\
table{border-collapse:collapse;font-variant-numeric:tabular-nums;font-size:13.5px}\
th,td{padding:5px 10px;border-bottom:1px solid var(--line);text-align:right}\
th{font-weight:600;color:var(--soft)}\
tr:nth-child(even) td{background:var(--alt)}\
img,svg{max-width:100%;height:auto}";

/// The page's style: the site's palette (warm paper, teal accent), serif
/// prose, a contents column on wide screens, light and dark. Kept in its
/// own file so other pages can match it; the `page-style` skill in the
/// journal plugin carries a copy (`page_style_skill_copy_matches`).
const CSS: &str = include_str!("page.css");

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The journal plugin's `page-style` skill carries a copy of the page
    /// style for agents writing other pages; it must match. Rewrite it with
    /// `UPDATE_REFERENCE=1 cargo test -p ganymede-nbformat --lib page_style`.
    #[test]
    fn page_style_skill_copy_matches() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../plugins/ganymede-journal/skills/page-style/page.css"
        );
        let copy = std::fs::read_to_string(path).unwrap_or_default();
        if copy != CSS {
            if std::env::var_os("UPDATE_REFERENCE").is_some() {
                std::fs::write(path, CSS).unwrap();
                return;
            }
            panic!(
                "{path} differs from src/page.css. Rewrite it with\n  \
                 UPDATE_REFERENCE=1 cargo test -p ganymede-nbformat --lib page_style"
            );
        }
    }

    fn nb(cells: Value) -> Notebook {
        serde_json::from_value(json!({
            "nbformat": 4, "nbformat_minor": 5,
            "metadata": {
                "kernelspec": {"name": "cdp-node", "display_name": "TypeScript (Node)", "language": "typescript"},
                "language_info": {"name": "typescript"},
                "ganymede": {"secret": "metadata-must-not-leak"}
            },
            "cells": cells
        }))
        .unwrap()
    }

    fn agent_meta(mode: &str) -> Value {
        json!({"ganymede": {"agent": {"by": "claude-code", "mode": mode, "at": "2026-11-11T00:00:00Z",
            "history": [{"source": "old text that was replaced"}]}}})
    }

    fn html(nb: &Notebook, opts: &HtmlOptions) -> String {
        to_html(nb, "2026-11-11-quakes", opts).body
    }

    #[test]
    fn title_toc_and_prose() {
        let n = nb(json!([
            {"cell_type": "markdown", "id": "a", "metadata": {}, "source": "# Did the *quakes* stop?\n\nIntro."},
            {"cell_type": "markdown", "id": "b", "metadata": {}, "source": "## 1. Per year\n\nText."},
            {"cell_type": "markdown", "id": "c", "metadata": {}, "source": "## 2. Per year\n\n| a | b |\n|---|---|\n| 1 | 2 |"},
        ]));
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("<title>Did the quakes stop?</title>"));
        assert!(page.contains("<h1>Did the <em>quakes</em> stop?</h1>"));
        assert!(page.contains("<p>Intro.</p>"));
        assert!(page.contains("<h2 id=\"s-1-per-year\">1. Per year</h2>"));
        assert!(page.contains("<h2 id=\"s-2-per-year\">2. Per year</h2>"));
        assert!(page.contains("<a href=\"#s-1-per-year\">1. Per year</a>"));
        assert!(page.contains("<table>"));
        assert!(page.contains("TypeScript (Node)"));
        assert!(page.contains("2026-11-11-quakes.ipynb"));
    }

    #[test]
    fn title_falls_back_to_name() {
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": "Just text"}]));
        assert!(html(&n, &HtmlOptions::default()).contains("<h1>2026-11-11-quakes</h1>"));
    }

    #[test]
    fn markdown_fences_are_highlighted() {
        let n = nb(json!([
            {"cell_type": "markdown", "id": "m", "metadata": {},
             "source": "Ran:\n\n```bash\ncurl -s <url> # journal\n```\n\n```\nplain <b>\n```\n\n    indented"},
        ]));
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains(
            "<pre><code class=\"language-bash\">curl -s &lt;url&gt; <span class=\"hl-c\"># journal</span>\n</code></pre>"
        ));
        assert!(page.contains("<pre><code>plain &lt;b&gt;\n</code></pre>"));
        assert!(
            page.contains("<pre><code>indented</code></pre>")
                || page.contains("<pre><code>indented\n</code></pre>")
        );
    }

    #[test]
    fn code_modes() {
        let cells = json!([
            {"cell_type": "code", "id": "x", "metadata": {}, "execution_count": 1, "source": "const a = 1 < 2;",
             "outputs": [{"output_type": "execute_result", "execution_count": 1, "metadata": {},
                          "data": {"text/plain": "true"}}]},
            {"cell_type": "code", "id": "y", "metadata": {}, "execution_count": 2, "source": "setup()", "outputs": []},
        ]);
        let n = nb(cells);
        let folded = html(&n, &HtmlOptions::default());
        assert!(folded.contains("<details class=\"code\"><summary>Code · TypeScript</summary>"));
        assert!(folded.contains(
            "<span class=\"hl-k\">const</span> a = <span class=\"hl-n\">1</span> &lt; <span class=\"hl-n\">2</span>;"
        ));
        assert!(folded.contains("<pre class=\"text\">true</pre>"));
        let shown = html(
            &n,
            &HtmlOptions {
                code: CodeMode::Shown,
                ..Default::default()
            },
        );
        assert!(!shown.contains("<details class=\"code\">"));
        assert!(shown.contains("setup()"));
        let hidden = html(
            &n,
            &HtmlOptions {
                code: CodeMode::Hidden,
                ..Default::default()
            },
        );
        assert!(!hidden.contains("const a"));
        assert!(!hidden.contains("setup()"));
        assert!(hidden.contains("<pre class=\"text\">true</pre>"));
        assert_eq!("folded".parse::<CodeMode>(), Ok(CodeMode::Folded));
        assert!("open".parse::<CodeMode>().is_err());
    }

    #[test]
    fn outputs_by_type() {
        let png = base64::engine::general_purpose::STANDARD.encode(b"\x89PNG fake");
        let n = nb(
            json!([{"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "x",
            "outputs": [
                {"output_type": "display_data", "metadata": {},
                 "data": {"image/svg+xml": "<svg onload=\"alert(1)\"></svg>", "text/html": "<div>no</div>", "text/plain": "Plot"}},
                {"output_type": "display_data", "metadata": {}, "data": {"image/png": png, "text/plain": "<Figure>"}},
                {"output_type": "display_data", "metadata": {}, "data": {"image/png": "!!not base64!!", "text/plain": "fallback"}},
                {"output_type": "display_data", "metadata": {}, "data": {"text/html": "<table><tr><td>1</td></tr></table><script>alert(1)</script>"}},
                {"output_type": "display_data", "metadata": {}, "data": {"text/markdown": "**bold** <b>raw</b>"}},
                {"output_type": "display_data", "metadata": {}, "data": {"application/vnd.vegalite.v5+json": {}}},
                {"output_type": "stream", "name": "stderr", "text": "\u{1b}[31mwarn\u{1b}[0m"},
                {"output_type": "error", "ename": "E", "evalue": "v", "traceback": ["\u{1b}[31mTypeError\u{1b}[0m: <bad>"]}
            ]}]),
        );
        let ex = to_html(&n, "n", &HtmlOptions::default());
        let page = ex.body;
        assert!(page.contains("<img src=\"data:image/svg+xml;base64,"));
        assert!(!page.contains("onload=\"alert"));
        assert!(!page.contains("<div>no</div>"));
        assert!(page.contains(&format!("data:image/png;base64,{png}")));
        assert!(page.contains("alt=\"&lt;Figure&gt;\""));
        assert!(page.contains("<pre class=\"text\">fallback</pre>"));
        assert_eq!(ex.skipped, vec!["cell 0, output 2: image/png".to_owned()]);
        // HTML output: escaped into a sandboxed frame without scripts.
        assert!(page.contains("sandbox=\"allow-same-origin\""));
        assert!(!page.contains("allow-scripts"));
        assert!(!page.contains("<script>alert"));
        assert!(page.contains("&lt;script&gt;alert(1)&lt;/script&gt;"));
        assert!(page.contains("<strong>bold</strong> &lt;b&gt;raw&lt;/b&gt;"));
        assert!(page.contains("application/vnd.vegalite.v5+json) is left out"));
        assert!(page.contains("<pre class=\"stream stderr\">warn</pre>"));
        assert!(page.contains("<pre class=\"error\">TypeError: &lt;bad&gt;</pre>"));
        // The page's own script is the only one.
        assert_eq!(page.matches("<script>").count(), 1);
    }

    /// Image zoom is in the page's one script and style, adds no request,
    /// and leaves the markup as it was (the script finds the images).
    /// `validation/page-zoom.mjs` drives it in a browser.
    #[test]
    fn images_zoom_from_the_page_script() {
        let png = base64::engine::general_purpose::STANDARD.encode(b"\x89PNG fake");
        let n = nb(
            json!([{"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "x",
            "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"image/png": png, "text/plain": "Chart"}}]}]),
        );
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("<figure class=\"image\"><img src=\"data:image/png;base64,"));
        assert!(page.contains("querySelectorAll('article img')"));
        assert!(page.contains(".lightbox[hidden] { display: none; }"));
        assert!(page.contains(".lightbox { display: none !important; }"));
        for request in ["fetch(", "XMLHttpRequest", "import(", "http:", "https:"] {
            assert!(!SCRIPT.contains(request), "script holds {request}");
        }
        // The script hides the caption for the stand-in alt text in `output`.
        assert!(SCRIPT.contains("img.alt==='Output image'"));
        assert_eq!(page.matches("<script>").count(), 1);
    }

    #[test]
    fn markdown_is_safe() {
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source":
            "<img src=x onerror=alert(1)>\n\n[js](javascript:alert(1)) [web](https://example.com) [rel](data/a.csv)\n\n![remote](https://example.com/x.png) ![](attachment:a.png)",
            "attachments": {"a.png": {"image/png": "iVBORw0KGgo="}}}]));
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("&lt;img src=x onerror=alert(1)&gt;"));
        assert!(!page.contains("javascript:"));
        assert!(page.contains("<a href=\"#\">js</a>"));
        assert!(page.contains("<a href=\"https://example.com\">web</a>"));
        assert!(page.contains("<a href=\"data/a.csv\">rel</a>"));
        assert!(page.contains("<a href=\"https://example.com/x.png\">remote</a>"));
        assert!(!page.contains("src=\"https://"));
        assert!(page.contains("<img src=\"data:image/png;base64,iVBORw0KGgo=\""));
    }

    #[test]
    fn journal_marks_and_no_metadata() {
        let n = nb(json!([
            {"cell_type": "markdown", "metadata": {}, "source": "# Title"},
            {"cell_type": "markdown", "metadata": agent_meta("note"), "source": "Agent note."},
            {"cell_type": "markdown", "metadata": agent_meta("recorded"), "source": "Recorded: ran in the shell."},
            {"cell_type": "markdown", "metadata": {"tags": ["mine"]}, "source": "What about 2019?"},
        ]));
        let page = html(
            &n,
            &HtmlOptions {
                byline: Some("11 Nov 2026".into()),
                ..Default::default()
            },
        );
        assert!(page.contains("<section class=\"cell note\"><p>Agent note.</p>"));
        assert!(page.contains("<section class=\"cell note recorded\">"));
        assert!(page.contains("<section class=\"cell note by-person\"><p>What about 2019?</p>"));
        assert!(page.contains("Journal kept by claude-code and a person"));
        assert!(page.contains("11 Nov 2026"));
        assert!(page.contains("Marked cells were written by a person"));
        for leak in [
            "metadata-must-not-leak",
            "old text that was replaced",
            "2026-11-11T00:00:00Z",
            "mine",
        ] {
            assert!(!page.contains(leak), "{leak} leaked");
        }
    }

    #[test]
    fn not_a_journal_marks_nothing() {
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": "Plain."}]));
        let page = html(&n, &HtmlOptions::default());
        assert!(!page.contains("by-person\""));
        assert!(!page.contains("Journal kept by"));
    }

    #[test]
    fn redacts_everywhere() {
        let svg = "<svg><text>/home/tl/proj/data.csv</text></svg>";
        let n = nb(json!([
            {"cell_type": "markdown", "metadata": {}, "source": "Data in /home/tl/proj/data.csv and /home/tl/other"},
            {"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "read('/home/tl/proj/x') // tok123",
             "outputs": [
                {"output_type": "stream", "name": "stdout", "text": "token=tok123\n"},
                {"output_type": "display_data", "metadata": {}, "data": {"image/svg+xml": svg}},
                {"output_type": "error", "ename": "E", "evalue": "", "traceback": ["at /home/tl/proj/a.ts:1"]}
             ]}
        ]));
        let opts = HtmlOptions {
            code: CodeMode::Shown,
            redact: vec![
                ("/home/tl".into(), "~".into()),
                ("/home/tl/proj".into(), ".".into()),
                ("tok123".into(), "[token]".into()),
                (String::new(), "x".into()),
            ],
            ..Default::default()
        };
        let page = html(&n, &opts);
        assert!(!page.contains("/home/tl"));
        assert!(!page.contains("tok123"));
        assert!(page.contains("./data.csv and ~/other"));
        assert!(page.contains("token=[token]"));
        let b64 = base64::engine::general_purpose::STANDARD
            .encode("<svg xmlns=\"http://www.w3.org/2000/svg\"><text>./data.csv</text></svg>");
        assert!(page.contains(&b64));
    }

    /// The notebook copy in a page, parsed.
    fn copy(page: &str) -> Value {
        let start =
            page.find("id=\"notebook\">").expect("a notebook copy") + "id=\"notebook\">".len();
        let end = start + page[start..].find("</script>").unwrap();
        serde_json::from_str(&page[start..end]).unwrap()
    }

    #[test]
    fn notebook_copy_keeps_to_the_page() {
        let png = base64::engine::general_purpose::STANDARD.encode(b"\x89PNG/home/tl/proj");
        let mut n = nb(json!([
            {"cell_type": "markdown", "id": "a", "metadata": {"tags": ["x"]}, "source": "# T\n\nIn /home/tl/proj </script><b>",
             "attachments": {"p.png": {"image/png": png}}},
            {"cell_type": "code", "id": "b", "metadata": agent_meta("recorded"), "execution_count": 3,
             "source": "read('/home/tl/proj/d.csv') // tok12345",
             "outputs": [
                {"output_type": "stream", "name": "stdout", "text": "tok12345 /home/tl/x\n"},
                {"output_type": "display_data", "metadata": {"image/png": {"width": 10, "path": "/x"}, "needs_background": "light", "secret": "s3cret", "text/plain": {"note": "s3cret"}},
                 "data": {"image/png": png, "text/plain": "/home/tl/proj/fig"}},
                {"output_type": "error", "ename": "E", "evalue": "/home/tl/proj", "traceback": ["at /home/tl/proj/a.ts:1"]}
             ]},
            {"cell_type": "raw", "metadata": {"format": "text/html", "other": "/home/tl"}, "source": "<p>raw</p>"},
            {"cell_type": "heading", "metadata": {}, "source": "old /home/tl/proj"},
            {"cell_type": "code", "metadata": {}, "execution_count": 4, "source": "",
             "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"image/png": "not base64 /home/tl/proj"}}]}
        ]));
        n.metadata
            .insert("ganymede".into(), json!({"params": {"key": "s3cret"}}));
        n.metadata.insert("signature".into(), json!("sha256:abc"));
        let opts = HtmlOptions {
            redact: vec![
                ("/home/tl".into(), "~".into()),
                ("/home/tl/proj".into(), ".".into()),
                ("tok12345".into(), "[token]".into()),
            ],
            download: true,
            ..Default::default()
        };
        let page = html(&n, &opts);
        assert!(page.contains("data-file=\"2026-11-11-quakes.ipynb\""));
        let start = page.find("id=\"notebook\">").unwrap();
        let script = &page[start..start + page[start..].find("</script>").unwrap()];
        assert!(!script.contains('<'), "no raw < in the copy");
        for leak in [
            "/home/tl",
            "tok12345",
            "s3cret",
            "signature",
            "metadata-must-not-leak",
            "history",
            "tags",
            "2026-11-11T00",
        ] {
            assert!(!script.contains(leak), "{leak} leaked into the copy");
        }
        let c = copy(&page);
        assert_eq!(c["nbformat"], 4);
        assert_eq!(
            c["metadata"],
            json!({
                "kernelspec": {"name": "cdp-node", "display_name": "TypeScript (Node)", "language": "typescript"},
                "language_info": {"name": "typescript"}
            })
        );
        let cells = c["cells"].as_array().unwrap();
        assert_eq!(cells.len(), 4, "the unknown cell is left out");
        assert_eq!(cells[3]["outputs"][0]["data"]["image/png"], "not base64 .");
        assert_eq!(cells[0]["metadata"], json!({}));
        assert!(cells[0]["source"]
            .as_str()
            .unwrap()
            .ends_with("In . </script><b>"));
        assert_eq!(cells[0]["attachments"]["p.png"]["image/png"], json!(png));
        assert_eq!(
            cells[1]["metadata"],
            json!({"ganymede": {"agent": {"by": "claude-code", "mode": "recorded"}}})
        );
        assert_eq!(cells[1]["execution_count"], 3);
        assert_eq!(cells[1]["source"], "read('./d.csv') // [token]");
        let outputs = cells[1]["outputs"].as_array().unwrap();
        assert_eq!(outputs[0]["text"], "[token] ~/x\n");
        assert_eq!(outputs[1]["data"]["image/png"], json!(png));
        assert_eq!(
            outputs[1]["metadata"],
            json!({"image/png": {"width": 10}, "needs_background": "light"})
        );
        assert_eq!(outputs[1]["data"]["text/plain"], "./fig");
        assert_eq!(outputs[2]["traceback"][0], "at ./a.ts:1");
        assert_eq!(cells[2]["metadata"], json!({"format": "text/html"}));
        // The copy reads back as a notebook.
        let back: Notebook = serde_json::from_value(c).unwrap();
        assert_eq!(back.cells.len(), 4);
    }

    #[test]
    fn notebook_copy_keeps_journal_flag_and_strips_other_ganymede_keys() {
        let mut n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": "# Journal"}]));
        n.metadata.insert(
            "ganymede".into(),
            json!({"journal": true, "params": {"secret": "s3cret"}}),
        );
        let page = html(
            &n,
            &HtmlOptions {
                download: true,
                ..Default::default()
            },
        );
        let c = copy(&page);
        assert_eq!(c["metadata"]["ganymede"], json!({"journal": true}));
        assert!(!page.contains("s3cret"));

        for value in [json!(false), json!("true"), json!(1)] {
            let mut other =
                nb(json!([{"cell_type": "markdown", "metadata": {}, "source": "# Plain"}]));
            other
                .metadata
                .insert("ganymede".into(), json!({"journal": value}));
            let page = html(
                &other,
                &HtmlOptions {
                    download: true,
                    ..Default::default()
                },
            );
            let c = copy(&page);
            assert!(c["metadata"].get("ganymede").is_none(), "{c}");
        }
    }

    /// The page says how it shows code, so a client that asked for a mode
    /// can tell a server that ignored it.
    #[test]
    fn page_names_its_code_mode() {
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": "Plain."}]));
        for mode in [CodeMode::Shown, CodeMode::Folded, CodeMode::Hidden] {
            let page = html(
                &n,
                &HtmlOptions {
                    code: mode,
                    ..Default::default()
                },
            );
            let meta = format!("<meta name=\"ganymede-code\" content=\"{}\">", mode.name());
            assert!(
                page[..page.find("</head>").unwrap()].contains(&meta),
                "{mode:?}"
            );
            assert_eq!(mode.name().parse::<CodeMode>().unwrap(), mode);
            let upper = mode.name().to_ascii_uppercase();
            assert_eq!(upper.parse::<CodeMode>().unwrap(), mode);
        }
    }

    #[test]
    fn no_copy_unless_asked() {
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": "Plain."}]));
        let page = html(&n, &HtmlOptions::default());
        assert!(!page.contains("id=\"notebook\""));
        assert!(!page.contains("id=\"download\""));
    }

    #[test]
    fn table_output_from_its_rows() {
        let rows: Vec<Value> = (0..150)
            .map(|i| json!({"moon": format!("m{i}"), "r": i}))
            .collect();
        let mut first = rows.clone();
        first[0] = json!({"moon": "<b>Io</b> /home/me/x", "r": null});
        first[1] = json!({"moon": "w".repeat(5000), "r": 1});
        first[2] = json!({"moon": "x".repeat(1000), "r": 2});
        let n = nb(
            json!([{"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "x",
            "outputs": [{"output_type": "execute_result", "execution_count": 1, "metadata": {},
                "data": {
                    "application/vnd.dataresource+json": {
                        "schema": {"fields": [{"name": "moon", "type": "string"}, {"name": "r", "type": "integer"}]},
                        "data": first,
                        "ganymede": {"rows": 12345, "shown": 150, "title": "Moons"}
                    },
                    "text/html": "<table><tr><td>fallback</td></tr></table>",
                    "text/plain": "Table"
                }}]}]),
        );
        let opts = HtmlOptions {
            redact: vec![("/home/me".into(), "~".into())],
            ..HtmlOptions::default()
        };
        let page = html(&n, &opts);
        assert!(page.contains("<caption>Moons</caption>"));
        assert!(page.contains("<th>moon<span class=\"type\">string</span></th>"));
        assert!(page.contains("<th class=\"num\">r<span class=\"type\">integer</span></th>"));
        assert!(page.contains("<td>&lt;b&gt;Io&lt;/b&gt; ~/x</td><td class=\"num null\">null</td>"));
        assert!(page.contains("<td>m99</td>"));
        assert!(page.contains(&format!(
            "<td><div class=\"wrap\">{}…</div></td>",
            "w".repeat(999)
        )));
        assert!(page.contains(&format!(
            "<td><div class=\"wrap\">{}</div></td>",
            "x".repeat(1000)
        )));
        assert!(!page.contains("<td>m100</td>"), "only the first 100 rows");
        assert!(page.contains("<p class=\"table-rows\">100 of 12,345 rows</p>"));
        assert!(!page.contains("fallback"));
        assert!(!page.contains("/home/me"));
    }

    #[test]
    fn table_output_without_fields_falls_back() {
        let n = nb(
            json!([{"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "x",
            "outputs": [{"output_type": "display_data", "metadata": {},
                "data": {
                    "application/vnd.dataresource+json": {"data": [[1]]},
                    "text/plain": "plain fallback"
                }}]}]),
        );
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("plain fallback"));
        let n = nb(
            json!([{"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "x",
            "outputs": [{"output_type": "display_data", "metadata": {},
                "data": {"application/vnd.dataresource+json": {
                    "schema": {"fields": [{"name": "a"}]}, "data": [[1], [2]]}}}]}]),
        );
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("<p class=\"table-rows\">2 rows embedded</p>"));
        assert!(page.contains("<th>a</th>"));
    }

    #[test]
    fn table_output_from_pandas_with_number_labels() {
        // pd.DataFrame(np.arange(6).reshape(2, 3)) with table_schema on.
        let n = nb(
            json!([{"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "x",
            "outputs": [{"output_type": "execute_result", "execution_count": 1, "metadata": {},
                "data": {"application/vnd.dataresource+json": {
                    "schema": {"fields": [{"name": "index", "type": "integer"}, {"name": 0, "type": "integer"}, {"name": "b"}]},
                    "data": [{"index": 0, "0": 1, "b": null}, {"index": 1, "0": 4}]}}}]}]),
        );
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("<th class=\"num\">0<span class=\"type\">integer</span></th>"));
        assert!(page.contains("<td class=\"num\">1</td><td class=\"null\">null</td>"));
        assert!(
            page.contains("<td class=\"num\">4</td><td></td>"),
            "a missing cell is empty, not null"
        );
        assert!(page.contains("<p class=\"table-rows\">2 rows embedded</p>"));
    }

    #[test]
    fn svg_gets_its_namespace() {
        assert_eq!(
            standalone_svg("<svg viewBox=\"0 0 1 1\"><use xlink:href=\"#a\"/></svg>"),
            "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" viewBox=\"0 0 1 1\"><use xlink:href=\"#a\"/></svg>"
        );
        let full = "<?xml version=\"1.0\"?><svg xmlns=\"http://www.w3.org/2000/svg\"></svg>";
        assert_eq!(standalone_svg(full), full);
    }

    #[test]
    fn html_output_frames_load_nothing() {
        let n = nb(
            json!([{"cell_type": "code", "metadata": {}, "execution_count": 1, "source": "x",
            "outputs": [{"output_type": "display_data", "metadata": {},
                "data": {"text/html": "<img src=\"https://tracker.example/p.gif\">"}}]}]),
        );
        let page = html(&n, &HtmlOptions::default());
        let csp = format!("content=&quot;{FRAME_CSP}&quot;");
        let at_csp = page.find(&csp.replace('\'', "&#39;")).expect("frame CSP");
        let at_output = page.find("tracker.example").unwrap();
        assert!(at_csp < at_output, "the policy comes before the output");
        assert!(FRAME_CSP.starts_with("default-src 'none'; img-src data:;"));
    }

    #[test]
    fn redaction_keeps_to_whole_names() {
        assert_eq!(
            replace_bounded(
                "/home/tom/a /home/tommy/b /home/tom. /home/tom.bak x/home/tom",
                "/home/tom",
                "~"
            ),
            "~/a /home/tommy/b ~. /home/tom.bak x~"
        );
        assert_eq!(
            replace_bounded("tok123 xtok1234", "tok123", "[t]"),
            "[t] xtok1234"
        );
        assert_eq!(
            replace_bounded("/mnt/srv/nb/x (/srv/nb/y) file:///srv/nb", "/srv/nb", "."),
            "/mnt/srv/nb/x (./y) file://."
        );
        assert_eq!(
            replace_bounded(
                "cc -I/home/tom/include -L/home/tom/lib -v/srv/nb:/data",
                "/home/tom",
                "~"
            ),
            "cc -I~/include -L~/lib -v/srv/nb:/data"
        );
        assert_eq!(
            replace_bounded("-v/srv/nb:/data", "/srv/nb", "."),
            "-v.:/data"
        );
        assert_eq!(
            replace_bounded(
                "/mnt/v1.2/srv/nb/x /mnt/.cache/srv/nb ./srv/nb/x",
                "/srv/nb",
                "."
            ),
            "/mnt/v1.2/srv/nb/x /mnt/.cache/srv/nb ../x"
        );
        assert_eq!(
            replace_bounded(
                "cd ../home/tom/x ~/../home/tom .../home/tom/x",
                "/home/tom",
                "~"
            ),
            "cd ..~/x ~/..~ ...~/x"
        );
        for root in ["/", "//", "C:\\", "\\", ""] {
            assert!(is_root_like(root), "{root}");
        }
        assert!(!is_root_like("/srv"));
        let n =
            nb(json!([{"cell_type": "markdown", "metadata": {}, "source": "See https://x.org/a"}]));
        let page = html(
            &n,
            &HtmlOptions {
                redact: vec![("/".into(), ".".into())],
                ..Default::default()
            },
        );
        assert!(page.contains("https://x.org/a"));
    }

    #[test]
    fn titles_keep_their_text() {
        for (src, want) in [
            ("# 1. Setup", "<h1>1. Setup</h1>"),
            ("# 2024) Results", "<h1>2024) Results</h1>"),
            ("# - draft", "<h1>- draft</h1>"),
            ("# Intro to C#", "<h1>Intro to C#</h1>"),
            ("# Closed ##", "<h1>Closed</h1>"),
        ] {
            let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": src}]));
            let page = html(&n, &HtmlOptions::default());
            assert!(
                page.contains(want),
                "{src}: {}",
                &page[page.find("<h1>").unwrap()..][..60]
            );
        }
    }

    #[test]
    fn raw_img_attachments_and_data_svg() {
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source":
            "<img srcset=\"b.png 2x\" src=\"attachment:a.png\" width=\"40\" onerror=\"x()\">\n\n![s](data:image/svg+xml,%3Csvg%3E)\n\n[^1] footnote",
            "attachments": {"a.png": {"image/png": "iVBORw0KGgo="}}}]));
        let page = html(&n, &HtmlOptions::default());
        assert!(
            page.contains("<img src=\"data:image/png;base64,iVBORw0KGgo=\" alt=\"\">"),
            "{page}"
        );
        assert!(!page.contains("onerror"));
        assert!(page.contains("<img src=\"data:image/svg+xml,%3Csvg%3E\""));
        assert!(!page.contains("footnote-definition") && !page.contains("id=\"1\""));
        let n = nb(
            json!([{"cell_type": "markdown", "metadata": {}, "source": "$a*b + c*d$ and\n\n$$x_1 < y$$"}]),
        );
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("<code>a*b + c*d</code>"), "{page}");
        assert!(
            page.contains("<code class=\"math\">x_1 &lt; y</code>"),
            "{page}"
        );
    }

    #[test]
    fn person_mark_follows_shown_cells() {
        // An empty person cell and the title cell's own text mark nothing.
        let n = nb(json!([
            {"cell_type": "markdown", "metadata": {}, "source": "# T\n\nLead."},
            {"cell_type": "markdown", "metadata": agent_meta("note"), "source": "Note."},
            {"cell_type": "markdown", "metadata": {}, "source": "  "},
        ]));
        let page = html(&n, &HtmlOptions::default());
        assert!(!page.contains("by-person\""));
        assert!(!page.contains("a person"));
        assert!(page.contains("Journal kept by claude-code<"));
    }

    #[test]
    fn headings_dedupe_and_demote() {
        let n = nb(json!([
            {"cell_type": "markdown", "metadata": {}, "source": "Intro"},
            {"cell_type": "markdown", "metadata": {}, "source": "# Part\n\n## Part"},
        ]));
        let page = html(&n, &HtmlOptions::default());
        assert!(page.contains("<h2 id=\"s-part\">Part</h2>"));
        assert!(page.contains("<h2 id=\"s-part-2\">Part</h2>"));
    }

    #[test]
    fn currency_dollars_are_not_misparsed_as_inline_math() {
        let src = [
            "1. **Funnel:** 293 customers billing $16.11M a year.",
            "2. **Deals:** 22 open opportunities ($182,747) at 13 customers.",
            "3. **Rankings:** urgency ignores deal size ($0 and $78,990 both get 35), Inspire ($1.20M) is #32.",
            "",
            "- **A's flaw:** bills $1,688 a year.",
            "- **B's flaw:** $0 (Horizon) or $78,990. Inspire Communities ($1.20M) sits at B #32.",
            "",
            "Rescued formatting: ($0 and **bold** ($1.20M)), plus $x + 1$, $\\text{if $x > 0$}$, and $\\$5 + \\$10$.",
            "",
            "Following math: ($0), ($1.20M), ($x + 1$) and ($0) and ($1.20M) and **$y + 1$** and ($0), ($1.20M), ($$z + 1$$).",
            "",
            "$$x_1 < y$$",
            "",
            "Code spans: Cost is $0 and run `echo ($1.20M)` or check `$1`.",
            "",
            "Autolink: Cost is $0, see <https://example.com/$1>.",
            "",
            "Inline HTML: Cost is $0 <img src=\"data:image/png;base64,iVBORw0KGgo=\" alt=\"($1)\">.",
            "",
            "    const literal = \"($0 and ($1.20M))\";",
            "",
            "```sh",
            "echo ($0 and ($1.20M))",
            "```",
        ]
        .join("\n");
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": src}]));
        let page = html(&n, &HtmlOptions::default());
        assert!(
            page.contains("($0 and $78,990 both get 35), Inspire ($1.20M) is #32."),
            "{page}"
        );
        assert!(
            page.contains("$0 (Horizon) or $78,990. Inspire Communities ($1.20M) sits at B #32."),
            "{page}"
        );
        assert!(
            page.contains("($0 and <strong>bold</strong> ($1.20M)), plus <code>x + 1</code>"),
            "{page}"
        );
        assert!(
            page.contains(
                "Following math: ($0), ($1.20M), (<code>x + 1</code>) and ($0) and ($1.20M) and <strong><code>y + 1</code></strong> and ($0), ($1.20M), (<code class=\"math\">z + 1</code>)."
            ),
            "{page}"
        );
        assert!(
            page.contains("<code>\\text{if $x &gt; 0$}</code>"),
            "{page}"
        );
        assert!(page.contains("<code>\\$5 + \\$10</code>"), "{page}");
        assert!(
            page.contains("<code class=\"math\">x_1 &lt; y</code>"),
            "{page}"
        );
        // Raw constructs following a currency `$` must not get a synthetic `\`.
        assert!(
            page.contains(
                "Cost is $0 and run <code>echo ($1.20M)</code> or check <code>$1</code>."
            ),
            "{page}"
        );
        assert!(
            page.contains(
                "Cost is $0, see <a href=\"https://example.com/$1\">https://example.com/$1</a>."
            ),
            "{page}"
        );
        assert!(
            page.contains("<img src=\"data:image/png;base64,iVBORw0KGgo=\" alt=\"($1)\">"),
            "{page}"
        );
        assert!(
            page.contains("const literal = &quot;($0 and ($1.20M))&quot;;"),
            "{page}"
        );
        // Positive assertion on the highlighted `sh` fenced block (also checks no `\` was injected).
        assert!(
            page.contains(&format!(
                "<pre><code class=\"language-sh\">{}</code></pre>",
                highlight("echo ($0 and ($1.20M))\n", "sh")
            )),
            "{page}"
        );
    }

    fn render_md(src: &str) -> String {
        let n = nb(json!([{"cell_type": "markdown", "metadata": {}, "source": src}]));
        html(&n, &HtmlOptions::default())
    }

    #[test]
    fn currency_before_digit_starting_math_keeps_the_math() {
        let cases = [
            (
                "($0), ($1.20M), ($2x + 1$).",
                "($0), ($1.20M), (<code>2x + 1</code>).",
            ),
            ("($0) and ($1 + 2$).", "($0) and (<code>1 + 2</code>)."),
            (
                "Price is $5 so **$2n + 1$** is prime.",
                "Price is $5 so <strong><code>2n + 1</code></strong> is prime.",
            ),
            (
                "Revenue is $0 ($2^n$ rows).",
                "Revenue is $0 (<code>2^n</code> rows).",
            ),
            (
                "($0) and ($1 + 2$), ($3 + 4$).",
                "($0) and (<code>1 + 2</code>), (<code>3 + 4</code>).",
            ),
            (
                "($1), ($2x$) and ($3), ($4)",
                "($1), (<code>2x</code>) and ($3), ($4)",
            ),
            (
                "Pay $1 and $2x$ then $3y$.",
                "Pay $1 and <code>2x</code> then <code>3y</code>.",
            ),
            (
                "($0), ($1.20M), ($x + 1$)",
                "($0), ($1.20M), (<code>x + 1</code>)",
            ),
        ];
        for (src, want) in cases {
            let page = render_md(src);
            assert!(page.contains(want), "{src}\n{page}");
        }
    }

    #[test]
    fn currency_collisions_in_a_long_list_are_all_escaped() {
        // Each item collides (`$0), ($` closes before the `5`), so the cell
        // needs more than 256 escapes, one per block per pass.
        let src = (1..=300)
            .map(|i| format!("- item {i} ($0), ($5)"))
            .collect::<Vec<_>>()
            .join("\n");
        let page = render_md(&src);
        for i in [1, 2, 255, 256, 257, 260, 299, 300] {
            assert!(
                page.contains(&format!("<li>item {i} ($0), ($5)</li>")),
                "item {i}"
            );
        }
        assert_eq!(page.matches("($0), ($5)</li>").count(), 300);
        assert!(!page.contains("<code>"), "no math expected");
    }

    #[test]
    fn plans_and_variables_after_currency_stay_literal() {
        for (src, want) in [
            (
                "Plans: Free ($0), Pro ($12/mo), Team ($N/seat, min $50).",
                "Plans: Free ($0), Pro ($12/mo), Team ($N/seat, min $50).",
            ),
            ("($0), ($1.20M), ($x), ($5)", "($0), ($1.20M), ($x), ($5)"),
            (
                "Args ($0), ($1) and ($HOME/$2).",
                "Args ($0), ($1) and ($HOME/$2).",
            ),
        ] {
            let page = render_md(src);
            assert!(page.contains(want), "{src}\n{page}");
            assert!(!page.contains("<code>"), "{src}\n{page}");
        }
    }

    #[test]
    fn forgotten_dollar_is_not_reconsidered() {
        // `$1 + 2$` is real math (forgotten after its trial); `$3` and `$4`
        // are a later collision that must not drag `$1 + 2$` back in.
        let page = render_md("($0) and ($1 + 2$) then ($3), ($4) end.");
        assert!(
            page.contains("($0) and (<code>1 + 2</code>) then ($3), ($4) end."),
            "{page}"
        );
    }

    #[test]
    fn one_paragraph_chain_past_the_pass_cap_leaves_its_tail() {
        // Each pass escapes one `$` in the block, so a chain of 300 collisions
        // in one paragraph needs 300 passes; the cap of 256 stops after `$256`.
        let src = (1..=300)
            .map(|i| format!("(${i})"))
            .collect::<Vec<_>>()
            .join(", ");
        let page = render_md(&src);
        assert!(
            page.contains("($255), ($256), (<code>257), (</code>258), (<code>259), (</code>260)"),
            "{page}"
        );
        assert!(page.contains("($1), ($2), ($3)"), "{page}");
    }

    #[test]
    fn raw_constructs_before_real_math_get_no_backslash() {
        let page = render_md("Cost is $0 and run `echo ($1)` then ($x + 1$).");
        assert!(
            page.contains("Cost is $0 and run <code>echo ($1)</code> then (<code>x + 1</code>)."),
            "{page}"
        );
        let page = render_md("Cost is $0, see <https://example.com/$1> and ($x + 1$).");
        assert!(
            page.contains(
                "Cost is $0, see <a href=\"https://example.com/$1\">https://example.com/$1</a> and (<code>x + 1</code>)."
            ),
            "{page}"
        );
    }

    #[test]
    fn only_the_leftmost_candidate_in_a_block_is_escaped_per_pass() {
        // From the first parse alone, `$) and ($` (before `3`) is a second
        // collision, but it is the closing `$` of the real `$2x$`: escaping
        // it too would break that math. It pairs differently after `$1` is
        // escaped, so it is only judged on the next pass.
        let page = render_md("($1), ($2x$) and ($3), ($4)");
        assert!(
            page.contains("<p>($1), (<code>2x</code>) and ($3), ($4)</p>"),
            "{page}"
        );
    }

    #[test]
    fn inline_tags_do_not_split_a_block_for_the_per_pass_limit() {
        // As above, but the second stale collision comes after a `**..**` pair
        // that only exists in the first parse (it is inside real math later).
        let page = render_md("($1), ($2 **x** y$) and ($3), ($4)");
        assert!(
            page.contains("<p>($1), (<code>2 **x** y</code>) and ($3), ($4)</p>"),
            "{page}"
        );
    }

    #[test]
    fn digit_dollars_shift_with_escapes_from_earlier_blocks_and_positions() {
        let page = render_md("A $0 and $5.\n\n($0), ($1.20M), ($x + 1$)\n\nB $0 and $5.\n\n($0), ($1.20M), ($2x + 1$)");
        assert!(page.contains("<p>A $0 and $5.</p>"), "{page}");
        assert!(
            page.contains("<p>($0), ($1.20M), (<code>x + 1</code>)</p>"),
            "{page}"
        );
        assert!(page.contains("<p>B $0 and $5.</p>"), "{page}");
        assert!(
            page.contains("<p>($0), ($1.20M), (<code>2x + 1</code>)</p>"),
            "{page}"
        );
    }

    #[test]
    fn multi_line_math_in_blockquotes_and_list_items_survives_the_trial() {
        let page = render_md("> ($0), ($1.20M), ($\\alpha +\n> 1$)");
        assert!(
            page.contains("($0), ($1.20M), (<code>\\alpha +\n1</code>)"),
            "{page}"
        );
        let page = render_md("- ($0), ($1.20M), ($\\alpha +\n  1$)");
        assert!(
            page.contains("($0), ($1.20M), (<code>\\alpha +\n1</code>)"),
            "{page}"
        );
    }

    #[test]
    fn closing_punctuation_after_a_real_math_close_is_not_an_opening() {
        for (src, want) in [
            (
                "($0) and ($1 + 2$), ($x$)",
                "($0) and (<code>1 + 2</code>), (<code>x</code>)",
            ),
            (
                "($0) and ($1 + 2$), ($\\gamma$)",
                "($0) and (<code>1 + 2</code>), (<code>\\gamma</code>)",
            ),
        ] {
            let page = render_md(src);
            assert!(page.contains(want), "{src}\n{page}");
        }
    }

    #[test]
    fn raw_construct_opened_inside_the_span_uses_the_whole_cell_trial() {
        // Escaping the remembered dollar lets a backtick, `<` or `]` between
        // it and the closing `$` open a code span, inline HTML or a link
        // destination or title that encloses the closing `$`, so the one-line slice trial would decide wrongly.
        // The decision must not depend on whether the block wraps.
        for src in [
            "($0), ($1 + `x$`) and ($y$)",
            "($0), ($1 + <b x=\"$\">) and ($y$)",
            "($0), ($1 + [x](http://e.com/$-y$z) w",
            "($0), ($1 + [x](u \"t$-y$z\") w",
            "($0), ($1 + ![x](u/$-y$z) w",
            "[a ($0), ($1](u/$-y$z) w",
        ] {
            let one_line = escape_currency_math(src, Options::ENABLE_MATH);
            let wrapped_src = format!("{src}\nmore");
            let wrapped = escape_currency_math(&wrapped_src, Options::ENABLE_MATH);
            assert_eq!(format!("{one_line}\nmore"), wrapped, "{src}");
            assert!(one_line.contains("\\$0), ($1"), "{src}: {one_line}");
        }
        let page = render_md("($0), ($1 + `x$`) and ($y$)");
        assert!(page.contains("(<code>1 + `x</code>`)"), "{page}");
    }

    #[test]
    fn real_math_after_currency_settles_in_few_passes() {
        // Without forgetting the remembered dollar every pass re-runs the trial.
        let (text, passes) =
            escape_currency_math_counted("($0) and ($1 + 2$).", Options::ENABLE_MATH);
        assert_eq!(text, "(\\$0) and ($1 + 2$).");
        assert!(passes <= 3, "{passes} passes");
    }
}
