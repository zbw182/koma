//! Non-destructive Photo Mechanic / Adobe Lightroom-compatible .xmp sidecar reader & writer.
//! Never touches original RAW files.

use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct XmpMeta {
    pub tagged: bool,
    pub rating: Option<u8>,
    pub label: u8, // 0=none, 1=Red, 2=Yellow, 3=Green, 4=Blue
}

pub fn xmp_path(photo: &Path) -> PathBuf {
    photo.with_extension("xmp")
}

pub fn label_name(code: u8) -> &'static str {
    match code {
        1 => "Red",
        2 => "Yellow",
        3 => "Green",
        4 => "Blue",
        _ => "",
    }
}

pub fn label_code(name: &str) -> u8 {
    match name.trim().to_ascii_lowercase().as_str() {
        "red" => 1,
        "yellow" => 2,
        "green" => 3,
        "blue" => 4,
        _ => 0,
    }
}

pub fn read_xmp(photo: &Path) -> XmpMeta {
    let p = xmp_path(photo);
    let Ok(text) = std::fs::read_to_string(&p) else {
        return XmpMeta::default();
    };
    let mut meta = XmpMeta::default();

    if let Some(v) = extract_attr(&text, "xmp:Rating").or_else(|| extract_tag(&text, "xmp:Rating")) {
        if let Ok(n) = v.trim().parse::<i32>() {
            meta.rating = Some(n.clamp(0, 5) as u8);
        }
    }
    if let Some(v) = extract_attr(&text, "xmp:Label").or_else(|| extract_tag(&text, "xmp:Label")) {
        meta.label = label_code(&v);
    }
    if let Some(v) = extract_attr(&text, "photomechanic:Tagged")
        .or_else(|| extract_tag(&text, "photomechanic:Tagged"))
    {
        meta.tagged = v.trim().eq_ignore_ascii_case("true");
    }
    meta
}

pub fn write_xmp(photo: &Path, tagged: bool, rating: u8, label: u8) {
    let p = xmp_path(photo);
    let lbl = label_name(label);
    let tagged_str = if tagged { "True" } else { "False" };
    let label_attr = if lbl.is_empty() {
        String::new()
    } else {
        format!("\n   xmp:Label=\"{lbl}\"")
    };

    let content = format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Koma">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about=""
   xmlns:xmp="http://ns.adobe.com/xap/1.0/"
   xmlns:photomechanic="http://ns.camerabits.com/photomechanic/1.0/"
   xmp:Rating="{rating}"{label_attr}
   photomechanic:Tagged="{tagged_str}"/>
 </rdf:RDF>
</x:xmpmeta>
"#
    );
    let _ = std::fs::write(&p, content);
}

fn extract_attr(xml: &str, key: &str) -> Option<String> {
    let needle = format!("{key}=\"");
    let start = xml.find(&needle)? + needle.len();
    let end = xml[start..].find('"')?;
    Some(xml[start..start + end].to_string())
}

fn extract_tag(xml: &str, key: &str) -> Option<String> {
    let open = format!("<{key}>");
    let close = format!("</{key}>");
    let start = xml.find(&open)? + open.len();
    let end = xml[start..].find(&close)?;
    Some(xml[start..start + end].to_string())
}
