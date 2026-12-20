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

const SIZES: [(u16, u16); 2] = [(80, 30), (30, 30)];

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
