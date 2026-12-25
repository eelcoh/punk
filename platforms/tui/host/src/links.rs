//! Links in the terminal (ADR 0027, amendment "links and images", #364): the URL rule of
//! `urlTarget` in `src/punk/capabilities.zig` and `checkUrl` in the browser's shim, with the
//! same cases (`src/punk/url_cases.json`), and the program's callback that gets a link's URL.

/// Where links may go: `[capabilities.links]` of the app's `punk.toml`. The generated
/// `commands.rs` of an app has it as `LINKS`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Links {
    /// Normalized origins (`https://en.wikipedia.org`).
    pub allow: Vec<String>,
    /// `mailto = true`.
    pub mailto: bool,
}

impl Links {
    /// From the origins as `punk.toml` lists them (normalized by the compiler).
    pub fn new(allow: &[&str], mailto: bool) -> Self {
        Links {
            allow: allow.iter().map(|o| (*o).to_string()).collect(),
            mailto,
        }
    }

    /// The URL a link hands to the program: an `https://` (or loopback `http://`) URL whose
    /// origin is allowed, or a `mailto:` one when `mailto` is. A fragment route has no meaning
    /// in the terminal, and a path of the page's own site no site to be on, so neither is
    /// handed over (a program could open it as a local file).
    pub fn check(&self, raw: &str) -> Option<String> {
        match target(raw, Use::Link)? {
            Target::Origin(origin) if self.allow.contains(&origin) => Some(raw.to_string()),
            Target::Mailto if self.mailto => Some(raw.to_string()),
            _ => None,
        }
    }
}

/// The longest URL of a link or an image, in bytes.
pub const MAX_URL: usize = 2048;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Use {
    Link,
    /// The terminal draws an image's description, so only the shared cases use this.
    #[cfg_attr(not(test), expect(dead_code))]
    Image,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Target {
    Fragment,
    Path,
    Asset,
    Origin(String),
    Mailto,
}

/// The form of a URL, before `punk.toml` has a say (see `urlTarget` in capabilities.zig).
pub(crate) fn target(raw: &str, use_: Use) -> Option<Target> {
    let bytes = raw.as_bytes();
    if raw.is_empty() || bytes.len() > MAX_URL {
        return None;
    }
    if bytes
        .iter()
        .any(|&c| c <= 0x20 || c == 0x7f || b"\\<>\"'`".contains(&c))
    {
        return None;
    }
    if raw.starts_with('#') {
        return (use_ == Use::Link).then_some(Target::Fragment);
    }
    if starts_with_ignore_case(raw, "mailto:") {
        return (use_ == Use::Link && raw.len() > "mailto:".len()).then_some(Target::Mailto);
    }
    if starts_with_ignore_case(raw, "https://") || starts_with_ignore_case(raw, "http://") {
        let after = raw.find("://")? + 3;
        let end = raw[after..]
            .find(['/', '?', '#'])
            .map_or(raw.len(), |i| after + i);
        let origin = normalize_origin(&raw[..end])?;
        return path_is_plain(&raw[end..]).then_some(Target::Origin(origin));
    }
    let first = raw.find(['/', '?', '#']).unwrap_or(raw.len());
    if raw[..first].contains(':') || raw.starts_with("//") || !path_is_plain(raw) {
        return None;
    }
    if use_ == Use::Link {
        return Some(Target::Path);
    }
    let file = raw.strip_prefix("assets/")?;
    let fine = !file.is_empty()
        && file.split('/').all(|part| {
            !part.is_empty()
                && !part.starts_with('.')
                && part
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
        });
    fine.then_some(Target::Asset)
}

fn starts_with_ignore_case(s: &str, prefix: &str) -> bool {
    s.len() >= prefix.len() && s.as_bytes()[..prefix.len()].eq_ignore_ascii_case(prefix.as_bytes())
}

/// The path (up to `?` or `#`) has no `.` or `..` segment and no encoded dot, slash or backslash.
fn path_is_plain(rest: &str) -> bool {
    let path = &rest[..rest.find(['?', '#']).unwrap_or(rest.len())];
    let bytes = path.as_bytes();
    for (at, _) in path.match_indices('%') {
        let Some(code) = bytes.get(at + 1..at + 3) else {
            return false;
        };
        if [b"2e", b"2f", b"5c"]
            .iter()
            .any(|bad| code.eq_ignore_ascii_case(*bad))
        {
            return false;
        }
    }
    !path.split('/').any(|part| part == "." || part == "..")
}

/// `scheme://host[:port]` in lower case without a default port, or None (as `normalizeOrigin`
/// in capabilities.zig).
pub(crate) fn normalize_origin(raw: &str) -> Option<String> {
    if raw.bytes().any(|c| c <= 0x20 || c >= 0x7f) {
        return None;
    }
    let sep = raw.find("://")?;
    let scheme = raw[..sep].to_ascii_lowercase();
    let default_port = match scheme.as_str() {
        "https" => 443,
        "http" => 80,
        _ => return None,
    };
    let authority = &raw[sep + 3..];
    if authority.is_empty() || authority.contains(['/', '?', '#', '@', '*', '\\']) {
        return None;
    }
    let (host, port) = if authority.starts_with('[') {
        let close = authority.find(']')?;
        let inner = &authority[1..close];
        if close <= 1
            || !inner
                .bytes()
                .all(|c| c.is_ascii_hexdigit() || c == b':' || c == b'.')
        {
            return None;
        }
        let rest = &authority[close + 1..];
        let port = if rest.is_empty() {
            None
        } else {
            Some(parse_port(rest.strip_prefix(':')?)?)
        };
        (&authority[..=close], port)
    } else {
        let (host, port) = match authority.find(':') {
            Some(colon) => (
                &authority[..colon],
                Some(parse_port(&authority[colon + 1..])?),
            ),
            None => (authority, None),
        };
        let fine = !host.is_empty()
            && !host.starts_with(['.', '-'])
            && !host.ends_with(['.', '-'])
            && !host.contains("..")
            && host
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'.');
        if !fine {
            return None;
        }
        (host, port)
    };
    let host = host.to_ascii_lowercase();
    Some(match port {
        Some(p) if p != default_port => format!("{scheme}://{host}:{p}"),
        _ => format!("{scheme}://{host}"),
    })
}

fn parse_port(s: &str) -> Option<u16> {
    if s.is_empty() || s.len() > 5 || s.starts_with('0') || !s.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    s.parse::<u16>().ok().filter(|&p| p != 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `src/punk/url_cases.json` (its copy here): its policy, and its cases (use, url, ok).
    struct Table {
        links: Vec<String>,
        mailto: bool,
        images: Vec<String>,
        cases: Vec<(String, String, bool)>,
    }

    /// The cases of `src/punk/url_cases.json`, one per line.
    fn cases() -> Table {
        // A copy of src/punk/url_cases.json (test/ui/sync.sh checks it).
        let text = include_str!("url_cases.json");
        let list = |key: &str| -> Vec<String> {
            let line = text
                .lines()
                .find(|l| l.trim_start().starts_with(&format!("\"{key}\"")))
                .unwrap();
            let mut out = Vec::new();
            let mut rest = &line[line.find('[').unwrap()..];
            while let Some(start) = rest.find('"') {
                let (s, n) = string(&rest[start..]);
                out.push(s);
                rest = &rest[start + n..];
            }
            out
        };
        let mailto = text.contains("\"mailto\": true");
        let mut out = Vec::new();
        for line in text.lines().filter(|l| l.contains("\"use\":")) {
            let field = |key: &str| {
                let at = line.find(&format!("\"{key}\": ")).unwrap() + key.len() + 4;
                &line[at..]
            };
            let (use_, _) = string(field("use"));
            let (url, _) = string(field("url"));
            let ok = field("ok").starts_with("true");
            out.push((use_, url, ok));
        }
        Table {
            links: list("links"),
            mailto,
            images: list("images"),
            cases: out,
        }
    }

    /// A JSON string at the start of `s`, and how many bytes it took.
    fn string(s: &str) -> (String, usize) {
        let mut out = String::new();
        let mut chars = s.char_indices().skip(1);
        while let Some((i, c)) = chars.next() {
            match c {
                '"' => return (out, i + 1),
                '\\' => {
                    let (_, e) = chars.next().unwrap();
                    match e {
                        'n' => out.push('\n'),
                        't' => out.push('\t'),
                        'u' => {
                            let hex: String = (0..4).map(|_| chars.next().unwrap().1).collect();
                            out.push(
                                char::from_u32(u32::from_str_radix(&hex, 16).unwrap()).unwrap(),
                            );
                        }
                        other => out.push(other),
                    }
                }
                c => out.push(c),
            }
        }
        panic!("an unclosed string in url_cases.json");
    }

    #[test]
    fn the_url_rule_passes_the_shared_cases() {
        let Table {
            links,
            mailto,
            images,
            cases,
        } = cases();
        assert!(cases.len() > 60);
        let mut failed = Vec::new();
        for (use_, url, ok) in &cases {
            let u = if use_ == "link" {
                Use::Link
            } else {
                Use::Image
            };
            let got = match target(url, u) {
                Some(Target::Origin(o)) => {
                    (if u == Use::Link { &links } else { &images }).contains(&o)
                }
                Some(Target::Mailto) => mailto,
                Some(_) => true,
                None => false,
            };
            if got != *ok {
                failed.push(format!("{use_} {url:?}: want {ok}, got {got}"));
            }
        }
        assert!(failed.is_empty(), "{}", failed.join("\n"));
    }

    #[test]
    fn a_terminal_hands_over_allowed_absolute_urls_only() {
        let links = Links::new(&["https://en.wikipedia.org"], true);
        assert_eq!(
            links.check("https://EN.wikipedia.org/wiki/Punk").as_deref(),
            Some("https://EN.wikipedia.org/wiki/Punk")
        );
        assert_eq!(
            links.check("mailto:a@b.example").as_deref(),
            Some("mailto:a@b.example")
        );
        assert_eq!(links.check("#/teams/3"), None);
        assert_eq!(links.check("about.html"), None);
        assert_eq!(links.check("https://evil.example/"), None);
        assert_eq!(links.check("javascript:alert(1)"), None);
        assert_eq!(Links::new(&[], false).check("mailto:a@b.example"), None);
        assert_eq!(links.check(&"a".repeat(MAX_URL + 1)), None);
    }
}
