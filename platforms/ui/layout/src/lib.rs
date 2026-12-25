//! The layout rules of punk's `Element` layer ([ADR 0027]), in terminal cells.
//!
//! A [`Node`] tree comes from the app's `view`, with lengths in CSS pixels. [`layout`] places
//! every node in a rectangle of cells, and the TUI renderer only draws those rectangles. A cell
//! counts as 8 px wide and 16 px high, rounded half up, and any length above zero is at least one
//! cell ([`cols`], [`rows`]).
//!
//! The rules are elm-ui's (credited in ADR 0027; this is our own code):
//!
//! - In a `row` (or `column`), `px` and `shrink` children get their size first; `fill`
//!   children share what is left in proportion to their portions, within their min/max.
//! - `spacing` goes only between children; `padding` (and a border) is inside the element.
//! - An element without a width is `shrink`. Text wraps at word boundaries in a `paragraph`,
//!   and a `text` wraps too when its parent's width is not `shrink` (punk's one deviation from
//!   elm-ui). Text that can't wrap is cut with `…`.
//! - Alignment places a child in the space its parent gives it.
//! - A `scroll_y` element shows its content through its own height. It scrolls only when its
//!   `in_view` descendant would leave the area, and keeps its offset between frames otherwise.
//!
//! [ADR 0027]: ../../../../docs/adr/0027-shared-element-ui-layer.md
#![forbid(unsafe_code)]

use std::collections::HashMap;

use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

/// Horizontal pixels as columns: `px / 8`, half up, at least 1 when `px > 0`.
pub fn cols(px: u32) -> i32 {
    cells(px, 8)
}

/// Vertical pixels as rows: `px / 16`, half up, at least 1 when `px > 0`.
pub fn rows(px: u32) -> i32 {
    cells(px, 16)
}

fn cells(px: u32, per: u32) -> i32 {
    if px == 0 {
        return 0;
    }
    let n = (u64::from(px) + u64::from(per) / 2) / u64::from(per);
    sat(i64::try_from(n.max(1)).unwrap_or(i64::MAX))
}

/// The largest size or position the layout works with, in cells. Every size, sum and position
/// is kept within it, so that the sums of a frame's sizes (up to 65,536 children of up to
/// 131,072 cells, and spacing between them) can't overflow: a huge view is laid out as one
/// that doesn't fit, not as a wrong one.
pub const MAX_CELLS: i32 = 1 << 24;

/// `v` within `-MAX_CELLS..=MAX_CELLS`.
fn sat(v: i64) -> i32 {
    // The clamp keeps the value inside i32.
    v.clamp(-i64::from(MAX_CELLS), i64::from(MAX_CELLS)) as i32
}

/// The sum of sizes, kept within `MAX_CELLS`.
fn total(values: impl IntoIterator<Item = i32>) -> i32 {
    sat(values.into_iter().map(i64::from).sum())
}

/// How long a node is along one axis.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Length {
    /// As small as the content.
    #[default]
    Shrink,
    /// A share of what is left in the parent, in proportion to the portion (`fill` is 1).
    Fill(u16),
    /// Exactly this many CSS pixels.
    Px(u32),
}

/// A length with optional bounds, all in CSS pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Size {
    pub length: Length,
    pub min: Option<u32>,
    pub max: Option<u32>,
}

impl Size {
    pub const fn new(length: Length) -> Self {
        Self {
            length,
            min: None,
            max: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AlignX {
    #[default]
    Left,
    Center,
    Right,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AlignY {
    #[default]
    Top,
    Center,
    Bottom,
}

/// The sides of a node that draw a one-cell line (`Border.width`, `Border.widthEach`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Sides {
    pub top: bool,
    pub right: bool,
    pub bottom: bool,
    pub left: bool,
}

impl Sides {
    pub const ALL: Sides = Sides {
        top: true,
        right: true,
        bottom: true,
        left: true,
    };
    pub const NONE: Sides = Sides {
        top: false,
        right: false,
        bottom: false,
        left: false,
    };

    pub fn any(self) -> bool {
        self.top || self.right || self.bottom || self.left
    }
}

/// Padding in CSS pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Edges {
    pub top: u32,
    pub right: u32,
    pub bottom: u32,
    pub left: u32,
}

impl Edges {
    pub const fn all(px: u32) -> Self {
        Self::xy(px, px)
    }

    pub const fn xy(x: u32, y: u32) -> Self {
        Self {
            top: y,
            right: x,
            bottom: y,
            left: x,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum Kind {
    /// Nothing: takes no space.
    #[default]
    None,
    /// One child.
    El,
    Row,
    /// A row that starts a new line where the next child doesn't fit; children keep their own
    /// width (`fill` counts as `shrink`), lines are `spacing_y` apart.
    WrappedRow,
    Column,
    /// Its children are texts that flow as one, wrapped at the paragraph's width.
    Paragraph,
    Text(String),
    /// A table whose first child is the header row and remaining children are data rows.
    /// The vector holds each column's requested width.
    Table(Vec<Size>),
}

/// Where a nearby element sits relative to its parent's border box (ADR 0027 amendment).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Placement {
    BehindContent,
    InFront,
    Above,
    Below,
    OnLeft,
    OnRight,
}

/// An element attached to a parent via a nearby attribute; never affects the parent's size.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Nearby {
    pub placement: Placement,
    pub node: Node,
}

/// A node of the view, as the renderer read it from the app's frame.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Node {
    pub kind: Kind,
    pub width: Size,
    pub height: Size,
    pub padding: Edges,
    /// Between children: horizontally in a row, vertically in a column (CSS pixels).
    pub spacing_x: u32,
    pub spacing_y: u32,
    pub align_x: AlignX,
    pub align_y: AlignY,
    /// A one-cell line on these sides (any `Border.width` of 1 px or more).
    pub border: Sides,
    pub scroll_y: bool,
    pub in_view: bool,
    pub children: Vec<Node>,
    pub nearby: Vec<Nearby>,
}

impl Node {
    pub fn new(kind: Kind, children: Vec<Node>) -> Self {
        Self {
            kind,
            children,
            ..Self::default()
        }
    }

    pub fn text(text: impl Into<String>) -> Self {
        Self::new(Kind::Text(text.into()), Vec::new())
    }
}

/// A rectangle of cells. `x`/`y` can be negative for content scrolled out of sight.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl Rect {
    pub const fn new(x: i32, y: i32, w: i32, h: i32) -> Self {
        Self { x, y, w, h }
    }

    /// The part of `self` inside `other` (empty when they don't meet).
    pub fn intersect(self, other: Rect) -> Rect {
        let x = self.x.max(other.x);
        let y = self.y.max(other.y);
        let r = (self.x + self.w).min(other.x + other.w);
        let b = (self.y + self.h).min(other.y + other.h);
        Rect::new(x, y, (r - x).max(0), (b - y).max(0))
    }

    pub fn is_empty(self) -> bool {
        self.w <= 0 || self.h <= 0
    }

    fn shrink(self, top: i32, right: i32, bottom: i32, left: i32) -> Rect {
        Rect::new(
            self.x + left,
            self.y + top,
            (self.w - left - right).max(0),
            (self.h - top - bottom).max(0),
        )
    }
}

/// A piece of a laid-out line: text from one span (the child index in a paragraph, 0 for a
/// text).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Run {
    pub span: usize,
    pub text: String,
}

/// Where a node ended up.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Placed {
    /// The node's place in the tree, in pre-order (the root is 0).
    pub id: usize,
    pub rect: Rect,
    /// The part of `rect` that is visible (inside every ancestor's content and scroll area).
    pub clip: Rect,
    /// For a text or paragraph: its lines, relative to the content's top-left corner.
    pub lines: Vec<Vec<Run>>,
    pub children: Vec<Placed>,
    /// Laid-out nearby elements attached to this node, in document order.
    pub nearby: Vec<(Placement, Placed)>,
}

/// Scroll offsets of `scroll_y` nodes, by node id, kept by the renderer between frames.
pub type Scroll = HashMap<usize, i32>;

struct Ctx<'a> {
    screen: Rect,
    next_id: &'a mut usize,
    old: &'a Scroll,
    kept: &'a mut Scroll,
}

/// Lays the tree out in `area`. `scroll` holds the offsets of the previous frame and gets the
/// new ones.
pub fn layout(root: &Node, area: Rect, scroll: &mut Scroll) -> Placed {
    let mut next_id = 0;
    let mut kept = Scroll::new();
    let mut ctx = Ctx {
        screen: area,
        next_id: &mut next_id,
        old: scroll,
        kept: &mut kept,
    };
    let placed = place(root, area, area, false, false, &mut ctx);
    *scroll = kept;
    placed
}

/// The display width of a text, in cells.
pub fn width(text: &str) -> i32 {
    i32::try_from(UnicodeWidthStr::width(text)).unwrap_or(i32::MAX)
}

/// The text cut to `w` cells, with `…` as the last cell when it didn't fit.
pub fn truncate(text: &str, w: i32) -> String {
    if w <= 0 {
        return String::new();
    }
    if width(text) <= w {
        return text.to_owned();
    }
    let mut out = String::new();
    let mut used = 0;
    for c in text.chars() {
        let cw = i32::try_from(c.width().unwrap_or(0)).unwrap_or(0);
        if used + cw > w - 1 {
            break;
        }
        out.push(c);
        used += cw;
    }
    out.push('…');
    out
}

// --- measuring ----------------------------------------------------------------------------

fn frame(n: &Node) -> (i32, i32, i32, i32) {
    let b = n.border;
    (
        rows(n.padding.top) + i32::from(b.top),
        cols(n.padding.right) + i32::from(b.right),
        rows(n.padding.bottom) + i32::from(b.bottom),
        cols(n.padding.left) + i32::from(b.left),
    )
}

fn clamp(v: i32, size: Size, to_cells: fn(u32) -> i32) -> i32 {
    let mut v = v.max(0);
    if let Some(max) = size.max {
        v = v.min(to_cells(max));
    }
    if let Some(min) = size.min {
        v = v.max(to_cells(min));
    }
    v
}

/// The width the node takes when it shrinks to its content.
fn natural_w(n: &Node) -> i32 {
    if let Length::Px(px) = n.width.length {
        return clamp(cols(px), n.width, cols);
    }
    let (_, r, _, l) = frame(n);
    let content = match &n.kind {
        Kind::None => return clamp(0, n.width, cols),
        Kind::Text(t) => t.lines().map(width).max().unwrap_or(0),
        Kind::Paragraph => total(n.children.iter().map(span_text).map(|t| width(&t))),
        Kind::El => n.children.first().map_or(0, natural_w),
        Kind::Row | Kind::WrappedRow => {
            let gaps = gaps(n.children.len(), cols(n.spacing_x));
            total(n.children.iter().map(natural_w).chain([gaps]))
        }
        Kind::Column => n.children.iter().map(natural_w).max().unwrap_or(0),
        Kind::Table(columns) => {
            let widths = columns.iter().enumerate().map(|(j, col)| match col.length {
                Length::Px(px) => clamp(cols(px), *col, cols),
                Length::Shrink | Length::Fill(_) => clamp(table_col_natural_w(n, j), *col, cols),
            });
            let gaps = gaps(columns.len(), cols(n.spacing_x));
            total(widths.chain([gaps]))
        }
    };
    clamp(total([content, l, r]), n.width, cols)
}

/// The natural width of column `j` across all rows (header + data) in table `n`.
fn table_col_natural_w(n: &Node, col: usize) -> i32 {
    n.children
        .iter()
        .filter_map(|row| row.children.get(col))
        .map(natural_w)
        .max()
        .unwrap_or(0)
}

/// The column widths of table `n` in `avail` cells.
fn table_col_widths(n: &Node, columns: &[Size], avail: i32) -> Vec<i32> {
    if columns.is_empty() {
        return Vec::new();
    }
    let spacing = cols(n.spacing_x);
    let mut sizes = vec![0; columns.len()];
    let mut fixed = gaps(columns.len(), spacing);
    let mut portions = 0i64;
    for (j, col) in columns.iter().enumerate() {
        match col.length {
            Length::Fill(p) => portions += i64::from(p.max(1)),
            Length::Px(px) => sizes[j] = clamp(cols(px), *col, cols),
            Length::Shrink => sizes[j] = clamp(table_col_natural_w(n, j), *col, cols),
        }
        if !matches!(col.length, Length::Fill(_)) {
            fixed = total([fixed, sizes[j]]);
        }
    }
    if portions > 0 {
        let rest = (i64::from(avail) - i64::from(fixed)).max(0);
        let mut handed = 0i64;
        let mut fills = Vec::new();
        for (j, col) in columns.iter().enumerate() {
            if let Length::Fill(p) = col.length {
                let share = rest * i64::from(p.max(1)) / portions;
                handed += share;
                sizes[j] = sat(share);
                fills.push(j);
            }
        }
        for &j in fills.iter().cycle().take((rest - handed) as usize) {
            sizes[j] += 1;
        }
        for &j in &fills {
            sizes[j] = clamp(sizes[j], columns[j], cols);
        }
    }
    // Narrow table: `shrink` columns give up space, the last one first, so the table fits and
    // cell text is cut with `…` instead of overflowing.
    let mut over = i64::from(total(
        sizes.iter().copied().chain([gaps(sizes.len(), spacing)]),
    )) - i64::from(avail);
    for (j, col) in columns.iter().enumerate().rev() {
        if over <= 0 {
            break;
        }
        if col.length == Length::Shrink {
            let give = over.min(i64::from(sizes[j]));
            sizes[j] = sat(i64::from(sizes[j]) - give);
            over -= give;
        }
    }
    sizes
}

fn table_row_height(row: &Node, col_widths: &[i32]) -> i32 {
    if let Length::Px(px) = row.height.length {
        return clamp(rows(px), row.height, rows);
    }
    let (t, _, b, _) = frame(row);
    let content = row
        .children
        .iter()
        .zip(col_widths)
        .map(|(cell, &cw)| natural_h(cell, cw, false, true))
        .max()
        .unwrap_or(0);
    clamp(total([content, t, b]), row.height, rows)
}

/// The height the node takes at width `w` when it shrinks to its content.
fn natural_h(n: &Node, w: i32, wrap: bool, in_table: bool) -> i32 {
    if let Length::Px(px) = n.height.length {
        return clamp(rows(px), n.height, rows);
    }
    let (t, r, b, l) = frame(n);
    let inner = (w - l - r).max(0);
    let content = match &n.kind {
        Kind::None => return clamp(0, n.height, rows),
        Kind::Text(text) => sat(text_lines(text, inner, wrap).len() as i64),
        Kind::Paragraph => sat(paragraph_lines(n, inner).len() as i64),
        Kind::El => n.children.first().map_or(0, |c| {
            let cw = cross(c.width, natural_w(c), inner, cols);
            natural_h(c, cw, wraps(c, n, in_table), in_table)
        }),
        Kind::Column => {
            let gaps = gaps(n.children.len(), rows(n.spacing_y));
            total(
                n.children
                    .iter()
                    .map(|c| {
                        let cw = cross(c.width, natural_w(c), inner, cols);
                        natural_h(c, cw, wraps(c, n, in_table), in_table)
                    })
                    .chain([gaps]),
            )
        }
        Kind::WrappedRow => {
            let (widths, lines) = wrapped_lines(n, inner);
            let heights = lines
                .iter()
                .map(|line| line_height(n, line.clone(), &widths, in_table));
            total(heights.chain([gaps(lines.len(), rows(n.spacing_y))]))
        }
        Kind::Row => {
            let widths = main_sizes(n, inner, 0, true, in_table);
            n.children
                .iter()
                .zip(widths)
                .map(|(c, cw)| natural_h(c, cw, wraps(c, n, in_table), in_table))
                .max()
                .unwrap_or(0)
        }
        Kind::Table(columns) => {
            let col_widths = table_col_widths(n, columns, inner);
            let gaps = gaps(n.children.len(), rows(n.spacing_y));
            total(
                n.children
                    .iter()
                    .map(|row| table_row_height(row, &col_widths))
                    .chain([gaps]),
            )
        }
    };
    clamp(total([content, t, b]), n.height, rows)
}

/// The width of each child of a wrapped row in `avail` cells, and its lines as ranges of
/// children: a child goes on the next line when it doesn't fit after the one before.
fn wrapped_lines(n: &Node, avail: i32) -> (Vec<i32>, Vec<std::ops::Range<usize>>) {
    let spacing = cols(n.spacing_x);
    let widths: Vec<i32> = n
        .children
        .iter()
        .map(|c| {
            let w = match c.width.length {
                Length::Px(px) => cols(px),
                Length::Shrink | Length::Fill(_) => natural_w(c),
            };
            clamp(w, c.width, cols).min(avail.max(0))
        })
        .collect();
    let mut lines = Vec::new();
    let mut start = 0;
    let mut x = 0;
    for (i, &w) in widths.iter().enumerate() {
        if i == 0 {
            x = w;
            continue;
        }
        let next = total([x, spacing, w]);
        if next > avail {
            lines.push(start..i);
            start = i;
            x = w;
        } else {
            x = next;
        }
    }
    if !widths.is_empty() {
        lines.push(start..widths.len());
    }
    (widths, lines)
}

/// The height of a child of a wrapped row at width `w`: its own, or its content's.
fn item_height(c: &Node, n: &Node, w: i32, in_table: bool) -> i32 {
    match c.height.length {
        Length::Px(px) => clamp(rows(px), c.height, rows),
        Length::Shrink | Length::Fill(_) => clamp(
            natural_h(c, w, wraps(c, n, in_table), in_table),
            c.height,
            rows,
        ),
    }
}

/// The height of one line of a wrapped row: its tallest child.
fn line_height(n: &Node, line: std::ops::Range<usize>, widths: &[i32], in_table: bool) -> i32 {
    line.map(|i| item_height(&n.children[i], n, widths[i], in_table))
        .max()
        .unwrap_or(0)
}

fn gaps(children: usize, spacing: i32) -> i32 {
    sat(children.saturating_sub(1) as i64 * i64::from(spacing))
}

/// A text child wraps when its parent's width is not `shrink` (or it is in a paragraph), except
/// inside table cells where text truncates at the cell width.
fn wraps(child: &Node, parent: &Node, in_table: bool) -> bool {
    !in_table && matches!(child.kind, Kind::Text(_)) && parent.width.length != Length::Shrink
}

/// The size along the parent's cross axis: `fill` takes it all, `px` its own, `shrink` its
/// content (but never more than the parent has).
fn cross(size: Size, natural: i32, avail: i32, to_cells: fn(u32) -> i32) -> i32 {
    match size.length {
        Length::Fill(_) => clamp(avail, size, to_cells),
        Length::Px(px) => clamp(to_cells(px), size, to_cells),
        Length::Shrink => clamp(natural.min(avail), size, to_cells),
    }
}

/// The sizes of a row's children along x (`horizontal`) or a column's along y, in `avail`.
fn main_sizes(n: &Node, avail: i32, cross_w: i32, horizontal: bool, in_table: bool) -> Vec<i32> {
    let (spacing, to_cells): (i32, fn(u32) -> i32) = if horizontal {
        (cols(n.spacing_x), cols)
    } else {
        (rows(n.spacing_y), rows)
    };
    let mut sizes = vec![0; n.children.len()];
    let mut fixed = gaps(n.children.len(), spacing);
    let mut portions = 0i64;
    for (i, c) in n.children.iter().enumerate() {
        let size = if horizontal { c.width } else { c.height };
        match size.length {
            Length::Fill(p) => portions += i64::from(p.max(1)),
            Length::Px(px) => sizes[i] = clamp(to_cells(px), size, to_cells),
            Length::Shrink => {
                sizes[i] = if horizontal {
                    clamp(natural_w(c), size, to_cells)
                } else {
                    let cw = cross(c.width, natural_w(c), cross_w, cols);
                    clamp(
                        natural_h(c, cw, wraps(c, n, in_table), in_table),
                        size,
                        to_cells,
                    )
                }
            }
        }
        if !matches!(size.length, Length::Fill(_)) {
            fixed = total([fixed, sizes[i]]);
        }
    }
    if portions > 0 {
        let rest = (i64::from(avail) - i64::from(fixed)).max(0);
        let mut handed = 0i64;
        let mut fills = Vec::new();
        for (i, c) in n.children.iter().enumerate() {
            let size = if horizontal { c.width } else { c.height };
            if let Length::Fill(p) = size.length {
                let share = rest * i64::from(p.max(1)) / portions;
                handed += share;
                sizes[i] = sat(share);
                fills.push(i);
            }
        }
        // What the division left over, one cell each, from the first fill on.
        for &i in fills.iter().cycle().take((rest - handed) as usize) {
            sizes[i] += 1;
        }
        for &i in &fills {
            let c = &n.children[i];
            let size = if horizontal { c.width } else { c.height };
            sizes[i] = clamp(sizes[i], size, to_cells);
        }
    }
    // Content wider than the row: `shrink` children give up space, the last one first, so the
    // row fits and their text is cut with `…` instead of drawn outside.
    if horizontal {
        let mut over = i64::from(total(
            sizes.iter().copied().chain([gaps(sizes.len(), spacing)]),
        )) - i64::from(avail);
        for (i, c) in n.children.iter().enumerate().rev() {
            if over <= 0 {
                break;
            }
            if c.width.length == Length::Shrink {
                let give = over.min(i64::from(sizes[i]));
                sizes[i] = sat(i64::from(sizes[i]) - give);
                over -= give;
            }
        }
    }
    sizes
}

// --- text -------------------------------------------------------------------------------

fn span_text(n: &Node) -> String {
    match &n.kind {
        Kind::Text(t) => t.clone(),
        _ => n.children.iter().map(span_text).collect(),
    }
}

/// The lines of a text at width `w`: wrapped at words when `wrap`, otherwise one line per line
/// of the text, cut with `…`.
fn text_lines(text: &str, w: i32, wrap: bool) -> Vec<Vec<Run>> {
    if wrap {
        return wrap_runs(&[(0, text.to_owned())], w);
    }
    text.lines()
        .map(|l| {
            vec![Run {
                span: 0,
                text: truncate(l, w),
            }]
        })
        .collect()
}

fn paragraph_lines(n: &Node, w: i32) -> Vec<Vec<Run>> {
    let spans: Vec<(usize, String)> = n
        .children
        .iter()
        .enumerate()
        .map(|(i, c)| (i, span_text(c)))
        .collect();
    wrap_runs(&spans, w)
}

/// Words of several spans flowed into lines of at most `w` cells. A word longer than a line
/// is broken by characters. Newlines in the text start a new line.
fn wrap_runs(spans: &[(usize, String)], w: i32) -> Vec<Vec<Run>> {
    let w = w.max(1);
    let mut lines: Vec<Vec<Run>> = vec![Vec::new()];
    let mut used = 0;
    let push = |lines: &mut Vec<Vec<Run>>, span: usize, text: &str| {
        let line = lines.last_mut().expect("at least one line");
        match line.last_mut() {
            Some(run) if run.span == span => run.text.push_str(text),
            _ => line.push(Run {
                span,
                text: text.to_owned(),
            }),
        }
    };
    for (span, text) in spans {
        for (k, segment) in text.split('\n').enumerate() {
            if k > 0 {
                lines.push(Vec::new());
                used = 0;
            }
            for token in split_keep_spaces(segment) {
                let tw = width(token);
                let space = token.chars().all(char::is_whitespace);
                if used + tw <= w {
                    if !(space && used == 0) {
                        push(&mut lines, *span, token);
                        used += tw;
                    }
                } else if space {
                    lines.push(Vec::new());
                    used = 0;
                } else if tw <= w {
                    trim_end(lines.last_mut().expect("a line"));
                    lines.push(Vec::new());
                    push(&mut lines, *span, token);
                    used = tw;
                } else {
                    for c in token.chars() {
                        let cw = i32::try_from(c.width().unwrap_or(0)).unwrap_or(0);
                        if used + cw > w {
                            lines.push(Vec::new());
                            used = 0;
                        }
                        push(&mut lines, *span, &c.to_string());
                        used += cw;
                    }
                }
            }
        }
    }
    for line in &mut lines {
        trim_end(line);
    }
    lines
}

fn trim_end(line: &mut Vec<Run>) {
    while let Some(run) = line.last_mut() {
        let trimmed = run.text.trim_end().len();
        run.text.truncate(trimmed);
        if run.text.is_empty() {
            line.pop();
        } else {
            break;
        }
    }
}

/// `"a  b c"` as `["a", "  ", "b", " ", "c"]`.
fn split_keep_spaces(text: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut start = 0;
    let mut in_space = None;
    for (i, c) in text.char_indices() {
        let space = c.is_whitespace();
        if in_space.is_some_and(|s| s != space) {
            out.push(&text[start..i]);
            start = i;
        }
        in_space = Some(space);
    }
    if start < text.len() {
        out.push(&text[start..]);
    }
    out
}

// --- placing ------------------------------------------------------------------------------

fn place(
    n: &Node,
    rect: Rect,
    clip: Rect,
    wrap: bool,
    in_table: bool,
    ctx: &mut Ctx<'_>,
) -> Placed {
    let id = *ctx.next_id;
    *ctx.next_id += 1;
    // Far outside any screen, a place is as good as the limit: positions stay within it however
    // deep the tree, so adding an offset to them can't overflow.
    let rect = Rect::new(
        sat(i64::from(rect.x)),
        sat(i64::from(rect.y)),
        rect.w.clamp(0, MAX_CELLS),
        rect.h.clamp(0, MAX_CELLS),
    );
    let clip = rect.intersect(clip);
    let (t, r, b, l) = frame(n);
    let inner = rect.shrink(t, r, b, l);
    let mut placed = Placed {
        id,
        rect,
        clip,
        lines: Vec::new(),
        children: Vec::new(),
        nearby: Vec::new(),
    };
    let content_clip = inner.intersect(clip);
    match &n.kind {
        Kind::None => {}
        Kind::Text(text) => placed.lines = text_lines(text, inner.w, wrap),
        Kind::Paragraph => {
            placed.lines = paragraph_lines(n, inner.w);
            // The spans are laid out as the paragraph's lines; they still get ids.
            for c in &n.children {
                skip_ids(c, ctx.next_id);
            }
        }
        Kind::El => {
            if let Some(c) = n.children.first() {
                let w = cross(c.width, natural_w(c), inner.w, cols);
                let wrap = wraps(c, n, in_table);
                let h = cross(c.height, natural_h(c, w, wrap, in_table), inner.h, rows);
                let x = inner.x + offset_x(c.align_x, inner.w - w);
                let y = inner.y + offset_y(c.align_y, inner.h - h);
                let child = place(c, Rect::new(x, y, w, h), content_clip, wrap, in_table, ctx);
                placed.children.push(child);
            }
        }
        Kind::Row => {
            let widths = main_sizes(n, inner.w, inner.h, true, in_table);
            let xs = main_positions(n, &widths, inner.x, inner.w, cols(n.spacing_x), true);
            for ((c, w), x) in n.children.iter().zip(widths).zip(xs) {
                let wrap = wraps(c, n, in_table);
                let h = cross(c.height, natural_h(c, w, wrap, in_table), inner.h, rows);
                let y = inner.y + offset_y(c.align_y, inner.h - h);
                let child = place(c, Rect::new(x, y, w, h), content_clip, wrap, in_table, ctx);
                placed.children.push(child);
            }
        }
        Kind::WrappedRow => {
            let (widths, lines) = wrapped_lines(n, inner.w);
            let (spacing_x, spacing_y) = (cols(n.spacing_x), rows(n.spacing_y));
            let mut y = inner.y;
            for line in lines {
                let h = line_height(n, line.clone(), &widths, in_table);
                let mut x = inner.x;
                for i in line {
                    let c = &n.children[i];
                    let w = widths[i];
                    let ch = item_height(c, n, w, in_table);
                    let cy = total([y, offset_y(c.align_y, h - ch)]);
                    let wrap = wraps(c, n, in_table);
                    let child = place(
                        c,
                        Rect::new(x, cy, w, ch),
                        content_clip,
                        wrap,
                        in_table,
                        ctx,
                    );
                    placed.children.push(child);
                    x = total([x, w, spacing_x]);
                }
                y = total([y, h, spacing_y]);
            }
        }
        Kind::Column => {
            // A scrolling column lays its children out at their full height and shows them
            // through its own.
            let avail = if n.scroll_y { MAX_CELLS } else { inner.h };
            let heights = if n.scroll_y {
                n.children
                    .iter()
                    .map(|c| {
                        let w = cross(c.width, natural_w(c), inner.w, cols);
                        match c.height.length {
                            Length::Px(px) => clamp(rows(px), c.height, rows),
                            _ => natural_h(c, w, wraps(c, n, in_table), in_table),
                        }
                    })
                    .collect()
            } else {
                main_sizes(n, avail, inner.w, false, in_table)
            };
            let ys = main_positions(n, &heights, inner.y, inner.h, rows(n.spacing_y), false);
            let mut children = Vec::new();
            for ((c, h), y) in n.children.iter().zip(heights).zip(ys) {
                let wrap = wraps(c, n, in_table);
                let w = cross(c.width, natural_w(c), inner.w, cols);
                let x = inner.x + offset_x(c.align_x, inner.w - w);
                children.push((c, Rect::new(x, y, w, h), wrap));
            }
            let shift = if n.scroll_y {
                scroll_offset(id, &children, inner, ctx.old, ctx.kept)
            } else {
                0
            };
            for (c, rect, wrap) in children {
                let rect = Rect::new(
                    rect.x,
                    sat(i64::from(rect.y) - i64::from(shift)),
                    rect.w,
                    rect.h,
                );
                let child = place(c, rect, content_clip, wrap, in_table, ctx);
                placed.children.push(child);
            }
        }
        Kind::Table(columns) => {
            if let Some((header_row, data_rows)) = n.children.split_first() {
                let col_widths = table_col_widths(n, columns, inner.w);
                let col_gap = cols(n.spacing_x);
                let mut col_xs = Vec::with_capacity(col_widths.len());
                let mut x = inner.x;
                for &cw in &col_widths {
                    col_xs.push(x);
                    x = total([x, cw, col_gap]);
                }
                // Header row stays pinned at inner.y.
                let header_h = table_row_height(header_row, &col_widths);
                let header_rect = Rect::new(inner.x, inner.y, inner.w, header_h);
                let header_placed = place_table_row(
                    header_row,
                    header_rect,
                    content_clip,
                    &col_xs,
                    &col_widths,
                    true,
                    ctx,
                );
                placed.children.push(header_placed);

                let row_gap = rows(n.spacing_y);
                let body_y = total([
                    inner.y,
                    header_h,
                    if data_rows.is_empty() { 0 } else { row_gap },
                ]);
                let body_rect = Rect::new(
                    inner.x,
                    body_y,
                    inner.w,
                    (inner.y + inner.h - body_y).max(0),
                );
                let body_clip = if n.scroll_y {
                    body_rect.intersect(content_clip)
                } else {
                    content_clip
                };
                let mut y = body_y;
                let mut body_rows = Vec::with_capacity(data_rows.len());
                for row in data_rows {
                    let rh = table_row_height(row, &col_widths);
                    body_rows.push((row, Rect::new(inner.x, y, inner.w, rh), false));
                    y = total([y, rh, row_gap]);
                }
                let shift = if n.scroll_y {
                    scroll_offset(id, &body_rows, body_rect, ctx.old, ctx.kept)
                } else {
                    0
                };
                for (row, rect, _) in body_rows {
                    let ry = sat(i64::from(rect.y) - i64::from(shift));
                    let row_rect = Rect::new(rect.x, ry, rect.w, rect.h);
                    let row_placed =
                        place_table_row(row, row_rect, body_clip, &col_xs, &col_widths, false, ctx);
                    placed.children.push(row_placed);
                }
            }
        }
    }
    place_nearby(&n.nearby, rect, clip, ctx, &mut placed.nearby);
    placed
}

/// Lays out nearby elements against the parent's scrolled border box `parent`, clipped to the
/// screen. When the parent itself is completely clipped out of sight, its nearby elements are
/// skipped (ids still advance so pre-order indexing matches `convert`).
fn place_nearby(
    nearby: &[Nearby],
    parent: Rect,
    parent_clip: Rect,
    ctx: &mut Ctx<'_>,
    out: &mut Vec<(Placement, Placed)>,
) {
    let screen = ctx.screen;
    for nb in nearby {
        if parent_clip.is_empty() {
            skip_ids(&nb.node, ctx.next_id);
            continue;
        }
        let c = &nb.node;
        let nb_rect = match nb.placement {
            Placement::BehindContent | Placement::InFront => {
                let w = cross(c.width, natural_w(c), parent.w, cols);
                let h = cross(c.height, natural_h(c, w, false, false), parent.h, rows);
                let x = total([parent.x, offset_x(c.align_x, parent.w - w)]);
                let y = total([parent.y, offset_y(c.align_y, parent.h - h)]);
                Rect::new(x, y, w, h)
            }
            Placement::Above | Placement::Below => {
                let w = match c.width.length {
                    Length::Fill(_) => clamp(parent.w, c.width, cols),
                    Length::Px(px) => clamp(cols(px), c.width, cols),
                    Length::Shrink => clamp(natural_w(c).min(screen.w), c.width, cols),
                };
                let avail_h = match nb.placement {
                    Placement::Above => sat(i64::from(parent.y) - i64::from(screen.y)).max(0),
                    Placement::Below => sat(i64::from(screen.y) + i64::from(screen.h)
                        - i64::from(parent.y)
                        - i64::from(parent.h))
                    .max(0),
                    _ => unreachable!(),
                };
                let h = cross(c.height, natural_h(c, w, false, false), avail_h, rows);
                let x = total([parent.x, offset_x_signed(c.align_x, parent.w - w)]);
                let y = match nb.placement {
                    Placement::Above => sat(i64::from(parent.y) - i64::from(h)),
                    Placement::Below => total([parent.y, parent.h]),
                    _ => unreachable!(),
                };
                Rect::new(x, y, w, h)
            }
            Placement::OnLeft | Placement::OnRight => {
                let avail_w = match nb.placement {
                    Placement::OnLeft => sat(i64::from(parent.x) - i64::from(screen.x)).max(0),
                    Placement::OnRight => sat(i64::from(screen.x) + i64::from(screen.w)
                        - i64::from(parent.x)
                        - i64::from(parent.w))
                    .max(0),
                    _ => unreachable!(),
                };
                let w = match c.width.length {
                    Length::Fill(_) => clamp(avail_w, c.width, cols),
                    Length::Px(px) => clamp(cols(px), c.width, cols),
                    Length::Shrink => clamp(natural_w(c).min(screen.w), c.width, cols),
                };
                let h = match c.height.length {
                    Length::Fill(_) => clamp(parent.h, c.height, rows),
                    Length::Px(px) => clamp(rows(px), c.height, rows),
                    Length::Shrink => {
                        clamp(natural_h(c, w, false, false).min(screen.h), c.height, rows)
                    }
                };
                let x = match nb.placement {
                    Placement::OnLeft => sat(i64::from(parent.x) - i64::from(w)),
                    Placement::OnRight => total([parent.x, parent.w]),
                    _ => unreachable!(),
                };
                let y = total([parent.y, offset_y_signed(c.align_y, parent.h - h)]);
                Rect::new(x, y, w, h)
            }
        };
        let placed_nb = place(c, nb_rect, screen, false, false, ctx);
        out.push((nb.placement, placed_nb));
    }
}

fn offset_x_signed(align: AlignX, free: i32) -> i32 {
    match align {
        AlignX::Left => 0,
        AlignX::Center => free / 2,
        AlignX::Right => free,
    }
}

fn offset_y_signed(align: AlignY, free: i32) -> i32 {
    match align {
        AlignY::Top => 0,
        AlignY::Center => free / 2,
        AlignY::Bottom => free,
    }
}

fn place_table_row(
    row: &Node,
    rect: Rect,
    clip: Rect,
    col_xs: &[i32],
    col_widths: &[i32],
    is_header: bool,
    ctx: &mut Ctx<'_>,
) -> Placed {
    let row_id = *ctx.next_id;
    *ctx.next_id += 1;
    let rect = Rect::new(
        sat(i64::from(rect.x)),
        sat(i64::from(rect.y)),
        rect.w.clamp(0, MAX_CELLS),
        rect.h.clamp(0, MAX_CELLS),
    );
    let row_clip = rect.intersect(clip);
    let mut row_placed = Placed {
        id: row_id,
        rect,
        clip: row_clip,
        lines: Vec::new(),
        children: Vec::new(),
        nearby: Vec::new(),
    };
    for (j, cell) in row.children.iter().enumerate() {
        let (Some(&cx_slot), Some(&cw_slot)) = (col_xs.get(j), col_widths.get(j)) else {
            skip_ids(cell, ctx.next_id);
            continue;
        };
        let slot = Rect::new(cx_slot, rect.y, cw_slot, rect.h);
        let cell_clip = slot.intersect(row_clip);
        let cell_rect = if is_header {
            slot
        } else {
            let cw = cross(cell.width, natural_w(cell), slot.w, cols);
            let ch = cross(cell.height, natural_h(cell, cw, false, true), slot.h, rows);
            let cx = slot.x + offset_x(cell.align_x, slot.w - cw);
            let cy = slot.y + offset_y(cell.align_y, slot.h - ch);
            Rect::new(cx, cy, cw, ch)
        };
        let placed_cell = place(cell, cell_rect, cell_clip, false, true, ctx);
        row_placed.children.push(placed_cell);
    }
    place_nearby(&row.nearby, rect, row_clip, ctx, &mut row_placed.nearby);
    row_placed
}

fn skip_ids(n: &Node, next_id: &mut usize) {
    *next_id += 1;
    for c in &n.children {
        skip_ids(c, next_id);
    }
    for nb in &n.nearby {
        skip_ids(&nb.node, next_id);
    }
}

/// The offset of a scrolling column: last frame's, moved just enough to show the child that
/// holds an `in_view` node, within what the content allows.
fn scroll_offset(
    id: usize,
    children: &[(&Node, Rect, bool)],
    inner: Rect,
    old: &Scroll,
    kept: &mut Scroll,
) -> i32 {
    let bottom = children.last().map_or(inner.y, |(_, r, _)| r.y + r.h);
    let content = bottom - inner.y;
    let most = (content - inner.h).max(0);
    let mut offset = old.get(&id).copied().unwrap_or(0).clamp(0, most);
    if let Some((_, r, _)) = children.iter().find(|(c, _, _)| holds_in_view(c)) {
        let top = r.y - inner.y;
        if top < offset {
            offset = top;
        } else if top + r.h > offset + inner.h {
            offset = top + r.h - inner.h;
        }
    }
    let offset = offset.clamp(0, most);
    kept.insert(id, offset);
    offset
}

fn holds_in_view(n: &Node) -> bool {
    n.in_view || n.children.iter().any(holds_in_view)
}

fn offset_x(align: AlignX, free: i32) -> i32 {
    match align {
        AlignX::Left => 0,
        AlignX::Center => free.max(0) / 2,
        AlignX::Right => free.max(0),
    }
}

fn offset_y(align: AlignY, free: i32) -> i32 {
    match align {
        AlignY::Top => 0,
        AlignY::Center => free.max(0) / 2,
        AlignY::Bottom => free.max(0),
    }
}

/// Where each child starts along the main axis. With space left over, children aligned to the
/// start pack at the start, those aligned to the end at the end, and centred ones in the
/// middle of the space between.
fn main_positions(
    n: &Node,
    sizes: &[i32],
    start: i32,
    avail: i32,
    spacing: i32,
    horizontal: bool,
) -> Vec<i32> {
    let group = |c: &Node| -> u8 {
        if horizontal {
            match c.align_x {
                AlignX::Left => 0,
                AlignX::Center => 1,
                AlignX::Right => 2,
            }
        } else {
            match c.align_y {
                AlignY::Top => 0,
                AlignY::Center => 1,
                AlignY::Bottom => 2,
            }
        }
    };
    let used = total(sizes.iter().copied().chain([gaps(sizes.len(), spacing)]));
    let free = (avail - used).max(0);
    let groups: Vec<u8> = n.children.iter().map(group).collect();
    let len = |g: u8| -> i32 {
        let members: Vec<i32> = sizes
            .iter()
            .zip(&groups)
            .filter(|(_, k)| **k == g)
            .map(|(s, _)| *s)
            .collect();
        total(
            members
                .iter()
                .copied()
                .chain([gaps(members.len(), spacing)]),
        )
    };
    let (start_len, centre_len) = (len(0), len(1));
    // Children keep their order; the free space goes before the centre group and before the
    // end group.
    let before_centre = if centre_len > 0 {
        let ideal = (avail - centre_len) / 2 - start_len;
        ideal.clamp(0, free)
    } else {
        0
    };
    let before_end = free - before_centre;
    let mut pos = start;
    let mut out = Vec::with_capacity(sizes.len());
    let mut seen = [false; 3];
    for (size, g) in sizes.iter().zip(&groups) {
        if *g == 1 && !seen[1] {
            pos = total([pos, before_centre]);
        }
        if *g == 2 && !seen[2] {
            pos = total([pos, before_end]);
        }
        seen[usize::from(*g)] = true;
        out.push(pos);
        pos = total([pos, *size, spacing]);
    }
    out
}

#[cfg(test)]
mod tests;
