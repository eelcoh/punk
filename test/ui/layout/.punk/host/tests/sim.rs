//! The layout fixture on ambit's sim: the relations of ADR 0027's layout rules between the boxes
//! of the fixture's elements, at a wide and at a narrow size. Relations, not pixel values: the
//! web renderer (#297) checks the same ones.

use std::time::UNIX_EPOCH;

use ambit_tui_sim::{Sim, SimClock};
use punk_tui::App;
use punk_ui_layout_fixture::init;

/// A box in cells.
#[derive(Debug, Clone, Copy)]
struct Box {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
}

impl Box {
    fn right(self) -> i32 {
        self.x + self.w
    }

    fn bottom(self) -> i32 {
        self.y + self.h
    }
}

struct Fixture(Sim<App>);

impl Fixture {
    fn at(width: u16, height: u16) -> Self {
        let clock = SimClock::at(UNIX_EPOCH);
        let sim = Sim::new(init(clock.clone()), clock, width, height);
        // Drawing lays the view out.
        let _ = sim.buffer();
        Fixture(sim)
    }

    fn get(&self, id: &str) -> Box {
        let (x, y, w, h) = self
            .0
            .app()
            .rect_of(id)
            .unwrap_or_else(|| panic!("no element with id {id}"));
        Box { x, y, w, h }
    }
}

const SIZES: [(u16, u16); 2] = [(80, 46), (30, 46)];

#[test]
fn fill_takes_what_px_and_spacing_leave() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (row, a, b) = (f.get("fill-row"), f.get("fill-a"), f.get("fill-b"));
        assert_eq!(row.w, i32::from(w), "a fill row is as wide as the screen");
        assert_eq!(a.x, row.x, "spacing is not before the first child");
        assert_eq!(a.w, 10, "80 px is 10 columns");
        assert_eq!(
            b.x,
            a.right() + 2,
            "spacing 16 is two columns between the children"
        );
        assert_eq!(
            b.right(),
            row.right(),
            "spacing is not after the last child"
        );
    }
}

#[test]
fn fill_portions_share_the_width() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (row, one, three) = (f.get("portion-row"), f.get("portion-1"), f.get("portion-3"));
        assert_eq!(one.w + three.w, row.w);
        assert!(
            (three.w - 3 * one.w).abs() <= 3,
            "1:3, give or take rounding: {one:?} {three:?}"
        );
        assert_eq!(three.x, one.right());
    }
}

#[test]
fn center_x_leaves_the_same_room_on_both_sides() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (outer, inner) = (f.get("center-box"), f.get("center"));
        let left = inner.x - outer.x;
        let right = outer.right() - inner.right();
        assert!((left - right).abs() <= 1, "left {left}, right {right}");
        assert_eq!(inner.w, 20);
    }
}

#[test]
fn align_right_meets_the_right_edge() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (outer, inner) = (f.get("right-box"), f.get("right"));
        assert_eq!(inner.right(), outer.right());
        assert_eq!(inner.w, 1, "a shrinking text is as wide as it is");
    }
}

#[test]
fn padding_is_inside_the_box() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (outer, inner) = (f.get("pad-box"), f.get("pad"));
        assert_eq!(inner.x, outer.x + 2, "16 px is two columns");
        assert_eq!(inner.y, outer.y + 1, "16 px is one row");
        assert_eq!(inner.right(), outer.right() - 2);
        assert_eq!(inner.bottom(), outer.bottom() - 1);
    }
}

#[test]
fn maximum_and_minimum_bound_a_length() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        assert_eq!(f.get("max").w, 10, "fill, at most 80 px");
        assert_eq!(f.get("min").w, 20, "shrink, at least 160 px");
    }
}

#[test]
fn a_fill_height_takes_the_rest_of_the_column() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (col, a, b) = (f.get("col"), f.get("col-a"), f.get("col-b"));
        assert_eq!(col.h, 6, "96 px is six rows");
        assert_eq!(a.h, 2);
        assert_eq!(b.y, a.bottom());
        assert_eq!(b.bottom(), col.bottom());
    }
}

#[test]
fn texts_shrink_and_paragraphs_wrap() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        assert_eq!(f.get("shrink").w, 5);
        let wrap = f.get("wrap");
        assert_eq!(wrap.w, 10);
        assert!(
            wrap.h >= 2,
            "18 characters don't fit on one line of 10: {wrap:?}"
        );
    }
}

#[test]
fn the_children_of_a_column_follow_each_other() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let order = [
            "fill-row",
            "portion-row",
            "center-box",
            "right-box",
            "pad-box",
            "max",
            "min",
            "col",
            "shrink",
            "wrap",
            "table-cols",
            "table-wide",
            "table-scroll",
            "table-overlay",
        ];
        for pair in order.windows(2) {
            assert_eq!(
                f.get(pair[1]).y,
                f.get(pair[0]).bottom(),
                "{} after {}",
                pair[1],
                pair[0]
            );
        }
    }
}

#[test]
fn table_shrink_px_and_fill_portions() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let tbl = f.get("table-cols");
        let (hs, hp, hf1, hf2) = (
            f.get("tc-hdr-s"),
            f.get("tc-hdr-p"),
            f.get("tc-hdr-f1"),
            f.get("tc-hdr-f2"),
        );
        let (s0, s1) = (f.get("tc-s-12345"), f.get("tc-s-6"));
        assert_eq!(tbl.w, i32::from(w));
        assert_eq!(hs.x, tbl.x);
        assert_eq!(hs.w, 5, "shrink column matches widest cell '12345'");
        assert_eq!(s0.x, hs.x);
        assert_eq!(s1.x, hs.x);
        assert_eq!(hp.x, hs.right() + 1, "spacingXY 8 0 is 1 cell gap");
        assert_eq!(hp.w, 10, "80 px is 10 columns");
        assert_eq!(hf1.x, hp.right() + 1);
        assert_eq!(hf2.x, hf1.right() + 1);
        assert_eq!(hf2.right(), tbl.right());
        assert!(
            (hf2.w - 2 * hf1.w).abs() <= 2,
            "fillPortion 1:2, give or take rounding: {hf1:?} {hf2:?}"
        );
    }
}

#[test]
fn table_truncates_wide_and_combining_text_inside_column() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (h0, h1) = (f.get("tw-hdr-0"), f.get("tw-hdr-1"));
        assert_eq!(h0.w, 6, "48 px is 6 columns");
        assert_eq!(h1.x, h0.right() + 1);
        let screen = f.0.screen();
        let lines: Vec<&str> = screen.lines().collect();
        let row1 = lines[(h0.y + 1) as usize];
        let row2 = lines[(h0.y + 2) as usize];
        assert!(row1.contains("日本…"), "wide CJK truncated: {row1:?}");
        assert!(row1.contains("OK"), "next column intact: {row1:?}");
        assert!(row2.contains('…'), "combining text truncated: {row2:?}");
        assert!(row2.contains("OK"), "next column intact: {row2:?}");
    }
}

#[test]
fn table_header_stays_pinned_under_scroll() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (tbl, hdr, r0, r5, below) = (
            f.get("table-scroll"),
            f.get("ts-hdr"),
            f.get("ts-r0"),
            f.get("ts-r5"),
            f.get("ts-below"),
        );
        assert_eq!(tbl.h, 4, "64 px is 4 rows");
        assert_eq!(hdr.y, tbl.y, "header stays pinned at top of table");
        assert!(
            r5.y >= hdr.bottom() && r5.bottom() <= tbl.bottom(),
            "inView row 5 is inside body below header: tbl={tbl:?} hdr={hdr:?} r5={r5:?}"
        );
        assert!(
            r0.y < hdr.y,
            "row 0 scrolled above the header: hdr={hdr:?} r0={r0:?}"
        );
        assert_eq!(
            below.y,
            r5.bottom(),
            "below follows scrolled parent bottom edge"
        );
        assert_eq!(below.x, r5.x, "below aligns with scrolled parent x");
        let screen = f.0.screen();
        let lines: Vec<&str> = screen.lines().collect();
        assert!(
            lines[hdr.y as usize].starts_with("Name"),
            "header line visible: {:?}",
            lines[hdr.y as usize]
        );
        assert!(
            lines[r5.y as usize].starts_with("row 5"),
            "row 5 visible: {:?}",
            lines[r5.y as usize]
        );
        assert!(
            lines[below.y as usize].contains("drop"),
            "below dropdown is clipped to screen, not table-scroll: {:?}",
            lines[below.y as usize]
        );
    }
}

#[test]
fn in_front_overlay_centers_over_wide_table_and_clears_edges() {
    for (w, h) in SIZES {
        let f = Fixture::at(w, h);
        let (tbl, dlg) = (f.get("table-overlay"), f.get("ov-dlg"));
        let left = dlg.x - tbl.x;
        let right = tbl.right() - dlg.right();
        let top = dlg.y - tbl.y;
        let bottom = tbl.bottom() - dlg.bottom();
        assert!((left - right).abs() <= 1, "left {left}, right {right}");
        assert!((top - bottom).abs() <= 1, "top {top}, bottom {bottom}");
        assert_eq!(dlg.w, 25, "maximum 200 px is 25 columns");

        let screen = f.0.screen();
        assert!(screen.contains("Confirm"), "dialog title visible");
        assert!(screen.contains("Delete item?"), "dialog body visible");

        // Interior of overlay must not contain underlying CJK characters, and every row of the
        // buffer must satisfy the wide-char cell invariant.
        let buf = f.0.buffer();
        for y in (dlg.y + 1)..(dlg.bottom() - 1) {
            for x in (dlg.x + 1)..(dlg.right() - 1) {
                let sym = buf[(x as u16, y as u16)].symbol();
                assert!(
                    !"日本語テキスト".contains(sym) || sym.is_empty() || sym == " ",
                    "underlying CJK bled into overlay interior at ({x}, {y}): {sym:?}"
                );
            }
        }
        let area = buf.area;
        for y in area.top()..area.bottom() {
            let mut x = area.left();
            while x < area.right() {
                let sym = buf[(x, y)].symbol();
                let is_wide = sym.chars().any(|c| {
                    matches!(
                        c,
                        '\u{2E80}'..='\u{A4CF}'
                            | '\u{AC00}'..='\u{D7A3}'
                            | '\u{F900}'..='\u{FAFF}'
                            | '\u{FF00}'..='\u{FF60}'
                    )
                });
                if is_wide {
                    assert!(
                        x + 1 < area.right() && buf[(x + 1, y)].symbol().is_empty(),
                        "wide char {sym:?} at ({x}, {y}) missing trailing empty cell"
                    );
                    x += 2;
                } else {
                    assert!(
                        !sym.is_empty(),
                        "orphaned empty cell at ({x}, {y}) without preceding wide char"
                    );
                    x += 1;
                }
            }
        }
    }

    // Narrow screen clamps cleanly without panicking.
    let narrow = Fixture::at(18, 46);
    let dlg = narrow.get("ov-dlg");
    assert!(dlg.w <= 18, "dialog clamped to narrow width: {dlg:?}");
}
