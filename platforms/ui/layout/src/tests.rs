use super::*;

/// The laid-out tree drawn as text: frames for bordered nodes, then text. Enough to compare
/// screens in tests; the TUI renderer draws styles too.
fn draw(root: &Node, w: i32, h: i32) -> String {
    let placed = layout(root, Rect::new(0, 0, w, h), &mut Scroll::new());
    let mut grid = vec![vec![' '; w as usize]; h as usize];
    paint(root, &placed, &mut grid);
    grid.iter()
        .map(|row| {
            row.iter()
                .filter(|c| **c != '\u{0}')
                .collect::<String>()
                .trim_end()
                .to_owned()
        })
        .collect::<Vec<_>>()
        .join("\n")
        .trim_end()
        .to_owned()
}

fn paint(n: &Node, p: &Placed, grid: &mut [Vec<char>]) {
    let mut put = |x: i32, y: i32, c: char| {
        let inside =
            x >= p.clip.x && x < p.clip.x + p.clip.w && y >= p.clip.y && y < p.clip.y + p.clip.h;
        if inside && y >= 0 && x >= 0 && (y as usize) < grid.len() && (x as usize) < grid[0].len() {
            grid[y as usize][x as usize] = c;
        }
    };
    let r = p.rect;
    if n.border.any() && r.w >= 2 && r.h >= 2 {
        for x in r.x + 1..r.x + r.w - 1 {
            put(x, r.y, '─');
            put(x, r.y + r.h - 1, '─');
        }
        for y in r.y + 1..r.y + r.h - 1 {
            put(r.x, y, '│');
            put(r.x + r.w - 1, y, '│');
        }
        put(r.x, r.y, '┌');
        put(r.x + r.w - 1, r.y, '┐');
        put(r.x, r.y + r.h - 1, '└');
        put(r.x + r.w - 1, r.y + r.h - 1, '┘');
    }
    let (t, _, _, l) = frame(n);
    for (i, line) in p.lines.iter().enumerate() {
        let mut x = r.x + l;
        for run in line {
            for c in run.text.chars() {
                let cw = c.width().unwrap_or(0) as i32;
                put(x, r.y + t + i as i32, c);
                for k in 1..cw {
                    put(x + k, r.y + t + i as i32, '\u{0}');
                }
                x += cw;
            }
        }
    }
    let children: Vec<&Node> = match n.kind {
        Kind::Paragraph => Vec::new(),
        _ => n.children.iter().collect(),
    };
    for (c, pc) in children.into_iter().zip(&p.children) {
        paint(c, pc, grid);
    }
}

fn el(attrs: impl FnOnce(&mut Node), child: Node) -> Node {
    let mut n = Node::new(Kind::El, vec![child]);
    attrs(&mut n);
    n
}

fn row(attrs: impl FnOnce(&mut Node), children: Vec<Node>) -> Node {
    let mut n = Node::new(Kind::Row, children);
    attrs(&mut n);
    n
}

fn column(attrs: impl FnOnce(&mut Node), children: Vec<Node>) -> Node {
    let mut n = Node::new(Kind::Column, children);
    attrs(&mut n);
    n
}

fn sized(mut n: Node, w: Length) -> Node {
    n.width = Size::new(w);
    n
}

fn tall(mut n: Node, h: Length) -> Node {
    n.height = Size::new(h);
    n
}

fn fill() -> Length {
    Length::Fill(1)
}

#[test]
fn pixels_become_cells_half_up_and_at_least_one() {
    assert_eq!(
        (
            cols(0),
            cols(1),
            cols(3),
            cols(4),
            cols(8),
            cols(12),
            cols(20)
        ),
        (0, 1, 1, 1, 1, 2, 3)
    );
    assert_eq!(
        (rows(0), rows(1), rows(8), rows(16), rows(23), rows(24)),
        (0, 1, 1, 1, 1, 2)
    );
}

#[test]
fn fill_children_share_what_px_and_shrink_leave() {
    let n = row(
        |r| r.width = Size::new(fill()),
        vec![
            sized(Node::text("ab"), Length::Shrink),
            sized(Node::new(Kind::None, vec![]), Length::Px(40)),
            sized(Node::new(Kind::None, vec![]), fill()),
            sized(Node::new(Kind::None, vec![]), Length::Fill(2)),
        ],
    );
    let p = layout(&n, Rect::new(0, 0, 20, 1), &mut Scroll::new());
    let widths: Vec<i32> = p.children.iter().map(|c| c.rect.w).collect();
    // 20 - 2 - 5 = 13 left: 1:2 gives 4 and 8, and the one cell left over goes to the first.
    assert_eq!(widths, vec![2, 5, 5, 8]);
    let xs: Vec<i32> = p.children.iter().map(|c| c.rect.x).collect();
    assert_eq!(xs, vec![0, 2, 7, 12]);
}

#[test]
fn spacing_goes_between_children_only() {
    let n = row(
        |r| r.spacing_x = 16,
        vec![Node::text("a"), Node::text("b"), Node::text("c")],
    );
    let p = layout(&n, Rect::new(0, 0, 20, 1), &mut Scroll::new());
    let xs: Vec<i32> = p.children.iter().map(|c| c.rect.x).collect();
    assert_eq!(xs, vec![0, 3, 6]);
    assert_eq!(natural_w(&n), 7);
}

#[test]
fn fill_respects_min_and_max() {
    let mut capped = sized(Node::new(Kind::None, vec![]), fill());
    capped.width.max = Some(32); // 4 columns
    let mut floored = sized(Node::new(Kind::None, vec![]), fill());
    floored.width.min = Some(80); // 10 columns
    let n = row(|r| r.width = Size::new(fill()), vec![capped, floored]);
    let p = layout(&n, Rect::new(0, 0, 12, 1), &mut Scroll::new());
    let widths: Vec<i32> = p.children.iter().map(|c| c.rect.w).collect();
    assert_eq!(widths, vec![4, 10]);
}

#[test]
fn alignment_places_a_child_in_its_space() {
    let mut centred = Node::text("hi");
    centred.align_x = AlignX::Center;
    centred.align_y = AlignY::Bottom;
    let n = el(
        |e| {
            e.width = Size::new(fill());
            e.height = Size::new(fill());
        },
        centred,
    );
    assert_eq!(draw(&n, 10, 3), "\n\n    hi");

    let mut right = Node::text("R");
    right.align_x = AlignX::Right;
    let n = row(
        |r| r.width = Size::new(fill()),
        vec![Node::text("L"), right],
    );
    assert_eq!(draw(&n, 8, 1), "L      R");

    let mut middle = Node::text("M");
    middle.align_x = AlignX::Center;
    let n = row(
        |r| r.width = Size::new(fill()),
        vec![Node::text("L"), middle],
    );
    assert_eq!(draw(&n, 9, 1), "L   M");
}

#[test]
fn text_wraps_in_a_fill_parent_and_is_cut_in_a_shrink_one() {
    let words = "one two three four";
    let n = column(|c| c.width = Size::new(fill()), vec![Node::text(words)]);
    assert_eq!(draw(&n, 9, 4), "one two\nthree\nfour");

    let n = row(|_| {}, vec![Node::text(words)]);
    assert_eq!(draw(&n, 9, 4), "one two …");
}

#[test]
fn a_paragraph_flows_its_spans_as_one_text() {
    let n = Node::new(
        Kind::Paragraph,
        vec![Node::text("bold start "), Node::text("then plain words")],
    );
    let p = layout(&n, Rect::new(0, 0, 12, 4), &mut Scroll::new());
    assert_eq!(
        p.lines,
        vec![
            vec![Run {
                span: 0,
                text: "bold start".into()
            }],
            vec![Run {
                span: 1,
                text: "then plain".into()
            }],
            vec![Run {
                span: 1,
                text: "words".into()
            }],
        ]
    );
    assert_eq!(draw(&n, 12, 4), "bold start\nthen plain\nwords");
}

#[test]
fn a_word_longer_than_the_line_is_broken() {
    let n = column(
        |c| c.width = Size::new(fill()),
        vec![Node::text("abcdefghij")],
    );
    assert_eq!(draw(&n, 4, 3), "abcd\nefgh\nij");
}

#[test]
fn wide_characters_count_two_cells() {
    assert_eq!(width("日本語"), 6);
    assert_eq!(truncate("日本語", 4), "日…");
    assert_eq!(truncate("日本語", 6), "日本語");
    assert_eq!(truncate("e\u{301}tude", 3), "e\u{301}t…");
    let n = row(|_| {}, vec![Node::text("日本語です")]);
    assert_eq!(draw(&n, 5, 1), "日本…");
}

#[test]
fn very_narrow_areas_never_panic() {
    let n = column(
        |c| {
            c.width = Size::new(fill());
            c.padding = Edges::all(16);
            c.border = Sides::ALL;
        },
        vec![row(
            |r| r.spacing_x = 64,
            vec![Node::text("abc"), Node::text("日本")],
        )],
    );
    for w in 0..6 {
        for h in 0..4 {
            let _ = draw(&n, w, h);
        }
    }
}

fn list(selected: usize, lines: usize) -> Node {
    let items = (0..lines)
        .map(|i| {
            let mut t = Node::text(format!("line {i}"));
            t.in_view = i == selected;
            t
        })
        .collect();
    let mut n = column(|c| c.scroll_y = true, items);
    n.height = Size::new(Length::Px(48)); // 3 rows
    n
}

#[test]
fn a_scrolling_column_moves_only_to_keep_the_in_view_child_visible() {
    let mut scroll = Scroll::new();
    let shown = |n: &Node, scroll: &mut Scroll| {
        let p = layout(n, Rect::new(0, 0, 10, 3), scroll);
        p.children
            .iter()
            .filter(|c| !c.clip.is_empty())
            .map(|c| c.lines[0][0].text.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(
        shown(&list(0, 10), &mut scroll),
        ["line 0", "line 1", "line 2"]
    );
    // Moving down within sight doesn't scroll.
    assert_eq!(
        shown(&list(2, 10), &mut scroll),
        ["line 0", "line 1", "line 2"]
    );
    // One past the bottom scrolls by one.
    assert_eq!(
        shown(&list(3, 10), &mut scroll),
        ["line 1", "line 2", "line 3"]
    );
    assert_eq!(
        shown(&list(9, 10), &mut scroll),
        ["line 7", "line 8", "line 9"]
    );
    // Back up within sight keeps the offset; above it, the child comes to the top.
    assert_eq!(
        shown(&list(8, 10), &mut scroll),
        ["line 7", "line 8", "line 9"]
    );
    assert_eq!(
        shown(&list(4, 10), &mut scroll),
        ["line 4", "line 5", "line 6"]
    );
    // When the content shrinks, the offset can't leave empty space at the end.
    assert_eq!(
        shown(&list(1, 4), &mut scroll),
        ["line 1", "line 2", "line 3"]
    );
}

#[test]
fn ids_are_pre_order() {
    let n = column(
        |_| {},
        vec![
            Node::new(Kind::Paragraph, vec![Node::text("a"), Node::text("b")]),
            Node::text("c"),
        ],
    );
    let p = layout(&n, Rect::new(0, 0, 10, 3), &mut Scroll::new());
    assert_eq!(p.id, 0);
    assert_eq!(p.children[0].id, 1);
    assert_eq!(p.children[1].id, 4);
}

/// The example of ADR 0027, without the focus highlight.
#[test]
fn the_adr_example() {
    let button = |label: &str| {
        el(
            |b| {
                b.border = Sides::ALL;
                b.padding = Edges::xy(8, 0);
            },
            Node::text(label),
        )
    };
    let mut count = el(|_| {}, Node::text("3"));
    count.align_y = AlignY::Center;
    let view = column(
        |c| {
            c.width = Size::new(fill());
            c.padding = Edges::all(8);
            c.spacing_y = 16;
        },
        vec![
            el(|_| {}, Node::text("Counter")),
            row(|r| r.spacing_x = 8, vec![button("-"), count, button("+")]),
            row(
                |r| r.spacing_x = 8,
                vec![Node::text("[x]"), Node::text("Paused")],
            ),
        ],
    );
    let expected = [
        "",
        " Counter",
        "",
        " ┌───┐   ┌───┐",
        " │ - │ 3 │ + │",
        " └───┘   └───┘",
        "",
        " [x] Paused",
    ]
    .join("\n");
    assert_eq!(draw(&view, 20, 9), expected);
    let _ = tall(Node::default(), Length::Shrink);
}

#[test]
fn huge_spacing_does_not_overflow() {
    let kids: Vec<Node> = (0..40000).map(|_| Node::text("x")).collect();
    let mut col = Node::new(Kind::Column, kids);
    col.spacing_y = 1_048_576;
    col.scroll_y = true;
    let placed = layout(&col, Rect::new(0, 0, 80, 24), &mut Scroll::new());
    assert_eq!(placed.children.len(), 40000);
    assert!(placed.children.iter().all(|c| c.rect.y <= MAX_CELLS));
}

#[test]
fn huge_widths_in_a_row_do_not_overflow() {
    let kids: Vec<Node> = (0..65536)
        .map(|_| {
            let mut n = Node::text("x");
            n.width = Size::new(Length::Px(u32::MAX));
            n
        })
        .collect();
    let mut row = Node::new(Kind::Row, kids);
    row.spacing_x = u32::MAX;
    row.width = Size::new(Length::Fill(1));
    let placed = layout(&row, Rect::new(0, 0, 80, 24), &mut Scroll::new());
    assert_eq!(placed.children[0].rect.x, 0);
    let mut col = Node::new(Kind::Column, vec![row]);
    col.width = Size::new(Length::Fill(1));
    let _ = layout(&col, Rect::new(0, 0, 80, 24), &mut Scroll::new());
}

/// Random trees within the frame's bounds: the layout never panics, and every rectangle stays
/// within the cell limit.
#[test]
fn random_trees_lay_out() {
    let mut seed = 0x9E37_79B9_7F4A_7C15u64;
    let mut next = move |n: u64| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed % n
    };
    fn length(r: u64, v: u32) -> Length {
        match r {
            0 => Length::Shrink,
            1 => Length::Fill((v % 65_535) as u16 + 1),
            _ => Length::Px(v),
        }
    }
    fn check(p: &Placed) {
        assert!(p.rect.x.abs() <= MAX_CELLS && p.rect.y.abs() <= MAX_CELLS);
        assert!(p.rect.w <= MAX_CELLS && p.rect.h <= MAX_CELLS);
        p.children.iter().for_each(check);
    }
    for _ in 0..300 {
        let build = |depth: u32, next: &mut dyn FnMut(u64) -> u64| -> Node {
            fn go(depth: u32, next: &mut dyn FnMut(u64) -> u64) -> Node {
                let big = |next: &mut dyn FnMut(u64) -> u64| match next(3) {
                    0 => next(40) as u32,
                    1 => 1_048_576,
                    _ => u32::MAX,
                };
                let kind = if depth == 0 { 5 } else { next(6) };
                let children: Vec<Node> = match kind {
                    0 | 5 => Vec::new(),
                    1 => vec![go(depth - 1, next)],
                    _ => (0..next(6)).map(|_| go(depth - 1, next)).collect(),
                };
                let mut n = match kind {
                    0 => Node::new(Kind::None, children),
                    1 => Node::new(Kind::El, children),
                    2 => Node::new(Kind::Row, children),
                    3 => Node::new(Kind::Column, children),
                    5 => Node::new(Kind::WrappedRow, children),
                    4 => Node::new(
                        Kind::Paragraph,
                        (0..next(4)).map(|_| Node::text("word and more")).collect(),
                    ),
                    _ => Node::text("some text here"),
                };
                let (wl, wv) = (next(3), big(next));
                n.width = Size::new(length(wl, wv));
                let (hl, hv) = (next(3), big(next));
                n.height = Size::new(length(hl, hv));
                n.spacing_x = big(next);
                n.spacing_y = big(next);
                n.padding = Edges::all(big(next));
                n.border = if next(2) == 0 {
                    Sides::ALL
                } else {
                    Sides::NONE
                };
                n.scroll_y = next(3) == 0;
                n.in_view = next(5) == 0;
                n
            }
            go(depth, next)
        };
        let root = build(4, &mut next);
        let placed = layout(&root, Rect::new(0, 0, 80, 24), &mut Scroll::new());
        check(&placed);
    }
}

fn table(columns: Vec<Size>, rows_data: Vec<Node>) -> Node {
    Node::new(Kind::Table(columns), rows_data)
}

fn trow(cells: Vec<Node>) -> Node {
    Node::new(Kind::Row, cells)
}

#[test]
fn table_shrink_column_uses_widest_cell_and_fill_shares_rest() {
    let cols = vec![
        Size::new(Length::Shrink),
        Size::new(Length::Px(40)), // 5 cells
        Size::new(Length::Fill(1)),
        Size::new(Length::Fill(2)),
    ];
    let mut t = table(
        cols,
        vec![
            trow(vec![
                el(|_| {}, Node::text("Id")),
                el(|_| {}, Node::text("Code")),
                el(|_| {}, Node::text("A")),
                el(|_| {}, Node::text("B")),
            ]),
            trow(vec![
                Node::text("12345"),
                Node::text("x"),
                Node::text("a"),
                Node::text("b"),
            ]),
            trow(vec![
                Node::text("6"),
                Node::text("yy"),
                Node::text("c"),
                Node::text("d"),
            ]),
        ],
    );
    t.width = Size::new(fill());
    t.spacing_x = 8; // 1 cell between columns (3 gaps)
    // 26 - 3 (gaps) - 5 (shrink) - 5 (px 40) = 13 left for 1:2 -> 5 and 8.
    let p = layout(&t, Rect::new(0, 0, 26, 5), &mut Scroll::new());
    let hdr = &p.children[0];
    let widths: Vec<i32> = hdr.children.iter().map(|c| c.rect.w).collect();
    assert_eq!(widths, vec![5, 5, 5, 8]);
    let xs: Vec<i32> = hdr.children.iter().map(|c| c.rect.x).collect();
    assert_eq!(xs, vec![0, 6, 12, 18]);
    // Data cells align to the same column slots.
    let row1 = &p.children[1];
    assert_eq!(row1.children[0].rect.x, 0);
    assert_eq!(row1.children[1].rect.x, 6);
    assert_eq!(row1.children[2].rect.x, 12);
    assert_eq!(row1.children[3].rect.x, 18);
}

#[test]
fn table_truncates_wide_and_combining_text_without_wrapping() {
    let cols = vec![Size::new(Length::Px(48)), Size::new(Length::Shrink)]; // 6 cells, shrink
    let mut t = table(
        cols,
        vec![
            trow(vec![
                el(|_| {}, Node::text("CJK")),
                el(|_| {}, Node::text("Next")),
            ]),
            trow(vec![
                el(
                    |e| e.width = Size::new(fill()),
                    Node::text("日本語テキスト"),
                ),
                Node::text("OK"),
            ]),
            trow(vec![
                el(
                    |e| e.width = Size::new(fill()),
                    Node::text("e\u{301}tude-long"),
                ),
                Node::text("OK"),
            ]),
        ],
    );
    t.width = Size::new(fill());
    t.spacing_x = 8; // 1 cell gap
    let p = layout(&t, Rect::new(0, 0, 20, 4), &mut Scroll::new());
    assert_eq!(
        p.children[1].children[0].children[0].lines[0][0].text,
        "日本…"
    );
    assert_eq!(
        p.children[2].children[0].children[0].lines[0][0].text,
        "e\u{301}tude…"
    );
    assert_eq!(
        draw(&t, 20, 4),
        ["CJK    Next", "日本…  OK", "etude… OK"].join("\n")
    );
}

#[test]
fn table_narrow_terminal_shrinks_shrink_columns_and_clips() {
    let cols = vec![Size::new(Length::Shrink), Size::new(Length::Shrink)];
    let mut t = table(
        cols,
        vec![
            trow(vec![
                el(|_| {}, Node::text("Left")),
                el(|_| {}, Node::text("RightColumn")),
            ]),
            trow(vec![Node::text("123456"), Node::text("abcdefghij")]),
        ],
    );
    t.width = Size::new(fill());
    t.spacing_x = 8; // 1 gap
    // 12 cells total: 1 gap + 6 (first) + 11 (second) = 18 > 12, so last shrink gives up 6 -> 5.
    let p = layout(&t, Rect::new(0, 0, 12, 3), &mut Scroll::new());
    let hdr = &p.children[0];
    assert_eq!(hdr.children[0].rect.w, 6);
    assert_eq!(hdr.children[1].rect.w, 5);
    assert_eq!(draw(&t, 12, 3), "Left   Righ…\n123456 abcd…");
}

#[test]
fn table_scroll_y_pins_header_and_scrolls_body() {
    let make = |selected: usize| {
        let mut rows_data = vec![trow(vec![el(|_| {}, Node::text("Name"))])];
        for i in 0..6 {
            let mut cell = Node::text(format!("row {i}"));
            cell.in_view = i == selected;
            rows_data.push(trow(vec![cell]));
        }
        let mut t = table(vec![Size::new(fill())], rows_data);
        t.width = Size::new(fill());
        t.height = Size::new(Length::Px(64)); // 4 rows: 1 header + 3 body
        t.scroll_y = true;
        t
    };
    let mut scroll = Scroll::new();
    let visible = |t: &Node, scroll: &mut Scroll| {
        let p = layout(t, Rect::new(0, 0, 12, 4), scroll);
        assert_eq!(p.children[0].rect.y, 0, "header stays pinned at top");
        assert!(!p.children[0].clip.is_empty(), "header stays visible");
        p.children[1..]
            .iter()
            .filter(|r| !r.clip.is_empty())
            .map(|r| r.children[0].lines[0][0].text.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(visible(&make(0), &mut scroll), ["row 0", "row 1", "row 2"]);
    assert_eq!(visible(&make(5), &mut scroll), ["row 3", "row 4", "row 5"]);
    assert_eq!(visible(&make(1), &mut scroll), ["row 1", "row 2", "row 3"]);
}

#[test]
fn table_empty_columns_and_header_only_do_not_panic() {
    let empty = table(vec![], vec![]);
    assert_eq!(draw(&empty, 10, 4), "");
    let header_only = table(
        vec![Size::new(Length::Shrink)],
        vec![trow(vec![el(|_| {}, Node::text("Header"))])],
    );
    assert_eq!(draw(&header_only, 10, 4), "Header");
}

fn nearby(placement: Placement, node: Node) -> Nearby {
    Nearby { placement, node }
}

#[test]
fn nearby_does_not_change_parent_size_and_places_all_six_positions() {
    let mut parent = el(
        |e| {
            e.width = Size::new(Length::Px(48)); // 6 cols
            e.height = Size::new(Length::Px(32)); // 2 rows
            e.padding = Edges::all(8);
            e.border = Sides::ALL;
        },
        Node::text("ok"),
    );
    let mut behind = Node::text("BG");
    behind.align_x = AlignX::Right;
    behind.align_y = AlignY::Bottom;
    let mut front = Node::text("FG");
    front.align_x = AlignX::Center;
    front.align_y = AlignY::Center;
    let mut abv = Node::text("AB");
    abv.align_x = AlignX::Left;
    let mut blw = Node::text("BL");
    blw.align_x = AlignX::Right;
    let mut lft = Node::text("L");
    lft.align_y = AlignY::Center;
    let mut rgt = Node::text("R");
    rgt.align_y = AlignY::Bottom;
    parent.nearby = vec![
        nearby(Placement::BehindContent, behind),
        nearby(Placement::InFront, front),
        nearby(Placement::Above, abv),
        nearby(Placement::Below, blw),
        nearby(Placement::OnLeft, lft),
        nearby(Placement::OnRight, rgt),
    ];
    // Natural size ignores nearby elements.
    assert_eq!(natural_w(&parent), 6);
    assert_eq!(natural_h(&parent, 6, false, false), 2);

    // Place parent at (10, 5) via a padded root el.
    let root = el(
        |e| {
            e.width = Size::new(fill());
            e.height = Size::new(fill());
            e.padding = Edges {
                top: 80,  // 5 rows
                left: 80, // 10 cols
                right: 0,
                bottom: 0,
            };
        },
        parent,
    );
    let p = layout(&root, Rect::new(0, 0, 30, 15), &mut Scroll::new());
    let par = &p.children[0];
    assert_eq!(par.rect, Rect::new(10, 5, 6, 2));
    assert_eq!(par.nearby.len(), 6);
    assert_eq!(par.nearby[0].1.rect, Rect::new(14, 6, 2, 1)); // behind right-bottom
    assert_eq!(par.nearby[1].1.rect, Rect::new(12, 5, 2, 1)); // inFront center-center
    assert_eq!(par.nearby[2].1.rect, Rect::new(10, 4, 2, 1)); // above left
    assert_eq!(par.nearby[3].1.rect, Rect::new(14, 7, 2, 1)); // below right
    assert_eq!(par.nearby[4].1.rect, Rect::new(9, 5, 1, 1)); // onLeft center
    assert_eq!(par.nearby[5].1.rect, Rect::new(16, 6, 1, 1)); // onRight bottom
    // Pre-order ids: root=0, parent=1, parent child=2, then nearby 3..=8.
    let ids: Vec<usize> = par.nearby.iter().map(|(_, n)| n.id).collect();
    assert_eq!(ids, vec![3, 4, 5, 6, 7, 8]);
}

#[test]
fn nearby_follows_scrolled_parent_clips_to_screen_and_skips_hidden_parent() {
    let mut items = Vec::new();
    for i in 0..6 {
        let mut row = Node::text(format!("row {i}"));
        row.in_view = i == 5;
        if i == 0 || i == 5 {
            row.nearby
                .push(nearby(Placement::Below, Node::text("drop")));
        }
        items.push(row);
    }
    let mut col = column(|c| c.scroll_y = true, items);
    col.width = Size::new(fill());
    col.height = Size::new(Length::Px(48)); // 3 rows: shows row 3, row 4, row 5 at y=0,1,2
    let root = el(
        |e| {
            e.width = Size::new(fill());
            e.height = Size::new(fill());
        },
        col,
    );
    let p = layout(&root, Rect::new(0, 0, 12, 8), &mut Scroll::new());
    let c = &p.children[0];
    // row 0 is scrolled out of sight -> its nearby element is skipped (not placed).
    assert!(c.children[0].clip.is_empty());
    assert!(c.children[0].nearby.is_empty());
    // row 5 is at y=2 -> its below dropdown starts at y=3 (outside col's height 3) and clips to screen (h=8).
    let r5 = &c.children[5];
    assert_eq!(r5.rect.y, 2);
    assert_eq!(r5.nearby.len(), 1);
    let drop = &r5.nearby[0].1;
    assert_eq!(drop.rect, Rect::new(0, 3, 4, 1));
    assert_eq!(drop.clip, Rect::new(0, 3, 4, 1));
    // Pre-order ids after skipped row 0 nearby: root=0, col=1, r0=2, r0.drop=3 (skipped), r1=4, r2=5, r3=6, r4=7, r5=8, r5.drop=9.
    assert_eq!(r5.id, 8);
    assert_eq!(drop.id, 9);
}

#[test]
fn nearby_on_narrow_screen_never_panics() {
    let mut parent = Node::text("abc");
    let mut ov = Node::text("very long overlay");
    ov.width = Size::new(Length::Px(400));
    ov.height = Size::new(Length::Px(160));
    parent.nearby = vec![
        nearby(Placement::InFront, ov.clone()),
        nearby(Placement::Above, ov.clone()),
        nearby(Placement::Below, ov.clone()),
        nearby(Placement::OnLeft, ov.clone()),
        nearby(Placement::OnRight, ov),
    ];
    for w in 0..5 {
        for h in 0..4 {
            let _ = layout(&parent, Rect::new(0, 0, w, h), &mut Scroll::new());
        }
    }
}

fn wrapped(attrs: impl FnOnce(&mut Node), children: Vec<Node>) -> Node {
    let mut n = Node::new(Kind::WrappedRow, children);
    attrs(&mut n);
    n
}

#[test]
fn a_wrapped_row_starts_a_new_line_where_the_next_child_does_not_fit() {
    let words = ["alpha", "beta", "gamma", "delta", "epsilon"];
    let n = wrapped(
        |r| {
            r.width = Size::new(fill());
            r.spacing_x = 8;
            r.spacing_y = 16;
        },
        words.iter().map(|w| Node::text(*w)).collect(),
    );
    assert_eq!(draw(&n, 15, 6), "alpha beta\n\ngamma delta\n\nepsilon");
    assert_eq!(draw(&n, 16, 6), "alpha beta gamma\n\ndelta epsilon");
    // Wide enough for all: one line, as a row.
    assert_eq!(draw(&n, 40, 2), "alpha beta gamma delta epsilon");
    // Its natural height in a column counts the lines and the gaps between them.
    let c = column(
        |_| {},
        vec![sized(n.clone(), Length::Px(120)), Node::text("after")],
    );
    assert_eq!(
        draw(&c, 30, 8),
        "alpha beta\n\ngamma delta\n\nepsilon\nafter"
    );
}

#[test]
fn a_wrapped_row_keeps_fill_children_at_their_content_and_wraps_a_too_wide_text() {
    let n = wrapped(
        |r| r.width = Size::new(fill()),
        vec![
            sized(Node::text("ab"), fill()),
            Node::text("much too long"),
            Node::text("cd"),
        ],
    );
    assert_eq!(draw(&n, 8, 4), "ab\nmuch too\nlong\ncd");
}

#[test]
fn a_wrapped_row_aligns_children_in_their_line() {
    let n = wrapped(
        |_| {},
        vec![
            tall(Node::text("hi"), Length::Px(48)),
            el(|e| e.align_y = AlignY::Bottom, Node::text("lo")),
        ],
    );
    assert_eq!(draw(&n, 10, 3), "hi\n\n  lo");
}

#[test]
fn border_sides_take_one_cell_each_only_where_drawn() {
    let mut n = el(|_| {}, Node::text("x"));
    n.border = Sides {
        top: false,
        right: false,
        bottom: true,
        left: true,
    };
    let c = column(|_| {}, vec![n, Node::text("y")]);
    let placed = layout(&c, Rect::new(0, 0, 10, 4), &mut Scroll::new());
    let framed = &placed.children[0];
    assert_eq!(framed.rect, Rect::new(0, 0, 2, 2));
    assert_eq!(framed.children[0].rect, Rect::new(1, 0, 1, 1));
    assert_eq!(placed.children[1].rect.y, 2);
}
