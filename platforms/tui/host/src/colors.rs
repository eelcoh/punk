//! The colours a terminal can show (ADR 0027): an `Element` colour is RGB, drawn as it is on a
//! truecolor terminal, else as the nearest of the 256-colour palette, else of the 16 ANSI
//! colours, or reset when `NO_COLOR` is set and non-empty. The wiring finds out which
//! (`Colors::detect_env`, from `NO_COLOR`, `COLORTERM` and `TERM`); the host itself reads no
//! environment.

use ambit_tui::style::Color;
use ambit_tui::{Buffer, Rect};

/// How many colours the terminal shows.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Colors {
    /// Any RGB colour (`COLORTERM=truecolor` or `24bit`). The default: the sim draws these.
    #[default]
    TrueColor,
    /// The xterm palette of 256 (`TERM=...-256color`).
    Ansi256,
    /// The 16 ANSI colours: any other terminal.
    Ansi16,
    /// No colours (`NO_COLOR` set and non-empty): foreground and background colours are reset,
    /// while modifiers (bold, italic, underline, dim, reversed focus) stay.
    NoColor,
}

impl Colors {
    /// The colours of a terminal with these `COLORTERM` and `TERM`.
    pub fn detect(colorterm: Option<&str>, term: Option<&str>) -> Self {
        if matches!(colorterm, Some("truecolor" | "24bit")) {
            Colors::TrueColor
        } else if term.is_some_and(|t| t.contains("256color")) {
            Colors::Ansi256
        } else {
            Colors::Ansi16
        }
    }

    /// The colours of a terminal with these `NO_COLOR`, `COLORTERM` and `TERM`.
    /// Per no-color.org, any non-empty `NO_COLOR` turns colour off.
    pub fn detect_env(no_color: Option<&str>, colorterm: Option<&str>, term: Option<&str>) -> Self {
        if no_color.is_some_and(|v| !v.is_empty()) {
            Colors::NoColor
        } else {
            Self::detect(colorterm, term)
        }
    }

    /// The colour as this terminal shows it.
    pub fn map(self, color: Color) -> Color {
        match (self, color) {
            (Colors::NoColor, _) => Color::Reset,
            (Colors::Ansi256, Color::Rgb(r, g, b)) => Color::Indexed(nearest_256(r, g, b)),
            (Colors::Ansi16, Color::Rgb(r, g, b)) => nearest_16(r, g, b),
            _ => color,
        }
    }

    /// Maps (or resets, for [`Colors::NoColor`]) the foreground and background colours of the
    /// cells in `area`, keeping modifiers intact.
    pub fn apply(self, area: Rect, buf: &mut Buffer) {
        if self == Colors::TrueColor {
            return;
        }
        let area = area.intersection(buf.area);
        for y in area.y..area.y + area.height {
            for x in area.x..area.x + area.width {
                let cell = &mut buf[(x, y)];
                cell.fg = self.map(cell.fg);
                cell.bg = self.map(cell.bg);
            }
        }
    }
}

fn distance(a: (u8, u8, u8), b: (u8, u8, u8)) -> u32 {
    let d = |x: u8, y: u8| (i32::from(x) - i32::from(y)).unsigned_abs();
    d(a.0, b.0).pow(2) + d(a.1, b.1).pow(2) + d(a.2, b.2).pow(2)
}

/// The levels of the 6×6×6 colour cube (16 to 231) of the xterm palette.
const CUBE: [u8; 6] = [0, 95, 135, 175, 215, 255];

/// The index of the cube level nearest to `v`.
fn cube_level(v: u8) -> usize {
    (0..CUBE.len())
        .min_by_key(|&i| (i32::from(CUBE[i]) - i32::from(v)).unsigned_abs())
        .unwrap_or(0)
}

/// The nearest colour of the cube (16 to 231) or of the grey ramp (232 to 255).
fn nearest_256(r: u8, g: u8, b: u8) -> u8 {
    let (ri, gi, bi) = (cube_level(r), cube_level(g), cube_level(b));
    let cube = (CUBE[ri], CUBE[gi], CUBE[bi]);
    let cube_index = 16 + 36 * ri as u8 + 6 * gi as u8 + bi as u8;
    // The grey ramp: 8, 18, ..., 238.
    let average = (u32::from(r) + u32::from(g) + u32::from(b)) / 3;
    let step = (average.saturating_sub(3) / 10).min(23) as u8;
    let level = 8 + 10 * step;
    let grey_index = 232 + step;
    if distance((level, level, level), (r, g, b)) < distance(cube, (r, g, b)) {
        grey_index
    } else {
        cube_index
    }
}

/// The 16 ANSI colours, as xterm draws them by default.
const ANSI: [(Color, (u8, u8, u8)); 16] = [
    (Color::Black, (0, 0, 0)),
    (Color::Red, (205, 0, 0)),
    (Color::Green, (0, 205, 0)),
    (Color::Yellow, (205, 205, 0)),
    (Color::Blue, (0, 0, 238)),
    (Color::Magenta, (205, 0, 205)),
    (Color::Cyan, (0, 205, 205)),
    (Color::Gray, (229, 229, 229)),
    (Color::DarkGray, (127, 127, 127)),
    (Color::LightRed, (255, 0, 0)),
    (Color::LightGreen, (0, 255, 0)),
    (Color::LightYellow, (255, 255, 0)),
    (Color::LightBlue, (92, 92, 255)),
    (Color::LightMagenta, (255, 0, 255)),
    (Color::LightCyan, (0, 255, 255)),
    (Color::White, (255, 255, 255)),
];

fn nearest_16(r: u8, g: u8, b: u8) -> Color {
    ANSI.iter()
        .min_by_key(|(_, rgb)| distance(*rgb, (r, g, b)))
        .map_or(Color::Reset, |(c, _)| *c)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ambit_tui::style::Modifier;

    #[test]
    fn detects_the_terminal() {
        assert_eq!(
            Colors::detect(Some("truecolor"), Some("xterm")),
            Colors::TrueColor
        );
        assert_eq!(Colors::detect(Some("24bit"), None), Colors::TrueColor);
        assert_eq!(
            Colors::detect(None, Some("xterm-256color")),
            Colors::Ansi256
        );
        assert_eq!(
            Colors::detect(Some(""), Some("tmux-256color")),
            Colors::Ansi256
        );
        assert_eq!(Colors::detect(None, Some("xterm")), Colors::Ansi16);
        assert_eq!(Colors::detect(None, None), Colors::Ansi16);
    }

    #[test]
    fn detect_env_honours_no_color() {
        assert_eq!(
            Colors::detect_env(Some("1"), Some("truecolor"), Some("xterm-256color")),
            Colors::NoColor
        );
        assert_eq!(
            Colors::detect_env(Some("0"), Some("truecolor"), Some("xterm-256color")),
            Colors::NoColor
        );
        assert_eq!(
            Colors::detect_env(Some("anything"), None, None),
            Colors::NoColor
        );
        assert_eq!(
            Colors::detect_env(Some(""), Some("truecolor"), Some("xterm")),
            Colors::TrueColor
        );
        assert_eq!(
            Colors::detect_env(None, Some("truecolor"), Some("xterm")),
            Colors::TrueColor
        );
        assert_eq!(
            Colors::detect_env(Some(""), None, Some("xterm-256color")),
            Colors::Ansi256
        );
        assert_eq!(
            Colors::detect_env(None, None, Some("xterm")),
            Colors::Ansi16
        );
    }

    #[test]
    fn the_256_palette_has_the_cube_and_the_greys() {
        // Colours of the palette map to themselves.
        assert_eq!(nearest_256(0, 0, 0), 16);
        assert_eq!(nearest_256(255, 255, 255), 231);
        assert_eq!(nearest_256(0, 95, 135), 24);
        assert_eq!(nearest_256(255, 0, 0), 196);
        assert_eq!(nearest_256(8, 8, 8), 232);
        assert_eq!(nearest_256(128, 128, 128), 244);
        assert_eq!(nearest_256(238, 238, 238), 255);
        // Near colours go to the nearest.
        assert_eq!(nearest_256(0, 100, 130), 24);
        assert_eq!(nearest_256(127, 127, 127), 244);
    }

    #[test]
    fn the_16_colours_take_the_nearest() {
        assert_eq!(nearest_16(0, 205, 0), Color::Green);
        assert_eq!(nearest_16(10, 190, 20), Color::Green);
        assert_eq!(nearest_16(127, 127, 127), Color::DarkGray);
        assert_eq!(nearest_16(250, 250, 250), Color::White);
        assert_eq!(nearest_16(0, 95, 135), Color::Cyan);
        assert_eq!(nearest_16(0, 0, 200), Color::Blue);
    }

    #[test]
    fn only_rgb_colours_change() {
        assert_eq!(Colors::Ansi16.map(Color::Reset), Color::Reset);
        assert_eq!(Colors::Ansi256.map(Color::Red), Color::Red);
        assert_eq!(
            Colors::TrueColor.map(Color::Rgb(1, 2, 3)),
            Color::Rgb(1, 2, 3)
        );
        assert_eq!(
            Colors::Ansi256.map(Color::Rgb(255, 0, 0)),
            Color::Indexed(196)
        );
    }

    #[test]
    fn no_color_resets_all_colours_and_keeps_modifiers() {
        assert_eq!(Colors::NoColor.map(Color::Rgb(1, 2, 3)), Color::Reset);
        assert_eq!(Colors::NoColor.map(Color::Indexed(196)), Color::Reset);
        assert_eq!(Colors::NoColor.map(Color::Red), Color::Reset);
        assert_eq!(Colors::NoColor.map(Color::Reset), Color::Reset);

        let mut buf = Buffer::empty(Rect::new(0, 0, 2, 1));
        let mods = Modifier::BOLD | Modifier::UNDERLINED | Modifier::REVERSED | Modifier::DIM;
        buf[(0, 0)].fg = Color::Rgb(255, 0, 0);
        buf[(0, 0)].bg = Color::Indexed(24);
        buf[(0, 0)].modifier = mods;
        buf[(1, 0)].fg = Color::Green;
        buf[(1, 0)].bg = Color::Blue;

        Colors::NoColor.apply(Rect::new(0, 0, 1, 1), &mut buf);

        assert_eq!(buf[(0, 0)].fg, Color::Reset);
        assert_eq!(buf[(0, 0)].bg, Color::Reset);
        assert_eq!(buf[(0, 0)].modifier, mods);
        assert_eq!(buf[(1, 0)].fg, Color::Green);
        assert_eq!(buf[(1, 0)].bg, Color::Blue);
    }
}
