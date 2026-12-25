//! The zone the app runs in, for `Time.here` (#365): the offset from UTC and its changes, from a
//! TZif file (`/etc/localtime`, RFC 8536). The library only reads the bytes it is given; the
//! program that runs the app reads the file (`main.rs`), as it reads the terminal's colours.

/// Its changes run until the start of this year, as the browser's do.
const UNTIL_YEAR: i64 = 2100;

/// Minutes east of UTC before the first change, and the changes, oldest first: from `start`
/// (minutes since 1970) on, the offset is `offset`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Zone {
    pub offset: i64,
    pub eras: Vec<(i64, i64)>,
}

impl Zone {
    /// UTC: no offset, no changes.
    pub fn utc() -> Self {
        Self::default()
    }

    /// The zone of a TZif file, or `None` when the bytes aren't one. The changes after the
    /// file's last one come from its footer rule (`CET-1CEST,M3.5.0,M10.5.0/3`), up to 2100.
    pub fn from_tzif(bytes: &[u8]) -> Option<Self> {
        let first = Header::read(bytes)?;
        let (header, body, wide) = if first.version >= b'2' {
            let rest = bytes.get(first.len(4)?..)?;
            (Header::read(rest)?, &rest[44..], true)
        } else {
            (first, &bytes[44..], false)
        };
        let width = if wide { 8 } else { 4 };
        let times = body.get(..header.timecnt * width)?;
        let indices = body.get(header.timecnt * width..header.timecnt * (width + 1))?;
        let types_at = header.timecnt * (width + 1);
        let types = body.get(types_at..types_at + header.typecnt * 6)?;
        let offset_of = |i: usize| -> Option<i64> {
            let t = types.get(i * 6..i * 6 + 4)?;
            Some(i64::from(i32::from_be_bytes(t.try_into().ok()?)))
        };
        let mut eras = Vec::new();
        for (k, chunk) in times.chunks(width).enumerate() {
            let at = if wide {
                i64::from_be_bytes(chunk.try_into().ok()?)
            } else {
                i64::from(i32::from_be_bytes(chunk.try_into().ok()?))
            };
            let index = usize::from(*indices.get(k)?);
            eras.push((at.div_euclid(60), offset_of(index)? / 60));
        }
        // Before the first change: the first type that isn't summer time, as RFC 8536 says.
        let standard = (0..header.typecnt)
            .find(|&i| types.get(i * 6 + 4) == Some(&0))
            .unwrap_or(0);
        let mut zone = Zone {
            offset: offset_of(standard).unwrap_or(0) / 60,
            eras,
        };
        if wide {
            let footer_at = header.len(8)? - 44;
            if let Some(footer) = body.get(footer_at..)
                && let Some(text) = footer
                    .strip_prefix(b"\n")
                    .and_then(|f| f.split(|&b| b == b'\n').next())
                && let Ok(text) = std::str::from_utf8(text)
                && let Some(rule) = Rule::parse(text)
            {
                zone.extend(&rule);
            }
        }
        Some(zone)
    }

    /// The changes of `rule` from the year after the last listed change up to 2100.
    fn extend(&mut self, rule: &Rule) {
        let Some(dst) = &rule.dst else {
            // No summer time: the offset stays as the last change left it.
            if self.eras.is_empty() {
                self.offset = rule.std_offset;
            }
            return;
        };
        let last = self.eras.last().map_or(i64::MIN, |&(s, _)| s);
        let first_year = if last == i64::MIN {
            1970
        } else {
            year_of(last)
        };
        for year in first_year..UNTIL_YEAR {
            // On standard time, summer time starts; on summer time, it ends.
            let on = day_of(year, &dst.start) * 1440 + dst.start.minutes - rule.std_offset;
            let off = day_of(year, &dst.end) * 1440 + dst.end.minutes - dst.offset;
            let mut changes = [(on, dst.offset), (off, rule.std_offset)];
            changes.sort_unstable();
            for (at, offset) in changes {
                if at > last {
                    self.eras.push((at, offset));
                }
            }
        }
    }

    /// As `Time.here` reads it: the offset, then `start offset` pairs, newest first.
    pub fn to_text(&self) -> String {
        let mut out = self.offset.to_string();
        for (start, offset) in self.eras.iter().rev() {
            out.push_str(&format!(" {start} {offset}"));
        }
        out
    }
}

struct Header {
    version: u8,
    timecnt: usize,
    typecnt: usize,
    charcnt: usize,
    leapcnt: usize,
    isstdcnt: usize,
    isutcnt: usize,
}

impl Header {
    fn read(bytes: &[u8]) -> Option<Self> {
        if bytes.get(..4)? != b"TZif" {
            return None;
        }
        let count = |i: usize| -> Option<usize> {
            let b = bytes.get(20 + 4 * i..24 + 4 * i)?;
            usize::try_from(u32::from_be_bytes(b.try_into().ok()?)).ok()
        };
        let header = Header {
            version: *bytes.get(4)?,
            isutcnt: count(0)?,
            isstdcnt: count(1)?,
            leapcnt: count(2)?,
            timecnt: count(3)?,
            typecnt: count(4)?,
            charcnt: count(5)?,
        };
        // A zone has at most a few thousand changes; anything far bigger isn't a zone.
        if header.timecnt > 100_000 || header.typecnt > 256 || header.typecnt == 0 {
            return None;
        }
        Some(header)
    }

    /// The header and its data block, with times `width` bytes wide.
    /// `None` when the counts add up past the address space (on a 32-bit machine).
    fn len(&self, width: usize) -> Option<usize> {
        [
            Some(44),
            self.timecnt.checked_mul(width + 1),
            self.typecnt.checked_mul(6),
            Some(self.charcnt),
            self.leapcnt.checked_mul(width + 4),
            Some(self.isstdcnt),
            Some(self.isutcnt),
        ]
        .into_iter()
        .try_fold(0usize, |sum, n| sum.checked_add(n?))
    }
}

/// A POSIX TZ rule, as in a TZif footer: offsets in minutes east of UTC.
struct Rule {
    std_offset: i64,
    dst: Option<Dst>,
}

struct Dst {
    offset: i64,
    start: When,
    end: When,
}

/// `Mm.w.d/time`: day `d` (0 Sunday) of week `w` (5 the last) of month `m`, at `minutes` of
/// local time.
struct When {
    month: i64,
    week: i64,
    weekday: i64,
    minutes: i64,
}

impl Rule {
    fn parse(text: &str) -> Option<Self> {
        let mut rest = text;
        rest = skip_name(rest)?;
        let (std_west, after) = clock(rest)?;
        rest = after;
        if rest.is_empty() {
            return Some(Rule {
                std_offset: -std_west,
                dst: None,
            });
        }
        rest = skip_name(rest)?;
        let (dst_west, after) = if rest.starts_with(',') {
            (std_west - 60, rest)
        } else {
            clock(rest)?
        };
        let mut parts = after.strip_prefix(',')?.split(',');
        let start = When::parse(parts.next()?)?;
        let end = When::parse(parts.next()?)?;
        Some(Rule {
            std_offset: -std_west,
            dst: Some(Dst {
                offset: -dst_west,
                start,
                end,
            }),
        })
    }
}

impl When {
    fn parse(text: &str) -> Option<Self> {
        let (date, time) = match text.split_once('/') {
            Some((d, t)) => (d, Some(t)),
            None => (text, None),
        };
        let mut fields = date.strip_prefix('M')?.split('.');
        let month = fields.next()?.parse().ok()?;
        let week = fields.next()?.parse().ok()?;
        let weekday = fields.next()?.parse().ok()?;
        let minutes = match time {
            Some(t) => clock(t)?.0,
            None => 120,
        };
        ((1..=12).contains(&month) && (1..=5).contains(&week) && (0..=6).contains(&weekday))
            .then_some(When {
                month,
                week,
                weekday,
                minutes,
            })
    }
}

/// A zone's name: letters, or anything in `<...>`.
fn skip_name(text: &str) -> Option<&str> {
    if let Some(rest) = text.strip_prefix('<') {
        return Some(&rest[rest.find('>')? + 1..]);
    }
    let end = text
        .find(|c: char| !c.is_ascii_alphabetic())
        .unwrap_or(text.len());
    (end >= 3).then(|| &text[end..])
}

/// `[+-]hh[:mm[:ss]]` as minutes, and the text after it.
fn clock(text: &str) -> Option<(i64, &str)> {
    let (sign, digits) = match text.as_bytes().first()? {
        b'-' => (-1, &text[1..]),
        b'+' => (1, &text[1..]),
        _ => (1, text),
    };
    let end = digits
        .find(|c: char| !c.is_ascii_digit() && c != ':')
        .unwrap_or(digits.len());
    let mut parts = digits[..end].split(':');
    let hours: i64 = parts.next()?.parse().ok()?;
    let minutes: i64 = parts.next().map_or(Some(0), |m| m.parse().ok())?;
    let seconds: i64 = parts.next().map_or(Some(0), |s| s.parse().ok())?;
    // POSIX: hours up to 167 (a week, for the `/time` of a change), minutes and seconds to 59.
    // Anything else isn't a rule, so the zone falls back instead of overflowing.
    if !(0..=167).contains(&hours)
        || !(0..=59).contains(&minutes)
        || !(0..=59).contains(&seconds)
        || parts.next().is_some()
    {
        return None;
    }
    Some((sign * (hours * 60 + minutes), &digits[end..]))
}

/// Days since 1970 of the date `when` names in `year`.
fn day_of(year: i64, when: &When) -> i64 {
    let first = days_from_civil(year, when.month, 1);
    // 1970-01-01 was a Thursday (4).
    let first_weekday = (first + 4).rem_euclid(7);
    let mut day = first + (when.weekday - first_weekday).rem_euclid(7) + 7 * (when.week - 1);
    let next_month = if when.month == 12 {
        days_from_civil(year + 1, 1, 1)
    } else {
        days_from_civil(year, when.month + 1, 1)
    };
    while day >= next_month {
        day -= 7;
    }
    day
}

fn year_of(minutes: i64) -> i64 {
    let mut year = 1970 + minutes.div_euclid(525_960);
    while days_from_civil(year + 1, 1, 1) * 1440 <= minutes {
        year += 1;
    }
    while days_from_civil(year, 1, 1) * 1440 > minutes {
        year -= 1;
    }
    year
}

/// Days since 1970-01-01 of a date (Howard Hinnant's algorithm).
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

#[cfg(test)]
mod tests {
    use super::*;

    fn amsterdam() -> Zone {
        // CET/CEST with no listed changes: everything from the footer rule.
        let mut z = Zone {
            offset: 60,
            eras: Vec::new(),
        };
        z.extend(&Rule::parse("CET-1CEST,M3.5.0,M10.5.0/3").unwrap());
        z
    }

    fn offset(z: &Zone, minutes: i64) -> i64 {
        z.eras
            .iter()
            .rev()
            .find(|&&(start, _)| start <= minutes)
            .map_or(z.offset, |&(_, o)| o)
    }

    #[test]
    fn a_footer_rule_gives_the_summer_time_of_every_year() {
        let z = amsterdam();
        // 2026-03-29 01:00 UTC summer time starts; 2026-10-25 01:00 UTC it ends.
        let start = days_from_civil(2026, 3, 29) * 1440 + 60;
        let end = days_from_civil(2026, 10, 25) * 1440 + 60;
        assert_eq!(offset(&z, start - 1), 60);
        assert_eq!(offset(&z, start), 120);
        assert_eq!(offset(&z, end - 1), 120);
        assert_eq!(offset(&z, end), 60);
        assert_eq!(offset(&z, days_from_civil(2099, 7, 1) * 1440), 120);
        assert!(z.eras.len() == 2 * (2100 - 1970));
    }

    #[test]
    fn rules_south_and_west() {
        // Sydney: summer time in the southern summer, ending in April.
        let mut z = Zone::utc();
        z.extend(&Rule::parse("AEST-10AEDT,M10.1.0,M4.1.0/3").unwrap());
        assert_eq!(offset(&z, days_from_civil(2026, 1, 15) * 1440), 660);
        assert_eq!(offset(&z, days_from_civil(2026, 7, 15) * 1440), 600);
        // New York, west of UTC.
        let mut z = Zone::utc();
        z.extend(&Rule::parse("EST5EDT,M3.2.0,M11.1.0").unwrap());
        assert_eq!(offset(&z, days_from_civil(2026, 1, 15) * 1440), -300);
        assert_eq!(offset(&z, days_from_civil(2026, 7, 15) * 1440), -240);
        // A fixed zone, and an odd one.
        assert!(
            Rule::parse("<+0530>-5:30").is_some_and(|r| r.std_offset == 330 && r.dst.is_none())
        );
        assert!(Rule::parse("nonsense").is_none());
    }

    /// A small version 2 TZif file: three changes between CET and CEST, then the footer rule.
    fn sample() -> Vec<u8> {
        fn header(out: &mut Vec<u8>, version: u8, timecnt: u32, typecnt: u32, charcnt: u32) {
            out.extend_from_slice(b"TZif");
            out.push(version);
            out.extend_from_slice(&[0; 15]);
            for n in [0, 0, 0, timecnt, typecnt, charcnt] {
                out.extend_from_slice(&n.to_be_bytes());
            }
        }
        let mut out = Vec::new();
        // Version 1 block: one type, no changes.
        header(&mut out, b'2', 0, 1, 4);
        out.extend_from_slice(&3600i32.to_be_bytes());
        out.extend_from_slice(&[0, 0]);
        out.extend_from_slice(b"CET\0");
        // Version 2 block.
        header(&mut out, b'2', 3, 2, 9);
        for at in [1_774_746_000i64, 1_792_890_000, 1_806_195_600] {
            out.extend_from_slice(&at.to_be_bytes());
        }
        out.extend_from_slice(&[1, 0, 1]);
        out.extend_from_slice(&3600i32.to_be_bytes());
        out.extend_from_slice(&[0, 0]);
        out.extend_from_slice(&7200i32.to_be_bytes());
        out.extend_from_slice(&[1, 4]);
        out.extend_from_slice(b"CET\0CEST\0");
        out.extend_from_slice(b"\nCET-1CEST,M3.5.0,M10.5.0/3\n");
        out
    }

    #[test]
    fn odd_bytes_give_a_zone_or_none_and_never_panic() {
        let mut files = vec![sample()];
        if let Ok(bytes) = std::fs::read("/usr/share/zoneinfo/Europe/Amsterdam") {
            files.push(bytes);
        }
        let z = Zone::from_tzif(&files[0]).unwrap();
        // The last listed change starts summer 2027; the rule adds its end, then 2028 to 2099.
        assert_eq!(z.eras.len(), 3 + 1 + 2 * (2100 - 2028), "{z:?}");
        for bytes in &files {
            for end in 0..bytes.len() {
                let _ = Zone::from_tzif(&bytes[..end]);
            }
            // Deterministic byte flips: a linear congruential generator picks place and bits.
            let mut seed: u64 = 0x5eed;
            for _ in 0..500 {
                let mut flipped = bytes.clone();
                for _ in 0..3 {
                    seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
                    let at = (seed >> 33) as usize % flipped.len();
                    flipped[at] ^= (seed >> 25) as u8 | 1;
                }
                let _ = Zone::from_tzif(&flipped);
            }
        }
    }

    #[test]
    fn rule_clocks_out_of_range_are_not_rules() {
        assert!(Rule::parse("X99999999999999999").is_none());
        assert!(Rule::parse("XXX168").is_none());
        assert!(Rule::parse("XXX1:60").is_none());
        assert!(Rule::parse("CET-1CEST,M3.5.0/99999999999999999,M10.5.0/3").is_none());
        assert!(Rule::parse("XXX167").is_some_and(|r| r.std_offset == -167 * 60));
        assert!(Rule::parse("<-03>3<-02>,M3.5.0/-2,M10.5.0/-1").is_some());
    }

    #[test]
    fn a_tzif_file() {
        let Ok(bytes) = std::fs::read("/usr/share/zoneinfo/Europe/Amsterdam") else {
            return;
        };
        let z = Zone::from_tzif(&bytes).unwrap();
        assert_eq!(offset(&z, days_from_civil(2026, 1, 15) * 1440), 60);
        assert_eq!(offset(&z, days_from_civil(2026, 7, 15) * 1440), 120);
        assert_eq!(offset(&z, days_from_civil(2090, 7, 15) * 1440), 120);
        assert_eq!(offset(&z, days_from_civil(2090, 12, 15) * 1440), 60);
        assert!(z.eras.windows(2).all(|w| w[0].0 < w[1].0));
        assert!(Zone::from_tzif(b"not a zone").is_none());
        assert!(Zone::from_tzif(&bytes[..60]).is_none());
        let text = z.to_text();
        assert!(text.starts_with("19 "), "{}", &text[..40]);
    }
}
