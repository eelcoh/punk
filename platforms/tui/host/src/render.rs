//! Drawing a frame: the tree becomes a layout tree (`punk-ui-layout`, the rules of ADR 0027),
//! which places every node in cells, and the host draws the cells with ratatui.

use std::collections::HashMap;

use ambit_tui::style::{Color, Modifier, Style};
use ambit_tui::{Buffer, Rect};
use punk_ui_layout as layout;

use crate::frame::{Frame, Kind, Node, tag};

/// What a node of the layout tree draws: which node of the frame, and which part of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Part {
    /// The node itself.
    Whole,
    /// The row or column of an input and its label.
    Wrapper,
    /// The line of a text input.
    Field,
    /// The box of a checkbox.
    Icon,
}

#[derive(Debug, Clone, Copy)]
pub struct Role {
    pub node: usize,
    pub part: Part,
}

/// Where the text input with focus has its cursor: a char index into its text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Focus {
    pub node: Option<usize>,
    pub cursor: usize,
}

/// The frame as a layout tree, with the role of every layout node by its pre-order id.
pub fn tree(frame: &Frame) -> (layout::Node, Vec<Role>) {
    let mut roles = Vec::new();
    let root = convert(frame, 0, &mut roles);
    (root, roles)
}

fn convert(frame: &Frame, at: usize, roles: &mut Vec<Role>) -> layout::Node {
    let node = &frame.nodes[at];
    let role = |part| Role { node: at, part };
    match node.kind {
        Kind::TextInput => {
            let label = node.attr(tag::LABEL).map_or(3, |a| a.a);
            if label == 3 {
                roles.push(role(Part::Field));
                let mut field = field_node(node, false);
                styled(&mut field, node);
                return field;
            }
            roles.push(role(Part::Wrapper));
            let mut wrapper = wrapper_node(node, label);
            // As in elm-ui, a text input fills the width unless it is given one.
            if !node.has(tag::WIDTH) {
                wrapper.width = layout::Size::new(layout::Length::Fill(1));
            }
            let mut label_node = node.children.first().map(|&c| convert(frame, c, roles));
            roles.push(role(Part::Field));
            let mut field = field_node(node, wrapper.width.length == layout::Length::Shrink);
            boxed(&mut field, node);
            if wrapper.width.length != layout::Length::Shrink {
                field.width = layout::Size::new(layout::Length::Fill(1));
            }
            wrapper.children = order(label, label_node.take(), field, roles, at);
            wrapper
        }
        Kind::Checkbox => {
            let label = node.attr(tag::LABEL).map_or(3, |a| a.a);
            if label == 3 {
                roles.push(role(Part::Icon));
                let mut icon = layout::Node::new(layout::Kind::El, Vec::new());
                styled(&mut icon, node);
                if let Some(&c) = node.children.get(1) {
                    icon.children.push(convert(frame, c, roles));
                }
                return icon;
            }
            roles.push(role(Part::Wrapper));
            let mut wrapper = wrapper_node(node, label);
            let label_node = node.children.first().map(|&c| convert(frame, c, roles));
            roles.push(role(Part::Icon));
            let mut icon = layout::Node::new(layout::Kind::El, Vec::new());
            if let Some(&c) = node.children.get(1) {
                icon.children.push(convert(frame, c, roles));
            }
            // The icon comes first for a label on the right.
            wrapper.children = order(label, label_node, icon, roles, at);
            wrapper
        }
        Kind::Table => {
            roles.push(role(Part::Whole));
            let columns = node
                .children
                .first()
                .map(|&hdr| {
                    frame.nodes[hdr]
                        .children
                        .iter()
                        .map(|&cell| {
                            frame.nodes[cell]
                                .attr(tag::WIDTH)
                                .map(size)
                                .unwrap_or_default()
                        })
                        .collect()
                })
                .unwrap_or_default();
            let mut out = layout::Node::new(layout::Kind::Table(columns), Vec::new());
            styled(&mut out, node);
            out.children = node
                .children
                .iter()
                .map(|&c| convert(frame, c, roles))
                .collect();
            out
        }
        _ => {
            roles.push(role(Part::Whole));
            let kind = match node.kind {
                Kind::None => layout::Kind::None,
                Kind::Row => layout::Kind::Row,
                Kind::Column => layout::Kind::Column,
                Kind::Paragraph => layout::Kind::Paragraph,
                Kind::Text => layout::Kind::Text(node.text.clone()),
                _ => layout::Kind::El,
            };
            let mut out = layout::Node::new(kind, Vec::new());
            styled(&mut out, node);
            out.children = node
                .children
                .iter()
                .map(|&c| convert(frame, c, roles))
                .collect();
            out
        }
    }
}

/// The label and the input in the order the label's place asks for. Pre-order ids were given
/// as the frame has them (label first), so a label on the right moves after its input in the
/// roles too: the ids follow the layout tree, which is what `layout` counts.
fn order(
    label: i64,
    label_node: Option<layout::Node>,
    input: layout::Node,
    roles: &mut [Role],
    _at: usize,
) -> Vec<layout::Node> {
    let Some(label_node) = label_node else {
        return vec![input];
    };
    if label == 1 {
        // The ids of the label's subtree and the input's (one node, or the icon and its child)
        // swap places.
        let label_len = count(&label_node);
        let input_len = count(&input);
        let end = roles.len();
        let start = end - label_len - input_len;
        roles[start..end].rotate_left(label_len);
        vec![input, label_node]
    } else {
        vec![label_node, input]
    }
}

fn count(node: &layout::Node) -> usize {
    1 + node.children.iter().map(count).sum::<usize>()
}

fn wrapper_node(node: &Node, label: i64) -> layout::Node {
    let kind = if label == 2 {
        layout::Kind::Column
    } else {
        layout::Kind::Row
    };
    let mut wrapper = layout::Node::new(kind, Vec::new());
    sized(&mut wrapper, node);
    if !node.has(tag::SPACING) {
        // One column between a label and its input, as the ADR's example draws it.
        wrapper.spacing_x = 8;
    }
    wrapper
}

/// The line of a text input: one row, as wide as the space it gets (20 columns when it is
/// asked to shrink; without a width it fills, as in elm-ui).
fn field_node(node: &Node, shrink: bool) -> layout::Node {
    let mut field = layout::Node::new(layout::Kind::El, Vec::new());
    field.width = layout::Size::new(if shrink {
        layout::Length::Px(160)
    } else {
        layout::Length::Fill(1)
    });
    field.height = layout::Size::new(layout::Length::Px(16));
    if let Some(a) = node.attr(tag::WIDTH)
        && !shrink
    {
        field.width = size(a);
    }
    field
}

/// Size, space, alignment, border and scrolling from the node's attributes.
fn styled(out: &mut layout::Node, node: &Node) {
    sized(out, node);
    boxed(out, node);
}

fn sized(out: &mut layout::Node, node: &Node) {
    for a in &node.attrs {
        match a.tag {
            tag::WIDTH => out.width = size(a),
            tag::HEIGHT => out.height = size(a),
            tag::SPACING => {
                out.spacing_x = px(a.a);
                out.spacing_y = px(a.b);
            }
            tag::ALIGN_X => {
                out.align_x = match a.a {
                    1 => layout::AlignX::Center,
                    2 => layout::AlignX::Right,
                    _ => layout::AlignX::Left,
                }
            }
            tag::ALIGN_Y => {
                out.align_y = match a.a {
                    1 => layout::AlignY::Center,
                    2 => layout::AlignY::Bottom,
                    _ => layout::AlignY::Top,
                }
            }
            tag::SCROLL_Y => out.scroll_y = true,
            tag::IN_VIEW => out.in_view = true,
            _ => {}
        }
    }
}

fn boxed(out: &mut layout::Node, node: &Node) {
    for a in &node.attrs {
        match a.tag {
            tag::PADDING => {
                out.padding = layout::Edges {
                    top: px(a.a >> 21),
                    right: px(a.a & 0x1F_FFFF),
                    bottom: px(a.b >> 21),
                    left: px(a.b & 0x1F_FFFF),
                }
            }
            tag::BORDER_WIDTH => out.border = a.a >= 1,
            _ => {}
        }
    }
}

fn px(n: i64) -> u32 {
    u32::try_from(n.clamp(0, 1_048_576)).unwrap_or(0)
}

fn size(a: &crate::frame::Attr) -> layout::Size {
    let length = match a.a {
        1 => layout::Length::Fill(u16::try_from(a.b.clamp(1, 65_535)).unwrap_or(1)),
        2 => layout::Length::Px(px(a.b)),
        _ => layout::Length::Shrink,
    };
    let mut bounds = a.text.split(',').map(|n| n.parse::<i64>().unwrap_or(0));
    let min = bounds.next().unwrap_or(0);
    let max = bounds.next().unwrap_or(0);
    layout::Size {
        length,
        min: (min > 0).then(|| px(min)),
        max: (max > 0).then(|| px(max)),
    }
}

/// Draws the frame in `area`, keeping scroll offsets in `scroll` between frames.
/// Draws the frame, and gives where each element with an `Element.id` ended up.
pub fn draw(
    frame: &Frame,
    focus: Focus,
    area: Rect,
    buf: &mut Buffer,
    scroll: &mut layout::Scroll,
) -> HashMap<String, layout::Rect> {
    if let Some(error) = &frame.error {
        let line = format!("punk: the view can't be drawn: {error}");
        buf.set_stringn(
            area.x,
            area.y,
            line,
            usize::from(area.width),
            Style::default().fg(Color::Red),
        );
        return HashMap::new();
    }
    if frame.nodes.is_empty() {
        return HashMap::new();
    }
    let (root, roles) = tree(frame);
    let screen = layout::Rect::new(
        i32::from(area.x),
        i32::from(area.y),
        i32::from(area.width),
        i32::from(area.height),
    );
    let placed = layout::layout(&root, screen, scroll);
    let mut nodes: HashMap<usize, &layout::Node> = HashMap::new();
    index(&root, &mut 0, &mut nodes);
    let painter = Painter {
        frame,
        roles: &roles,
        nodes: &nodes,
        focus,
    };
    painter.paint(&placed, Style::default(), buf);
    let mut rects = HashMap::new();
    ids(frame, &roles, &placed, &mut rects);
    rects
}

/// The rects of the elements with an id: of the outermost layout node an element became (the
/// wrapper of a labelled input).
fn ids(
    frame: &Frame,
    roles: &[Role],
    placed: &layout::Placed,
    out: &mut HashMap<String, layout::Rect>,
) {
    if let Some(role) = roles.get(placed.id)
        && let Some(id) = frame.nodes.get(role.node).and_then(|n| n.id())
    {
        out.entry(id.to_string()).or_insert(placed.rect);
    }
    for child in &placed.children {
        ids(frame, roles, child, out);
    }
}

fn index<'a>(node: &'a layout::Node, next: &mut usize, out: &mut HashMap<usize, &'a layout::Node>) {
    out.insert(*next, node);
    *next += 1;
    for c in &node.children {
        index(c, next, out);
    }
}

struct Painter<'a> {
    frame: &'a Frame,
    roles: &'a [Role],
    nodes: &'a HashMap<usize, &'a layout::Node>,
    focus: Focus,
}

impl Painter<'_> {
    fn paint(&self, placed: &layout::Placed, inherited: Style, buf: &mut Buffer) {
        let Some(role) = self.roles.get(placed.id).copied() else {
            return;
        };
        let node = &self.frame.nodes[role.node];
        let style =
            if role.part == Part::Wrapper || role.part == Part::Whole || role.part == Part::Field {
                font(inherited, node)
            } else {
                inherited
            };
        let clip = placed.clip;
        if let Some(bg) = node.attr(tag::BACKGROUND)
            && role.part != Part::Wrapper
        {
            fill(buf, clip, Style::default().bg(rgb(bg.a)));
        }
        let lnode = self.nodes.get(&placed.id).copied();
        if lnode.is_some_and(|n| n.border) {
            border(buf, placed.rect, clip, node, style);
        }
        let content = lnode.map_or(placed.rect, |n| content_rect(placed.rect, n));
        match role.part {
            Part::Field => self.field(node, role.node, content, clip, style, buf),
            _ => {
                for (i, line) in placed.lines.iter().enumerate() {
                    let y = content.y + i as i32;
                    let w = line.iter().map(|r| layout::width(&r.text)).sum::<i32>();
                    let mut x = content.x
                        + match node.attr(tag::TEXT_ALIGN).map(|a| a.a) {
                            Some(1) => (content.w - w).max(0) / 2,
                            Some(2) => (content.w - w).max(0),
                            _ => 0,
                        };
                    for run in line {
                        let run_style = match (node.kind, node.children.get(run.span)) {
                            (Kind::Paragraph, Some(&c)) => font(style, &self.frame.nodes[c]),
                            _ => style,
                        };
                        put(buf, x, y, &run.text, clip, run_style);
                        x += layout::width(&run.text);
                    }
                }
            }
        }
        for child in &placed.children {
            self.paint(child, style, buf);
        }
        // The element with focus is drawn reversed (a text input shows its cursor instead).
        if self.focus.node == Some(role.node)
            && matches!(role.part, Part::Whole | Part::Icon)
            && !(role.part == Part::Whole && node.kind == Kind::Checkbox)
        {
            buf.set_style(
                to_area(clip),
                Style::default().add_modifier(Modifier::REVERSED),
            );
        }
    }

    fn field(
        &self,
        node: &Node,
        at: usize,
        content: layout::Rect,
        clip: layout::Rect,
        style: Style,
        buf: &mut Buffer,
    ) {
        let focused = self.focus.node == Some(at);
        let chars: Vec<char> = node.text.chars().collect();
        if chars.is_empty() && !focused {
            let shown = placeholder(self.frame, node);
            put(
                buf,
                content.x,
                content.y,
                &layout::truncate(&shown, content.w),
                clip,
                style.add_modifier(Modifier::DIM),
            );
            return;
        }
        let cursor = self.focus.cursor.min(chars.len());
        // Scroll the line so that the cursor stays in sight.
        let w = content.w.max(1);
        let mut start = 0;
        while layout::width(&chars[start..cursor].iter().collect::<String>()) >= w && start < cursor
        {
            start += 1;
        }
        let visible: String = chars[start..].iter().collect();
        put(buf, content.x, content.y, &visible, clip, style);
        if focused {
            let x = content.x + layout::width(&chars[start..cursor].iter().collect::<String>());
            let cell = layout::Rect::new(x, content.y, 1, 1).intersect(clip);
            if !cell.is_empty() {
                if cursor == chars.len() {
                    put(buf, x, content.y, " ", clip, style);
                }
                buf.set_style(
                    to_area(cell),
                    Style::default().add_modifier(Modifier::REVERSED),
                );
            }
        }
    }
}

/// The text a placeholder shows: the texts inside it.
fn placeholder(frame: &Frame, node: &Node) -> String {
    let Some(&p) = node.children.get(1) else {
        return String::new();
    };
    let mut out = String::new();
    let mut stack = vec![p];
    while let Some(i) = stack.pop() {
        let n = &frame.nodes[i];
        if n.kind == Kind::Text {
            out.push_str(&n.text);
        }
        stack.extend(n.children.iter().rev());
    }
    out
}

fn content_rect(rect: layout::Rect, node: &layout::Node) -> layout::Rect {
    let b = i32::from(node.border);
    let top = b + layout::rows(node.padding.top);
    let bottom = b + layout::rows(node.padding.bottom);
    let left = b + layout::cols(node.padding.left);
    let right = b + layout::cols(node.padding.right);
    layout::Rect::new(
        rect.x + left,
        rect.y + top,
        (rect.w - left - right).max(0),
        (rect.h - top - bottom).max(0),
    )
}

fn font(base: Style, node: &Node) -> Style {
    let mut style = base;
    for a in &node.attrs {
        style = match a.tag {
            tag::BOLD => style.add_modifier(Modifier::BOLD),
            tag::ITALIC => style.add_modifier(Modifier::ITALIC),
            tag::UNDERLINE => style.add_modifier(Modifier::UNDERLINED),
            tag::STRIKE => style.add_modifier(Modifier::CROSSED_OUT),
            tag::FONT_COLOR => style.fg(rgb(a.a)),
            tag::BACKGROUND => style.bg(rgb(a.a)),
            _ => style,
        };
    }
    style
}

fn rgb(value: i64) -> Color {
    let v = value.clamp(0, 0xFF_FFFF) as u32;
    Color::Rgb((v >> 16) as u8, (v >> 8) as u8, v as u8)
}

fn border(buf: &mut Buffer, rect: layout::Rect, clip: layout::Rect, node: &Node, style: Style) {
    if rect.w < 2 || rect.h < 2 {
        return;
    }
    let style = match node.attr(tag::BORDER_COLOR) {
        Some(c) => style.fg(rgb(c.a)),
        None => style,
    };
    let rounded = node.attr(tag::ROUNDED).is_some_and(|a| a.a > 0);
    let (tl, tr, bl, br) = if rounded {
        ("╭", "╮", "╰", "╯")
    } else {
        ("┌", "┐", "└", "┘")
    };
    let (x0, y0) = (rect.x, rect.y);
    let (x1, y1) = (rect.x + rect.w - 1, rect.y + rect.h - 1);
    for x in x0 + 1..x1 {
        put(buf, x, y0, "─", clip, style);
        put(buf, x, y1, "─", clip, style);
    }
    for y in y0 + 1..y1 {
        put(buf, x0, y, "│", clip, style);
        put(buf, x1, y, "│", clip, style);
    }
    put(buf, x0, y0, tl, clip, style);
    put(buf, x1, y0, tr, clip, style);
    put(buf, x0, y1, bl, clip, style);
    put(buf, x1, y1, br, clip, style);
    if let Some(title) = node.attr(tag::TITLE) {
        let title = layout::truncate(&one_line(&title.text), rect.w - 2);
        put(buf, x0 + 1, y0, &title, clip, style);
    }
}

fn one_line(text: &str) -> String {
    text.chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect()
}

/// Writes text at (x, y), only the cells inside `clip`.
fn put(buf: &mut Buffer, x: i32, y: i32, text: &str, clip: layout::Rect, style: Style) {
    if y < clip.y || y >= clip.y + clip.h {
        return;
    }
    let mut at = x;
    for c in one_line(text).chars() {
        let w = i32::try_from(unicode_width(c)).unwrap_or(1);
        if w == 0 {
            continue;
        }
        if at >= clip.x
            && at + w <= clip.x + clip.w
            && let (Ok(cx), Ok(cy)) = (u16::try_from(at), u16::try_from(y))
            && let Some(cell) = buf.cell_mut((cx, cy))
        {
            cell.set_char(c);
            cell.set_style(style);
            // The cell after a wide character is covered by it.
            if w == 2
                && let Some(next) = buf.cell_mut((cx.saturating_add(1), cy))
            {
                next.set_symbol("");
            }
        }
        at += w;
    }
}

fn unicode_width(c: char) -> usize {
    layout::width(c.encode_utf8(&mut [0; 4])).max(0) as usize
}

fn fill(buf: &mut Buffer, clip: layout::Rect, style: Style) {
    if !clip.is_empty() {
        buf.set_style(to_area(clip), style);
    }
}

fn to_area(r: layout::Rect) -> Rect {
    let x = u16::try_from(r.x.max(0)).unwrap_or(u16::MAX);
    let y = u16::try_from(r.y.max(0)).unwrap_or(u16::MAX);
    Rect::new(
        x,
        y,
        u16::try_from(r.w.max(0)).unwrap_or(0),
        u16::try_from(r.h.max(0)).unwrap_or(0),
    )
}
