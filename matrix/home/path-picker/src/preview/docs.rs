// docs — the text inside documents. Office files are zip archives of XML,
// read here directly: Word (.docx), OpenDocument text and slides (.odt,
// .odp), spreadsheets (.xlsx, .ods, as a table), PowerPoint (.pptx) and
// EPUB books. PDF goes through poppler (pdfinfo, pdftotext; a scan with no
// text shows its first page instead). Old binary Office files go through
// catdoc, xls2csv and catppt.

use std::borrow::Cow;
use std::collections::HashMap;
use std::io::Read;
use std::process::Command;
use std::time::Duration;

use quick_xml::Reader;
use quick_xml::events::{BytesRef, BytesStart, Event};
use ratatui::style::{Modifier, Style};
use ratatui::text::Line;

use super::{Preview, Request, kv, note, rows_left};
use crate::graphics::{Fit, Picture};
use crate::util::{have, plain_lines, run};

const MAX_TEXT: usize = 120_000;

// ------------------------------------------------------------- zip + xml

pub fn zip_read(archive: &mut zip::ZipArchive<std::fs::File>, name: &str, max: u64) -> Option<String> {
    let f = archive.by_name(name).ok()?;
    let mut s = String::new();
    f.take(max).read_to_string(&mut s).ok()?;
    Some(s)
}

fn open_zip(path: &std::path::Path) -> Option<zip::ZipArchive<std::fs::File>> {
    zip::ZipArchive::new(std::fs::File::open(path).ok()?).ok()
}

fn local(name: &str) -> &str {
    name.rsplit(':').next().unwrap_or(name)
}

pub fn attr(e: &BytesStart, name: &str) -> Option<String> {
    e.attributes()
        .flatten()
        .find(|a| local(a.key.0) == name)
        .and_then(|a| a.normalized_value(quick_xml::XmlVersion::Implicit1_0).ok().map(|v| v.into_owned()))
}

/// An entity: the five of XML, the HTML ones books use, numbers.
fn entity(r: &BytesRef) -> Cow<'static, str> {
    if let Ok(Some(c)) = r.resolve_char_ref() {
        return Cow::Owned(c.to_string());
    }
    Cow::Borrowed(match &**r {
        "amp" => "&",
        "lt" => "<",
        "gt" => ">",
        "quot" => "\"",
        "apos" | "rsquo" | "lsquo" => "'",
        "nbsp" => " ",
        "ldquo" | "rdquo" | "laquo" | "raquo" => "\"",
        "mdash" => "—",
        "ndash" => "–",
        "hellip" => "…",
        "copy" => "©",
        "reg" => "®",
        "trade" => "™",
        "shy" => "",
        _ => "",
    })
}

fn text_of<'a>(ev: &'a Event) -> Option<Cow<'a, str>> {
    match ev {
        Event::Text(t) => Some(t.xml10_content()),
        Event::CData(c) => Some(Cow::Owned(c.to_string())),
        Event::GeneralRef(r) => Some(entity(r)),
        _ => None,
    }
}

fn reader(xml: &str) -> Reader<&[u8]> {
    let mut r = Reader::from_str(xml);
    r.config_mut().trim_text(false);
    r.config_mut().check_end_names = false;
    r
}

#[derive(Clone, Copy, PartialEq)]
enum ParaKind {
    Para,
    Heading,
    Row,
    Rule,
}

/// Paragraphs as preview lines: headings stand out, table rows and slide
/// rules dimmed.
fn lines(paras: Vec<(ParaKind, String)>, t: &crate::config::Theme) -> Vec<Line<'static>> {
    let mut out = Vec::new();
    let mut blank = false;
    for (kind, text) in paras {
        let text = text.trim_end().to_string();
        if text.trim().is_empty() {
            if !blank && !out.is_empty() {
                out.push(Line::raw(""));
                blank = true;
            }
            continue;
        }
        blank = false;
        let style = match kind {
            ParaKind::Heading => Style::new().fg(t.accent).add_modifier(Modifier::BOLD),
            ParaKind::Row => Style::new().fg(t.fg),
            ParaKind::Rule => Style::new().fg(t.fg_dim),
            ParaKind::Para => Style::new().fg(t.fg),
        };
        for l in text.split('\n') {
            out.push(Line::styled(l.replace('\t', "    "), style));
        }
    }
    out
}

fn total(paras: &[(ParaKind, String)]) -> usize {
    paras.iter().map(|(_, s)| s.len()).sum()
}

// ------------------------------------------------------------- word

pub fn docx(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(mut z) = open_zip(&req.path) else {
        p.head.push(note("not a readable .docx", t));
        return;
    };
    core_props(&mut z, p, t);
    if let Some(app) = zip_read(&mut z, "docProps/app.xml", 1 << 20) {
        let pages = xml_value(&app, "Pages");
        let words = xml_value(&app, "Words");
        if pages.is_some() || words.is_some() {
            p.head.push(kv("length", [pages.map(|n| format!("{n} pages")), words.map(|n| format!("{n} words"))].into_iter().flatten().collect::<Vec<_>>().join(" · "), t));
        }
    }
    p.head.push(Line::raw(""));
    let Some(xml) = zip_read(&mut z, "word/document.xml", 64 << 20) else {
        p.body.push(note("no text in this document", t));
        return;
    };
    let mut r = reader(&xml);
    let mut paras: Vec<(ParaKind, String)> = Vec::new();
    let mut cur = String::new();
    let mut heading = false;
    let mut list = false;
    let mut in_t = false;
    let (mut cell, mut row): (String, Vec<String>) = (String::new(), Vec::new());
    let mut cell_depth = 0usize;
    loop {
        let ev = match r.read_event() {
            Ok(Event::Eof) | Err(_) => break,
            Ok(ev) => ev,
        };
        match &ev {
            Event::Start(e) | Event::Empty(e) => {
                let empty = matches!(ev, Event::Empty(_));
                match local(e.name().0) {
                    "t" if !empty => in_t = true,
                    "tab" => cur.push('\t'),
                    "br" | "cr" => cur.push('\n'),
                    "pStyle" => {
                        let v = attr(e, "val").unwrap_or_default().to_lowercase();
                        heading = v.starts_with("heading") || v == "title" || v.starts_with("baslik");
                    }
                    "numPr" => list = true,
                    "tc" if !empty => cell_depth += 1,
                    _ => {}
                }
            }
            Event::End(e) => match local(e.name().0) {
                "t" => in_t = false,
                "p" => {
                    let mut text = std::mem::take(&mut cur);
                    if list && !text.trim().is_empty() {
                        text = format!("  • {text}");
                    }
                    if cell_depth > 0 {
                        if !cell.is_empty() {
                            cell.push(' ');
                        }
                        cell.push_str(text.trim());
                    } else {
                        paras.push((if heading { ParaKind::Heading } else { ParaKind::Para }, text));
                        paras.push((ParaKind::Para, String::new()));
                    }
                    heading = false;
                    list = false;
                }
                "tc" => {
                    cell_depth = cell_depth.saturating_sub(1);
                    row.push(std::mem::take(&mut cell));
                }
                "tr" => {
                    paras.push((ParaKind::Row, std::mem::take(&mut row).join("  │  ")));
                }
                "tbl" => paras.push((ParaKind::Para, String::new())),
                _ => {}
            },
            other => {
                if in_t && let Some(s) = text_of(other) {
                    cur.push_str(&s);
                }
            }
        }
        if total(&paras) > MAX_TEXT {
            break;
        }
    }
    p.wrap = true;
    p.body = lines(paras, t);
}

fn xml_value(xml: &str, tag: &str) -> Option<String> {
    let mut r = reader(xml);
    let mut inside = false;
    loop {
        match r.read_event() {
            Ok(Event::Start(e)) if local(e.name().0) == tag => inside = true,
            Ok(Event::End(e)) if local(e.name().0) == tag => inside = false,
            Ok(Event::Eof) | Err(_) => return None,
            Ok(ev) => {
                if inside && let Some(s) = text_of(&ev) {
                    let s = s.trim().to_string();
                    if !s.is_empty() {
                        return Some(s);
                    }
                }
            }
        }
    }
}

fn core_props(z: &mut zip::ZipArchive<std::fs::File>, p: &mut Preview, t: &crate::config::Theme) {
    let Some(core) = zip_read(z, "docProps/core.xml", 1 << 20) else { return };
    for (label, tag) in [("title", "title"), ("author", "creator"), ("edited by", "lastModifiedBy"), ("modified", "modified")] {
        if let Some(v) = xml_value(&core, tag) {
            p.head.push(kv(label, v.replace('T', " ").trim_end_matches('Z').to_string(), t));
        }
    }
}

// ------------------------------------------------------------- opendocument

pub fn odt(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(mut z) = open_zip(&req.path) else {
        p.head.push(note("not a readable OpenDocument file", t));
        return;
    };
    if let Some(meta) = zip_read(&mut z, "meta.xml", 1 << 20) {
        for (label, tag) in [("title", "title"), ("author", "initial-creator"), ("edited by", "creator")] {
            if let Some(v) = xml_value(&meta, tag) {
                p.head.push(kv(label, v, t));
            }
        }
    }
    p.head.push(Line::raw(""));
    let Some(xml) = zip_read(&mut z, "content.xml", 64 << 20) else {
        p.body.push(note("no text in this document", t));
        return;
    };
    let mut r = reader(&xml);
    let mut paras: Vec<(ParaKind, String)> = Vec::new();
    let mut cur = String::new();
    let mut depth = 0usize; // inside text:p / text:h
    let mut heading = false;
    let mut slide = 0;
    let (mut cell, mut row): (String, Vec<String>) = (String::new(), Vec::new());
    let mut in_cell = 0usize;
    loop {
        let ev = match r.read_event() {
            Ok(Event::Eof) | Err(_) => break,
            Ok(ev) => ev,
        };
        match &ev {
            Event::Start(e) | Event::Empty(e) => {
                let empty = matches!(ev, Event::Empty(_));
                match local(e.name().0) {
                    "p" | "h" if !empty => {
                        depth += 1;
                        heading = local(e.name().0) == "h";
                    }
                    "s" => {
                        let n: usize = attr(e, "c").and_then(|c| c.parse().ok()).unwrap_or(1);
                        cur.push_str(&" ".repeat(n.min(40)));
                    }
                    "tab" => cur.push('\t'),
                    "line-break" => cur.push('\n'),
                    "page" if !empty => {
                        slide += 1;
                        paras.push((ParaKind::Rule, format!("── slide {slide} ──")));
                    }
                    "table-cell" if !empty => in_cell += 1,
                    _ => {}
                }
            }
            Event::End(e) => match local(e.name().0) {
                "p" | "h" => {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        let text = std::mem::take(&mut cur);
                        if in_cell > 0 {
                            if !cell.is_empty() {
                                cell.push(' ');
                            }
                            cell.push_str(text.trim());
                        } else {
                            paras.push((if heading { ParaKind::Heading } else { ParaKind::Para }, text));
                            if slide == 0 {
                                paras.push((ParaKind::Para, String::new()));
                            }
                        }
                    }
                }
                "table-cell" => {
                    in_cell = in_cell.saturating_sub(1);
                    row.push(std::mem::take(&mut cell));
                }
                "table-row" => {
                    let r: Vec<String> = std::mem::take(&mut row);
                    let last = r.iter().rposition(|c| !c.is_empty()).map(|i| i + 1).unwrap_or(0);
                    paras.push((ParaKind::Row, r[..last].join("  │  ")));
                }
                _ => {}
            },
            other => {
                if depth > 0 && let Some(s) = text_of(other) {
                    cur.push_str(&s);
                }
            }
        }
        if total(&paras) > MAX_TEXT {
            break;
        }
    }
    p.wrap = true;
    p.body = lines(paras, t);
}

// ------------------------------------------------------------- tables

/// Rows and columns as an aligned table, the widest columns cut.
fn table(rows: Vec<Vec<String>>, t: &crate::config::Theme, max_cols: usize) -> Vec<Line<'static>> {
    use unicode_width::UnicodeWidthStr;
    let cols = rows.iter().map(|r| r.len()).max().unwrap_or(0).min(max_cols);
    let mut widths = vec![0usize; cols];
    for r in &rows {
        for (i, c) in r.iter().take(cols).enumerate() {
            widths[i] = widths[i].max(c.width().min(28));
        }
    }
    rows.into_iter()
        .enumerate()
        .map(|(n, r)| {
            let cells: Vec<String> = (0..cols)
                .map(|i| {
                    let c = r.get(i).map(String::as_str).unwrap_or("");
                    crate::util::pad_right(&crate::util::fit(c, widths[i]), widths[i])
                })
                .collect();
            let style = if n == 0 { Style::new().fg(t.accent) } else { Style::new().fg(t.fg) };
            Line::styled(cells.join(" │ "), style)
        })
        .collect()
}

pub fn ods(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(mut z) = open_zip(&req.path) else {
        p.head.push(note("not a readable spreadsheet", t));
        return;
    };
    let Some(xml) = zip_read(&mut z, "content.xml", 64 << 20) else { return };
    let mut r = reader(&xml);
    let mut sheets: Vec<String> = Vec::new();
    let mut rows: Vec<Vec<String>> = Vec::new();
    let (mut row, mut cell): (Vec<String>, String) = (Vec::new(), String::new());
    let mut repeat = 1usize;
    let mut in_p = 0usize;
    let mut first_sheet_done = false;
    loop {
        let ev = match r.read_event() {
            Ok(Event::Eof) | Err(_) => break,
            Ok(ev) => ev,
        };
        match &ev {
            Event::Start(e) | Event::Empty(e) => {
                let empty = matches!(ev, Event::Empty(_));
                match local(e.name().0) {
                    "table" if !empty => sheets.push(attr(e, "name").unwrap_or_else(|| format!("sheet {}", sheets.len() + 1))),
                    "table-cell" | "covered-table-cell" => {
                        repeat = attr(e, "number-columns-repeated").and_then(|n| n.parse().ok()).unwrap_or(1);
                        if empty && !first_sheet_done {
                            for _ in 0..repeat.min(12) {
                                row.push(String::new());
                            }
                        }
                    }
                    "p" if !empty => in_p += 1,
                    _ => {}
                }
            }
            Event::End(e) => match local(e.name().0) {
                "p" => {
                    in_p = in_p.saturating_sub(1);
                    cell.push(' ');
                }
                "table-cell" | "covered-table-cell" => {
                    if !first_sheet_done {
                        let c = std::mem::take(&mut cell).trim().to_string();
                        for _ in 0..repeat.min(12) {
                            row.push(c.clone());
                        }
                    }
                    cell.clear();
                }
                "table-row" => {
                    if !first_sheet_done && rows.len() < 60 {
                        let last = row.iter().rposition(|c| !c.is_empty()).map(|i| i + 1).unwrap_or(0);
                        row.truncate(last);
                        if !row.is_empty() || !rows.is_empty() {
                            rows.push(std::mem::take(&mut row));
                        }
                    }
                    row.clear();
                }
                "table" => first_sheet_done = true,
                _ => {}
            },
            other => {
                if in_p > 0 && let Some(s) = text_of(other) {
                    cell.push_str(&s);
                }
            }
        }
    }
    while rows.last().is_some_and(|r| r.is_empty()) {
        rows.pop();
    }
    p.head.push(kv("sheets", sheets.join(", "), t));
    p.head.push(Line::raw(""));
    p.body = table(rows, t, 12);
}

fn column_index(cell_ref: &str) -> usize {
    let mut n = 0usize;
    for c in cell_ref.chars().take_while(|c| c.is_ascii_alphabetic()) {
        n = n * 26 + (c.to_ascii_uppercase() as usize - 'A' as usize + 1);
    }
    n.saturating_sub(1)
}

pub fn xlsx(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(mut z) = open_zip(&req.path) else {
        p.head.push(note("not a readable spreadsheet", t));
        return;
    };
    core_props(&mut z, p, t);
    let mut sheets = Vec::new();
    if let Some(wb) = zip_read(&mut z, "xl/workbook.xml", 4 << 20) {
        let mut r = reader(&wb);
        loop {
            match r.read_event() {
                Ok(Event::Start(e)) | Ok(Event::Empty(e)) if local(e.name().0) == "sheet" => {
                    sheets.push(attr(&e, "name").unwrap_or_default())
                }
                Ok(Event::Eof) | Err(_) => break,
                _ => {}
            }
        }
    }
    let mut shared: Vec<String> = Vec::new();
    if let Some(ss) = zip_read(&mut z, "xl/sharedStrings.xml", 64 << 20) {
        let mut r = reader(&ss);
        let (mut cur, mut in_t) = (String::new(), false);
        loop {
            let ev = match r.read_event() {
                Ok(Event::Eof) | Err(_) => break,
                Ok(ev) => ev,
            };
            match &ev {
                Event::Start(e) if local(e.name().0) == "t" => in_t = true,
                Event::End(e) if local(e.name().0) == "t" => in_t = false,
                Event::End(e) if local(e.name().0) == "si" => shared.push(std::mem::take(&mut cur)),
                other => {
                    if in_t && let Some(s) = text_of(other) {
                        cur.push_str(&s);
                    }
                }
            }
        }
    }
    let first = (1..=64)
        .map(|i| format!("xl/worksheets/sheet{i}.xml"))
        .find(|n| z.by_name(n).is_ok());
    let mut rows: Vec<Vec<String>> = Vec::new();
    if let Some(name) = first
        && let Some(xml) = zip_read(&mut z, &name, 64 << 20)
    {
        let mut r = reader(&xml);
        let (mut row, mut kind, mut col, mut val) = (Vec::<String>::new(), String::new(), 0usize, String::new());
        let mut in_v = false;
        loop {
            let ev = match r.read_event() {
                Ok(Event::Eof) | Err(_) => break,
                Ok(ev) => ev,
            };
            match &ev {
                Event::Start(e) | Event::Empty(e) => match local(e.name().0) {
                    "c" => {
                        kind = attr(e, "t").unwrap_or_default();
                        col = attr(e, "r").map(|r| column_index(&r)).unwrap_or(row.len());
                        val.clear();
                    }
                    "v" | "t" if matches!(ev, Event::Start(_)) => in_v = true,
                    _ => {}
                },
                Event::End(e) => match local(e.name().0) {
                    "v" | "t" => in_v = false,
                    "c" => {
                        let shown = match kind.as_str() {
                            "s" => val.trim().parse::<usize>().ok().and_then(|i| shared.get(i).cloned()).unwrap_or_default(),
                            "b" => if val.trim() == "1" { "TRUE".into() } else { "FALSE".into() },
                            _ => val.clone(),
                        };
                        if col < 12 {
                            if row.len() <= col {
                                row.resize(col + 1, String::new());
                            }
                            row[col] = shown;
                        }
                    }
                    "row" => {
                        rows.push(std::mem::take(&mut row));
                        if rows.len() >= 60 {
                            break;
                        }
                    }
                    _ => {}
                },
                other => {
                    if in_v && let Some(s) = text_of(other) {
                        val.push_str(&s);
                    }
                }
            }
        }
    }
    p.head.push(kv("sheets", sheets.join(", "), t));
    p.head.push(Line::raw(""));
    p.body = table(rows, t, 12);
}

// ------------------------------------------------------------- powerpoint

pub fn pptx(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(mut z) = open_zip(&req.path) else {
        p.head.push(note("not a readable presentation", t));
        return;
    };
    core_props(&mut z, p, t);
    let mut slides: Vec<(usize, String)> = (0..z.len())
        .filter_map(|i| {
            let name = z.by_index(i).ok()?.name().to_string();
            let n = name.strip_prefix("ppt/slides/slide")?.strip_suffix(".xml")?.parse().ok()?;
            Some((n, name))
        })
        .collect();
    slides.sort();
    p.head.push(kv("slides", slides.len().to_string(), t));
    p.head.push(Line::raw(""));
    let mut paras = Vec::new();
    for (n, name) in slides {
        let Some(xml) = zip_read(&mut z, &name, 16 << 20) else { continue };
        paras.push((ParaKind::Rule, format!("── slide {n} ──")));
        let mut r = reader(&xml);
        let (mut cur, mut in_t) = (String::new(), false);
        loop {
            let ev = match r.read_event() {
                Ok(Event::Eof) | Err(_) => break,
                Ok(ev) => ev,
            };
            match &ev {
                Event::Start(e) if local(e.name().0) == "t" => in_t = true,
                Event::End(e) if local(e.name().0) == "t" => in_t = false,
                Event::Empty(e) if local(e.name().0) == "br" => cur.push('\n'),
                Event::End(e) if local(e.name().0) == "p" => {
                    if !cur.trim().is_empty() {
                        paras.push((ParaKind::Para, std::mem::take(&mut cur)));
                    }
                    cur.clear();
                }
                other => {
                    if in_t && let Some(s) = text_of(other) {
                        cur.push_str(&s);
                    }
                }
            }
        }
        paras.push((ParaKind::Para, String::new()));
        if total(&paras) > MAX_TEXT {
            break;
        }
    }
    p.wrap = true;
    p.body = lines(paras, t);
}

// ------------------------------------------------------------- epub

/// XHTML as paragraphs: block elements break lines, headings stand out,
/// scripts and styles are skipped.
fn html_paras(xml: &str, paras: &mut Vec<(ParaKind, String)>) {
    let mut r = reader(xml);
    let mut cur = String::new();
    let mut heading = false;
    let mut skip = 0usize;
    let mut in_body = !xml.contains("<body");
    loop {
        let ev = match r.read_event() {
            Ok(Event::Eof) | Err(_) => break,
            Ok(ev) => ev,
        };
        match &ev {
            Event::Start(e) | Event::Empty(e) => {
                let name = local(e.name().0).to_lowercase();
                match name.as_str() {
                    "body" => in_body = true,
                    "script" | "style" | "head" if matches!(ev, Event::Start(_)) => skip += 1,
                    "br" => cur.push('\n'),
                    "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => heading = true,
                    "li" => cur.push_str("  • "),
                    _ => {}
                }
            }
            Event::End(e) => {
                let name = local(e.name().0).to_lowercase();
                match name.as_str() {
                    "script" | "style" | "head" => skip = skip.saturating_sub(1),
                    "p" | "div" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "li" | "tr" | "blockquote" | "section" | "pre" => {
                        let text = std::mem::take(&mut cur);
                        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
                        if !text.is_empty() {
                            paras.push((if heading { ParaKind::Heading } else { ParaKind::Para }, text));
                            paras.push((ParaKind::Para, String::new()));
                        }
                        heading = false;
                    }
                    _ => {}
                }
            }
            other => {
                if in_body && skip == 0 && let Some(s) = text_of(other) {
                    cur.push_str(&s);
                }
            }
        }
    }
    let rest = cur.split_whitespace().collect::<Vec<_>>().join(" ");
    if !rest.is_empty() {
        paras.push((ParaKind::Para, rest));
    }
}

pub fn epub(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(mut z) = open_zip(&req.path) else {
        p.head.push(note("not a readable EPUB", t));
        return;
    };
    let opf_path = zip_read(&mut z, "META-INF/container.xml", 1 << 20).and_then(|c| {
        let mut r = reader(&c);
        loop {
            match r.read_event() {
                Ok(Event::Start(e)) | Ok(Event::Empty(e)) if local(e.name().0) == "rootfile" => {
                    return attr(&e, "full-path");
                }
                Ok(Event::Eof) | Err(_) => return None,
                _ => {}
            }
        }
    });
    let Some(opf_path) = opf_path else {
        p.head.push(note("no table of contents (container.xml)", t));
        return;
    };
    let Some(opf) = zip_read(&mut z, &opf_path, 8 << 20) else { return };
    for (label, tag) in [("title", "title"), ("author", "creator"), ("language", "language"), ("published", "date")] {
        if let Some(v) = xml_value(&opf, tag) {
            p.head.push(kv(label, v, t));
        }
    }
    let base = opf_path.rsplit_once('/').map(|(d, _)| format!("{d}/")).unwrap_or_default();
    let mut items: HashMap<String, String> = HashMap::new();
    let mut spine: Vec<String> = Vec::new();
    let mut r = reader(&opf);
    loop {
        match r.read_event() {
            Ok(Event::Start(e)) | Ok(Event::Empty(e)) => match local(e.name().0) {
                "item" => {
                    if let (Some(id), Some(href)) = (attr(&e, "id"), attr(&e, "href")) {
                        items.insert(id, href);
                    }
                }
                "itemref" => {
                    if let Some(id) = attr(&e, "idref") {
                        spine.push(id);
                    }
                }
                _ => {}
            },
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    p.head.push(kv("chapters", spine.len().to_string(), t));
    p.head.push(Line::raw(""));
    let mut paras = Vec::new();
    for id in spine {
        let Some(href) = items.get(&id) else { continue };
        let href = href.split('#').next().unwrap_or(href);
        let full = format!("{base}{}", percent_decode(href));
        if let Some(x) = zip_read(&mut z, &full, 8 << 20) {
            html_paras(&x, &mut paras);
        }
        if total(&paras) > MAX_TEXT / 2 {
            break;
        }
    }
    p.wrap = true;
    p.body = lines(paras, t);
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    let hexval = |c: u8| (c as char).to_digit(16).map(|d| d as u8);
    while i < b.len() {
        if b[i] == b'%'
            && i + 2 < b.len()
            && let (Some(h), Some(l)) = (hexval(b[i + 1]), hexval(b[i + 2]))
        {
            out.push(h * 16 + l);
            i += 3;
            continue;
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

// ------------------------------------------------------------- pdf

pub fn pdf(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    if have("pdfinfo") {
        let mut cmd = Command::new("pdfinfo");
        cmd.arg("--").arg(&req.path);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(5), 256 * 1024) {
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                let Some((k, v)) = line.split_once(':') else { continue };
                let v = v.trim();
                if v.is_empty() {
                    continue;
                }
                let label = match k.trim() {
                    "Title" => "title",
                    "Author" => "author",
                    "Pages" => "pages",
                    "Page size" => "page size",
                    "Creator" => "made with",
                    "CreationDate" => "created",
                    "Encrypted" if v != "no" => "encrypted",
                    _ => continue,
                };
                p.head.push(kv(label, v.to_string(), t));
            }
        }
    }
    p.head.push(Line::raw(""));
    let mut text = String::new();
    if have("pdftotext") {
        let mut cmd = Command::new("pdftotext");
        cmd.args(["-l", "12", "-enc", "UTF-8", "-nopgbrk", "--"]).arg(&req.path).arg("-");
        if let Ok(out) = run(&mut cmd, Duration::from_secs(8), 2 * 1024 * 1024) {
            text = String::from_utf8_lossy(&out.stdout).into_owned();
        }
    } else {
        p.body.push(note("pdftotext is not installed", t));
        return;
    }
    if text.trim().is_empty() {
        // A scan: no text layer, so show the first page.
        p.head.push(note("no text layer (a scan?): the first page", t));
        let fit = Fit { rows: rows_left(&req.fit, p.head.len(), 0), ..req.fit };
        if have("pdftoppm") {
            let px = fit.cols as u32 * fit.cell_w as u32;
            let mut cmd = Command::new("pdftoppm");
            cmd.args(["-png", "-f", "1", "-l", "1", "-singlefile", "-scale-to"])
                .arg(px.to_string())
                .arg("--")
                .arg(&req.path)
                .arg("-");
            if let Ok(out) = run(&mut cmd, Duration::from_secs(10), 64 * 1024 * 1024)
                && let Some(img) = super::image::decode_png(&out.stdout)
            {
                p.picture = Some(Picture::new(&img, fit));
            }
        }
        return;
    }
    // Paragraphs come as lines broken at the page width: join them back so
    // the pane can wrap them to its own width.
    let mut joined = String::new();
    for l in text.lines() {
        let l = l.trim_end();
        if l.is_empty() {
            joined.push_str("\n\n");
        } else {
            if !joined.is_empty() && !joined.ends_with('\n') {
                joined.push(' ');
            }
            joined.push_str(l.trim_start());
        }
    }
    let mut collapsed = String::new();
    for part in joined.split("\n\n").filter(|s| !s.trim().is_empty()) {
        collapsed.push_str(part.trim());
        collapsed.push_str("\n\n");
    }
    p.wrap = true;
    p.body = plain_lines(collapsed.trim_end(), 2000, Style::new().fg(t.fg));
}

pub fn legacy(req: &Request, p: &mut Preview, tool: &str, args: &[&str]) {
    let t = &req.theme;
    p.head.push(Line::raw(""));
    if !have(tool) {
        p.body.push(note(format!("{tool} is not installed"), t));
        return;
    }
    let mut cmd = Command::new(tool);
    cmd.args(args).arg(&req.path);
    match run(&mut cmd, Duration::from_secs(8), 1024 * 1024) {
        Ok(out) if !out.stdout.is_empty() => {
            p.wrap = true;
            p.body = plain_lines(&String::from_utf8_lossy(&out.stdout), 2000, Style::new().fg(t.fg));
        }
        _ => p.body.push(note(format!("{tool} could not read this file"), t)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn columns() {
        assert_eq!(column_index("A1"), 0);
        assert_eq!(column_index("C7"), 2);
        assert_eq!(column_index("AA10"), 26);
    }

    #[test]
    fn html_text() {
        let mut paras = Vec::new();
        html_paras(
            "<html><head><style>p{}</style></head><body><h1>Title &amp; more</h1><p>One&#x21; two&nbsp;three</p><script>x()</script></body></html>",
            &mut paras,
        );
        let texts: Vec<&str> = paras.iter().map(|(_, s)| s.as_str()).filter(|s| !s.is_empty()).collect();
        assert_eq!(texts, vec!["Title & more", "One! two three"]);
        assert!(paras[0].0 == ParaKind::Heading);
    }

    #[test]
    fn decoding() {
        assert_eq!(percent_decode("Text/ch%201.xhtml"), "Text/ch 1.xhtml");
        assert_eq!(percent_decode("a%2"), "a%2");
    }
}
