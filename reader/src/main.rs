//! reader: HTML file in -> "is it an article?" + extracted article out.
//!
//! Usage: reader [--whole] [--format html|md] [--url URL] [--charset NAME] IN.html [OUT]
//!        reader --render IN.md OUT.html [IMAGE_DIR MAX_WIDTH MAX_HEIGHT]
//! --render turns Markdown into HTML for showing it, and with IMAGE_DIR downloads
//! its pictures into that folder. Without it, pictures are left out.
//! When that takes long, OUT.html first appears with the pictures there are by then.
//! Exit codes: 0 = readable (OUT written), 3 = not readable, 4 = gave up (too slow),
//! 1 = bad input/usage. Treat everything except 0 as "show the original page".
//! --whole skips the article search and converts the entire page to Markdown.
//! --cached is like --render but never downloads. Exit 2 means HTML written
//! with pictures left to fetch. --background downloads and stops with KOReader.

mod images;

use dom_smoothie::dom_query::{Document, NodeRef, Selection};
use dom_smoothie::{is_probably_readable, Config, Extracted, Readability};
use std::{env, fs, process::exit, time::Instant};

const MAX_ELEMENTS: usize = 60_000;
/// Same as Readability's own `charThreshold`.
const MIN_ARTICLE_CHARS: usize = 500;
/// Above this share of link text the "article" is really a list of links.
const MAX_LINK_DENSITY: f32 = 0.5;
/// Accept without the quick check's blessing only if long and light on links.
const STRONG_CHARS: usize = 2_000;
const STRONG_LINK_DENSITY: f32 = 0.25;

/// Pathological pages (tens of thousands of nested tags) take minutes; give up instead.
const TIME_LIMIT_SECS: u64 = 15;

/// "https://site.example/" is a front page, not an article, however wordy it is.
fn is_front_page(url: &str) -> bool {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    let rest = rest.split(['?', '#']).next().unwrap_or("");
    let path = rest.split_once('/').map_or("", |(_, p)| p);
    path.is_empty() || path.starts_with("index.") && !path.contains('/')
}

fn die(msg: &str) -> ! {
    eprintln!("error: {msg}");
    exit(1)
}

/// BOM, then HTTP charset, then valid UTF-8, then <meta charset>, then windows-1252.
fn decode(bytes: &[u8], http_charset: Option<&str>) -> String {
    use encoding_rs::{Encoding, WINDOWS_1252};
    if let Some((enc, _)) = Encoding::for_bom(bytes) {
        return enc.decode(bytes).0.into_owned();
    }
    if let Some(enc) = http_charset.and_then(|c| Encoding::for_label(c.as_bytes())) {
        return enc.decode(bytes).0.into_owned();
    }
    if let Ok(s) = std::str::from_utf8(bytes) {
        return s.to_owned();
    }
    let head = String::from_utf8_lossy(&bytes[..bytes.len().min(4096)]).to_ascii_lowercase();
    let label = head.split("charset=").nth(1).map(|s| {
        s.trim_start_matches(['"', '\''])
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric() || "-_".contains(*c))
            .collect::<String>()
    });
    label
        .and_then(|l| Encoding::for_label(l.as_bytes()))
        .unwrap_or(WINDOWS_1252)
        .decode(bytes)
        .0
        .into_owned()
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

/// (visible characters without whitespace, share of them that sit inside links)
fn text_stats(doc: &Selection) -> (usize, f32) {
    let count = |t: &str| t.chars().filter(|c| !c.is_whitespace()).count();
    let all = count(&doc.text());
    let linked = count(&doc.select("a").text());
    (all, if all == 0 { 1.0 } else { linked as f32 / all as f32 })
}

/// Leaves each picture with only its best address and its description.
fn tidy_images(doc: &Selection, base: Option<&str>) {
    for img in doc.select("img").iter() {
        let attr = |name: &str| img.attr(name).map(|v| v.trim().to_string()).filter(|v| !v.is_empty());
        let mut set = attr("srcset").or_else(|| attr("data-srcset")).unwrap_or_default();
        let src = attr("src").filter(|s| !s.starts_with("data:")).or_else(|| attr("data-src")).unwrap_or_default();
        if set.is_empty() && src.is_empty() {
            let source = img.parent().select("source[srcset]").first();
            set = source.attr("srcset").map(|v| v.to_string()).unwrap_or_default();
        }
        let Some(url) = images::best_source(&src, &set) else {
            img.remove();
            continue;
        };
        let url = base.map_or(url.clone(), |b| images::absolute(b, &url));
        let url = url.replace(' ', "%20").replace('(', "%28").replace(')', "%29");
        let alt: String = attr("alt").unwrap_or_default().replace(['[', ']', '\n', '\r'], " ");
        img.replace_with_html(format!("<img src=\"{}\" alt=\"{}\">", escape(&url).replace('"', "%22"), escape(&alt).replace('"', "&quot;")));
    }
    doc.select("picture > source").remove();
    doc.select("picture").rename("span");
}

/// Markdown without link titles (some parsers trip over them) or empty links.
/// Pictures that are links become plain pictures.
fn to_markdown(root: NodeRef, base: Option<&str>) -> String {
    let doc = Selection::from(root);
    tidy_images(&doc, base);
    doc.select("svg, video, audio, iframe, object, canvas, script, style, noscript, template, input, select, textarea").remove();
    for a in doc.select("a").iter() {
        a.remove_attr("title");
        if a.text().trim().is_empty() {
            if a.select("img").is_empty() {
                a.remove();
            } else {
                a.remove_attr("href");
                a.rename("span");
            }
        }
    }
    // Tables without headings are almost always page layout, not data.
    for t in doc.select("table").iter().filter(|t| t.select("th").is_empty() && t.select("table").is_empty()) {
        t.select("td").append_html(" ");
        t.select("td").rename("span");
        t.select("tr").rename("p");
        t.select("tbody, thead, tfoot").rename("div");
        t.rename("div");
    }
    root.md(None).trim().to_string()
}

/// A heading or byline is one line of literal text.
fn literal(s: &str) -> String {
    let mut out = String::new();
    for c in s.trim().chars() {
        if "\\*_`[]<>&~|#".contains(c) {
            out.push('\\');
        }
        out.push(if c.is_control() { ' ' } else { c });
    }
    out
}

fn one_line(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Is `title` the heading, or the heading and the site's name ("Heading | Site")?
fn repeats(title: &str, heading: &str) -> bool {
    title.strip_prefix(heading).is_some_and(|rest| {
        rest.is_empty() || [" - ", " | ", " \u{2013} ", " \u{2014} ", " \u{b7} "].iter().any(|s| rest.starts_with(s))
    })
}

fn whole_page(html: &str, base: Option<&str>) -> Option<String> {
    let doc = Document::from(html);
    let mut title = one_line(&doc.select("title").first().text());
    // The title goes on top, so the page's own copy of it is left out.
    for h in doc.select("h1").iter() {
        let own = one_line(&h.text());
        if !own.is_empty() && h.select("img").is_empty() && repeats(&title, &own) {
            title = own; // without the site's name
            h.remove();
            break;
        }
    }
    let title = literal(&title);
    let body = to_markdown(doc.root(), base);
    let title = if title.is_empty() { title } else { format!("# {title}\n\n") };
    // Pages built by scripts have next to no text of their own.
    (body.chars().filter(|c| c.is_alphanumeric()).count() >= 100).then(|| format!("{title}{body}\n"))
}

fn render(a: &Extracted, md: bool) -> String {
    let byline = a.metadata.byline.as_deref().unwrap_or("").trim();
    let title = a.metadata.title.trim();
    if md {
        let by = if byline.is_empty() { String::new() } else { format!("*{}*\n\n", literal(byline)) };
        format!("# {}\n\n{by}{}\n", literal(title), to_markdown(a.root(), None))
    } else {
        let by = if byline.is_empty() { String::new() } else { format!("<p><i>{}</i></p>\n", escape(byline)) };
        format!(
            "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>{t}</title></head>\n<body><h1>{t}</h1>\n{by}{}\n</body></html>\n",
            a.root().html(),
            t = escape(title)
        )
    }
}

/// Raw HTML blocks can span several Markdown events. Keep their text and
/// simple formatting, but never let them name resources for the viewer.
fn clean_block(raw: &str) -> String {
    let doc = Document::fragment(raw);
    let mut stack = vec![(doc.root(), "")];
    let mut out = String::new();
    while let Some((node, close)) = stack.pop() {
        if !close.is_empty() {
            out.push_str(close);
            continue;
        }
        if node.is_text() {
            out.push_str(&escape(&node.text()));
            continue;
        }
        match node.node_name().as_deref() {
            Some("br") => out.push_str("<br>"),
            Some(tag @ ("sup" | "sub")) if node.attrs().is_empty() => {
                out.push_str(if tag == "sup" { "<sup>" } else { "<sub>" });
                stack.push((node, if tag == "sup" { "</sup>" } else { "</sub>" }));
            }
            _ => {}
        }
        stack.extend(node.children_it(true).map(|child| (child, "")));
    }
    out
}

fn web_link(url: &str) -> bool {
    let prefix = url.split(['/', '?', '#']).next().unwrap_or("");
    !url.contains(|c: char| c.is_control() || c == '\\') && url == url.trim()
        && (!prefix.contains(':') || url.get(..7).is_some_and(|s| s.eq_ignore_ascii_case("http://"))
            || url.get(..8).is_some_and(|s| s.eq_ignore_ascii_case("https://")))
}

/// If KOReader dies, stop its helper, and if the helper dies, stop curl too.
#[cfg(target_os = "linux")]
fn stop_with_parent() -> std::io::Result<()> {
    unsafe {
        if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL) != 0 || libc::getppid() == 1 {
            return Err(std::io::ErrorKind::Interrupted.into());
        }
    }
    Ok(())
}

fn render_markdown(input: &str, output: &str, pictures: Option<(&str, (u32, u32))>, cached: bool) {
    let bytes = fs::read(input).unwrap_or_else(|e| die(&format!("{input}: {e}")));
    let text = String::from_utf8_lossy(&bytes);
    let write = |found: &Pictures| {
        let part = format!("{output}.part");
        let html = page_html(&text, found, pictures.is_some());
        fs::write(&part, html).and_then(|_| fs::rename(&part, output)).unwrap_or_else(|e| die(&format!("{output}: {e}")));
    };
    let Some((dir, max)) = pictures else { return write(&Pictures::new()) };
    // When the pictures take long, OUT is written twice.
    let (found, pending) = images::fetch(&picture_urls(&text), std::path::Path::new(dir), max, cached, |found| {
        if !found.is_empty() {
            write(&found);
        }
    });
    write(&found);
    if pending {
        exit(2);
    }
}

type Pictures = std::collections::HashMap<String, images::Picture>;

fn parse(text: &str) -> pulldown_cmark::Parser<'_> {
    use pulldown_cmark::{Options, Parser};
    Parser::new_ext(text, Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH)
}

fn picture_urls(text: &str) -> Vec<String> {
    use pulldown_cmark::{Event, Tag};
    let url = |e| if let Event::Start(Tag::Image { dest_url, .. }) = e { Some(dest_url.to_string()) } else { None };
    parse(text).filter_map(url).collect()
}

/// `captions`: pictures that were not found leave their description.
fn page_html(text: &str, found: &Pictures, captions: bool) -> String {
    use pulldown_cmark::{html, Event, LinkType, Tag, TagEnd};
    let mut out = String::with_capacity(text.len() * 5 / 4);
    let mut inside: Option<(String, String)> = None; // address and description of the current picture
    let mut block = String::new();
    let mut links = vec![];
    let mut scripts = vec![];
    let mut nested = 0;
    let events = parse(text).filter_map(|event| match (&mut inside, event) {
        (None, Event::Start(Tag::Image { dest_url, .. })) => {
            inside = Some((dest_url.to_string(), String::new()));
            None
        }
        (Some(_), Event::Start(Tag::Image { .. })) => { nested += 1; None }
        (Some(_), Event::End(TagEnd::Image)) if nested > 0 => { nested -= 1; None }
        (Some(_), Event::End(TagEnd::Image)) => {
            let (url, alt) = inside.take()?;
            let html = match found.get(&url) {
                Some(p) => format!("<img src=\"{}\" width=\"{}\" height=\"{}\">", p.file, p.width, p.height),
                None if captions && !alt.trim().is_empty() => format!("<i>[Image: {}]</i>", escape(alt.trim())),
                None => return None,
            };
            Some(Event::InlineHtml(html.into()))
        }
        (Some((_, alt)), Event::Text(t) | Event::Code(t)) => {
            alt.push_str(&t);
            None
        }
        (Some(_), _) => None,
        (None, Event::Html(raw)) => { block.push_str(&raw); None }
        (None, Event::End(TagEnd::HtmlBlock)) => {
            let safe = clean_block(&block);
            block.clear();
            Some(Event::Html(safe.into()))
        }
        (None, Event::InlineHtml(raw)) => {
            let lower = raw.to_ascii_lowercase();
            let tag = lower.trim_start_matches('<').trim_end_matches('>').trim_end();
            match tag {
                "br" | "br/" | "br /" => Some(Event::HardBreak),
                "sup" | "sub" => {
                    scripts.push(if tag == "sup" { "/sup" } else { "/sub" });
                    Some(Event::InlineHtml(raw))
                }
                "/sup" | "/sub" if scripts.last() == Some(&tag) => {
                    scripts.pop();
                    Some(Event::InlineHtml(raw))
                }
                _ => None,
            }
        }
        (None, Event::Start(Tag::Link { link_type, dest_url, title, id })) => {
            let keep = link_type != LinkType::Email && web_link(&dest_url);
            links.push(keep);
            keep.then_some(Event::Start(Tag::Link { link_type, dest_url, title, id }))
        }
        (None, Event::End(TagEnd::Link)) => links.pop()?.then_some(Event::End(TagEnd::Link)),
        (None, event) => Some(event),
    });
    html::push_html(&mut out, events);
    out
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if let [mode, input, output, rest @ ..] = &args[..] {
        if matches!(mode.as_str(), "--render" | "--cached" | "--background") {
            #[cfg(target_os = "linux")]
            if mode == "--background" && stop_with_parent().is_err() {
                exit(1);
            }
            let pictures = match rest {
                [dir, w, h] => Some((&**dir, (w.parse().unwrap_or(1000), h.parse().unwrap_or(1000)))),
                _ => None,
            };
            return render_markdown(input, output, pictures, mode == "--cached");
        }
    }
    let (mut md, mut whole, mut url, mut charset, mut files) = (false, false, None, None, vec![]);
    let mut args = env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--format" => md = args.next().as_deref() == Some("md"),
            "--whole" => whole = true,
            "--url" => url = args.next(),
            "--charset" => charset = args.next(),
            _ => files.push(a),
        }
    }
    let Some(input) = files.first() else { die("usage: reader [--whole] [--format html|md] [--url URL] [--charset NAME] IN [OUT]") };
    let bytes = fs::read(input).unwrap_or_else(|e| die(&format!("{input}: {e}")));

    std::thread::spawn(|| {
        std::thread::sleep(std::time::Duration::from_secs(TIME_LIMIT_SECS));
        eprintln!("error: gave up after {TIME_LIMIT_SECS}s");
        exit(4)
    });

    let t0 = Instant::now();
    let html = decode(&bytes, charset.as_deref());
    if html.contains('\0') {
        die("binary data, not HTML");
    }
    if whole {
        let Some(out) = whole_page(&html, url.as_deref()) else { exit(3) };
        if let Some(path) = files.get(1) {
            fs::write(path, out).unwrap_or_else(|e| die(&format!("{path}: {e}")));
        }
        exit(0)
    }
    let cfg = Config {
        max_elements_to_parse: MAX_ELEMENTS,
        ..Config::default()
    };
    let r = Readability::new(html, url.as_deref(), Some(cfg)).unwrap_or_else(|e| die(&e.to_string()));
    let probably = is_probably_readable(&r.doc, None, None);
    let check_ms = t0.elapsed().as_secs_f64() * 1e3;

    // Mozilla's quick check misses real articles (old table/<br> layouts), so it
    // is only a hint here: always extract, then judge what came out.
    let mut reason = "ok".to_string();
    let (mut chars, mut density, mut out_bytes) = (0, 0.0, 0);
    match r.extract() {
        Ok(a) => {
            // Count from the HTML text so the verdict is the same for html and md.
            let (n, d) = text_stats(&a.selection());
            (chars, density) = (n, d);
            let strong = chars >= STRONG_CHARS && density <= STRONG_LINK_DENSITY;
            if url.as_deref().is_some_and(is_front_page) {
                reason = "front-page".into();
            } else if chars < MIN_ARTICLE_CHARS {
                reason = "too-short".into();
            } else if density > MAX_LINK_DENSITY {
                reason = "mostly-links".into();
            } else if !probably && !strong {
                reason = "weak".into();
            } else {
                let out = render(&a, md);
                out_bytes = out.len();
                if let Some(path) = files.get(1) {
                    fs::write(path, out).unwrap_or_else(|e| die(&format!("{path}: {e}")));
                }
            }
        }
        Err(e) => reason = e.to_string(),
    }
    let readable = reason == "ok";
    println!(
        "readable={} probably={probably} reason={reason:?} in={} out={out_bytes} chars={chars} linkdens={density:.2} check_ms={check_ms:.1} total_ms={:.1}",
        if readable { "yes" } else { "no" },
        bytes.len(),
        t0.elapsed().as_secs_f64() * 1e3
    );
    exit(if readable { 0 } else { 3 })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page_html(text: &str) -> String {
        super::page_html(text, &Pictures::new(), false)
    }

    #[test]
    fn literal_article_text_and_metadata() {
        let title = "A *title* [x](file:a) &lt;div&gt;";
        let html = format!("<title>{title}</title><p>&lt;div&gt; {}</p>", "word ".repeat(150));
        let mut a = Readability::new(html.clone(), None, None).unwrap().extract().unwrap();
        a.metadata.byline = Some("[author](file:b) <img>\n# heading".into());
        for md in [whole_page(&html, None).unwrap(), render(&a, true)] {
            let page = page_html(&md);
            assert!(page.contains(&format!("<h1>{title}</h1>")), "{page}");
            assert!(page.contains("<p>&lt;div&gt; word"));
            assert!(!page.contains("<a ") && !page.contains("<img"));
            if md.contains("author") {
                assert!(page.contains("<em>[author](file:b) &lt;img&gt; # heading</em>"));
            }
        }
    }

    #[test]
    fn whole_page_shows_its_title_once() {
        let page = |title: &str, h1: &str| {
            let html = format!("<title>{title}</title><p>Menu</p><h1>{h1}</h1><p>{}</p>", "word ".repeat(150));
            whole_page(&html, None).unwrap()
        };
        for title in ["Brief", " Brief\n", "Brief | Site", "Brief \u{2014} Site"] {
            let md = page(title, "Brief");
            assert!(md.starts_with("# Brief\n\n") && md.matches("Brief").count() == 1, "{md}");
        }
        for (title, h1) in [("Briefing", "Brief"), ("Site", "Brief")] {
            let md = page(title, h1);
            assert!(md.starts_with(&format!("# {title}\n")) && md.contains("# Brief\n"), "{md}");
        }
        assert!(page("Brief", "<img src='https://a.example/x.png'>Brief").contains("x.png"));
    }

    #[test]
    fn raw_html_cannot_load_resources() {
        let html = page_html("a<br/>b<sup>2</sup><img src=x><i>word</i>\n\n<div>\n<img\n src='local'>text &lt;tag&gt;<br><sub>1</sub><sup id=x>2</sup></div>\n\n![alt](local)");
        assert!(html.contains("a<br />\nb<sup>2</sup>word"), "{html}");
        assert!(html.contains("text &lt;tag&gt;<br><sub>1</sub>2"), "{html}");
        assert!(!html.contains("<img") && !html.contains("local"));
        assert_eq!(page_html("x<sup id=x>2</sup> &lt;div&gt;"), "<p>x2 &lt;div&gt;</p>\n");
    }

    #[test]
    fn only_web_and_relative_links() {
        let html = page_html("[web](https://example.org) [page](../a) [here](#a) [other](/foo) [bad](file:x) [odd](jAvAsCrIpT&#58;x) <a@example.org>");
        assert_eq!(html.matches("<a ").count(), 4, "{html}");
        assert!(html.contains("bad odd a@example.org"), "{html}");
    }
}
