//! Drawing a frame: the tree becomes a layout tree (`punk-ui-layout`, the rules of ADR 0027),
//! which places every node in cells, and the host draws the cells with ratatui.

use std::collections::HashMap;

use ambit_tui::style::{Color, Modifier, Style};
use ambit_tui::{Buffer, Rect};
use punk_ui_layout as layout;

use crate::frame::{Attr, Frame, Kind, Node, tag};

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
    /// The options of a radio group.
    Options,
    /// The marker of a radio option.
    Marker,
}

#[derive(Debug, Clone, Copy)]
pub struct Role {
    pub node: usize,
    pub part: Part,
}

/// The element with focus, and where in it: a char index into the text of a text input, or
/// which option of a radio group.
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
                field.nearby = convert_nearby(frame, node, roles);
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
            wrapper.nearby = convert_nearby(frame, node, roles);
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
                icon.nearby = convert_nearby(frame, node, roles);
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
            wrapper.nearby = convert_nearby(frame, node, roles);
            wrapper
        }
        Kind::RadioGroup => {
            let label = node.attr(tag::LABEL).map_or(3, |a| a.a);
            let across = node.attr(tag::RADIO).is_some_and(|a| a.b == 1);
            roles.push(role(Part::Wrapper));
            let mut wrapper = wrapper_node(node, label);
            // The spacing is that between the options, as in elm-ui.
            (wrapper.spacing_x, wrapper.spacing_y) = (8, 0);
            let label_node = node
                .children
                .first()
                .filter(|_| label != 3)
                .map(|&c| convert(frame, c, roles));
            roles.push(role(Part::Options));
            let mut options = layout::Node::new(
                if across {
                    layout::Kind::Row
                } else {
                    layout::Kind::Column
                },
                Vec::new(),
            );
            boxed(&mut options, node);
            // Beside each other, a marker must not touch the option before it.
            options.spacing_x = if across { 16 } else { 0 };
            if let Some(a) = node.attr(tag::SPACING) {
                (options.spacing_x, options.spacing_y) = (px(a.a), px(a.b));
            }
            if wrapper.width.length != layout::Length::Shrink {
                options.width = layout::Size::new(layout::Length::Fill(1));
            }
            options.children = node
                .options()
                .iter()
                .map(|&c| convert(frame, c, roles))
                .collect();
            wrapper.children = order(label, label_node, options, roles, at);
            wrapper.nearby = convert_nearby(frame, node, roles);
            wrapper
        }
        Kind::RadioOption => {
            roles.push(role(Part::Whole));
            roles.push(role(Part::Marker));
            let chosen = node.parent.is_some_and(|p| {
                let group = &frame.nodes[p];
                group.attr(tag::RADIO).is_some_and(|a| a.a >= 0)
                    && group.options().get(group.entry()) == Some(&at)
            });
            let marker = if chosen { "(*)" } else { "( )" };
            let mut out = layout::Node::new(layout::Kind::Row, Vec::new());
            out.spacing_x = 8;
            out.children = vec![layout::Node::new(
                layout::Kind::Text(marker.to_string()),
                Vec::new(),
            )];
            out.children
                .extend(node.children.iter().map(|&c| convert(frame, c, roles)));
            out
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
            out.nearby = convert_nearby(frame, node, roles);
            out
        }
        Kind::Image => {
            // The terminal draws an image's description, or nothing for a decorative one.
            roles.push(role(Part::Whole));
            let description = node.attr(tag::DESCRIPTION).map_or("", |a| a.text.as_str());
            let kind = if description.is_empty() {
                layout::Kind::None
            } else {
                layout::Kind::Text(description.to_string())
            };
            let mut out = layout::Node::new(kind, Vec::new());
            styled(&mut out, node);
            out.nearby = convert_nearby(frame, node, roles);
            out
        }
        _ => {
            roles.push(role(Part::Whole));
            let kind = match node.kind {
                Kind::None => layout::Kind::None,
                Kind::Row => layout::Kind::Row,
                Kind::WrappedRow => layout::Kind::WrappedRow,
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
            if let Some(marker) = node.marker() {
                mark(&mut out, marker, in_paragraph(frame, at));
            }
            out.nearby = convert_nearby(frame, node, roles);
            out
        }
    }
}

/// Makes room for a marker before the label: more padding on its left, where `Painter::paint`
/// draws it. In a paragraph the element is only its text, so the marker goes into that.
fn mark(out: &mut layout::Node, marker: &str, inline: bool) {
    if inline {
        if let Some(text) = first_text(out) {
            text.insert_str(0, marker);
        }
        return;
    }
    let cells = layout::cols(out.padding.left) + layout::width(marker);
    out.padding.left = u32::try_from(cells).unwrap_or(0).saturating_mul(8);
    // A label that draws nothing (a decorative image) still leaves a line for the marker.
    let edges = layout::rows(out.padding.top)
        + layout::rows(out.padding.bottom)
        + i32::from(out.border.top)
        + i32::from(out.border.bottom);
    let line = u32::try_from(edges + 1).unwrap_or(1).saturating_mul(16);
    if !matches!(out.height.length, layout::Length::Px(_)) {
        out.height.min = Some(out.height.min.map_or(line, |m| m.max(line)));
    }
}

fn first_text(node: &mut layout::Node) -> Option<&mut String> {
    match &mut node.kind {
        layout::Kind::Text(text) => Some(text),
        _ => node.children.iter_mut().find_map(first_text),
    }
}

/// Whether the node is drawn as a part of a paragraph's lines. What is nearby such a node has a
/// place of its own.
fn in_paragraph(frame: &Frame, at: usize) -> bool {
    frame
        .ancestry(at)
        .iter()
        .skip(1)
        .map(|&p| frame.nodes[p].kind)
        .take_while(|&k| k != Kind::Nearby)
        .any(|k| k == Kind::Paragraph)
}

fn convert_nearby(frame: &Frame, node: &Node, roles: &mut Vec<Role>) -> Vec<layout::Nearby> {
    node.nearby
        .iter()
        .filter_map(|&(placement, wrapper)| {
            let child = *frame.nodes.get(wrapper)?.children.first()?;
            let placement = match placement {
                crate::frame::Placement::BehindContent => layout::Placement::BehindContent,
                crate::frame::Placement::InFront => layout::Placement::InFront,
                crate::frame::Placement::Above => layout::Placement::Above,
                crate::frame::Placement::Below => layout::Placement::Below,
                crate::frame::Placement::OnLeft => layout::Placement::OnLeft,
                crate::frame::Placement::OnRight => layout::Placement::OnRight,
            };
            Some(layout::Nearby {
                placement,
                node: convert(frame, child, roles),
            })
        })
        .collect()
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
        + node.nearby.iter().map(|n| count(&n.node)).sum::<usize>()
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
    // A line, or as many as the text has over several lines.
    let lines = if node.attr(tag::INPUT).is_some_and(|a| a.a == 1) {
        node.text.split('\n').count()
    } else {
        1
    };
    field.height = layout::Size::new(layout::Length::Px(
        16 * u32::try_from(lines)
            .unwrap_or(u32::MAX / 16)
            .min(u32::MAX / 16),
    ));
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
            tag::BORDER_WIDTH => {
                out.border = if a.a >= 1 {
                    layout::Sides::ALL
                } else {
                    layout::Sides::NONE
                }
            }
            tag::BORDER_EACH => {
                out.border = layout::Sides {
                    top: a.a >> 21 >= 1,
                    right: a.a & 0x1F_FFFF >= 1,
                    bottom: a.b >> 21 >= 1,
                    left: a.b & 0x1F_FFFF >= 1,
                }
            }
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
    painter.paint(&placed, Style::default(), false, buf);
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
    for (_, child) in &placed.nearby {
        ids(frame, roles, child, out);
    }
}

fn index<'a>(node: &'a layout::Node, next: &mut usize, out: &mut HashMap<usize, &'a layout::Node>) {
    out.insert(*next, node);
    *next += 1;
    for c in &node.children {
        index(c, next, out);
    }
    for n in &node.nearby {
        index(&n.node, next, out);
    }
}

struct Painter<'a> {
    frame: &'a Frame,
    roles: &'a [Role],
    nodes: &'a HashMap<usize, &'a layout::Node>,
    focus: Focus,
}

impl Painter<'_> {
    fn paint(&self, placed: &layout::Placed, inherited: Style, in_overlay: bool, buf: &mut Buffer) {
        let Some(role) = self.roles.get(placed.id).copied() else {
            return;
        };
        let node = &self.frame.nodes[role.node];
        // `Element.focused`: its decorations apply while the node or something in it has focus.
        let focus_within = node.states.iter().any(|(s, _)| *s == 2)
            && self
                .focus
                .node
                .is_some_and(|f| self.frame.ancestry(f).contains(&role.node));
        let attrs = looks(node, focus_within);
        let style =
            if role.part == Part::Wrapper || role.part == Part::Whole || role.part == Part::Field {
                font(inherited, &attrs)
            } else {
                inherited
            };
        let marker_style = style;
        // A link's label is underlined in the terminal, where it has no pointer to show it.
        let style = if node.kind == Kind::Link {
            style.add_modifier(Modifier::UNDERLINED)
        } else {
            style
        };
        let clip = placed.clip;
        let lnode = self.nodes.get(&placed.id).copied();
        // A transparent background (alpha 0) is none; any other alpha is drawn opaque.
        let bg = last(&attrs, tag::BACKGROUND)
            .filter(|_| role.part != Part::Wrapper)
            .and_then(|bg| rgb(bg.a));
        let sides = lnode.map_or(layout::Sides::NONE, |n| n.border);
        let cleared = in_overlay && (bg.is_some() || sides.any());
        if cleared {
            let clear_style = bg.map_or(Style::default(), |bg| Style::default().bg(bg));
            clear_rect(buf, clip, clear_style);
        } else if let Some(bg) = bg {
            fill(buf, clip, Style::default().bg(bg));
        }
        if sides.any() {
            let color = last(&attrs, tag::BORDER_COLOR).and_then(|c| rgb(c.a));
            border(buf, placed.rect, clip, node, sides, color, style);
        }
        // Behind-content nearby elements sit between own background/border and own text/children.
        for (placement, child) in &placed.nearby {
            if *placement == layout::Placement::BehindContent {
                self.paint(child, Style::default(), true, buf);
            }
        }
        let content = lnode.map_or(placed.rect, |n| content_rect(placed.rect, n));
        // `[on]`, `[off]` or `> `, just before the label, wherever that is aligned.
        if let Some(marker) = node.marker()
            && role.part == Part::Whole
        {
            let label = placed.children.first().map_or(content, |c| c.rect);
            let inside = layout::Rect::new(
                placed.rect.x + i32::from(sides.left),
                placed.rect.y + i32::from(sides.top),
                (placed.rect.w - i32::from(sides.left) - i32::from(sides.right)).max(0),
                (placed.rect.h - i32::from(sides.top) - i32::from(sides.bottom)).max(0),
            );
            let x = label.x - layout::width(marker);
            put(
                buf,
                x,
                label.y,
                marker,
                inside.intersect(clip),
                marker_style,
            );
        }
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
                            (Kind::Paragraph, Some(&c)) => {
                                font(style, &looks(&self.frame.nodes[c], false))
                            }
                            _ => style,
                        };
                        put(buf, x, y, &run.text, clip, run_style);
                        x += layout::width(&run.text);
                    }
                }
            }
        }
        let child_in_overlay = in_overlay && !cleared;
        for child in &placed.children {
            self.paint(child, style, child_in_overlay, buf);
        }
        // The element with focus is drawn reversed (a text input shows its cursor instead),
        // unless its own `Element.focused` says how it looks then.
        // In a radio group it is one option that is reversed, always: `Element.focused` is about
        // the group, and doesn't say where in it the focus is.
        let focused_option = node.kind == Kind::RadioOption
            && role.part == Part::Whole
            && self.focus.node.is_some()
            && self.focus.node == node.parent
            && self.focus.cursor + 1 == node.nth;
        if focused_option
            || self.focus.node == Some(role.node)
                && !focus_within
                && matches!(role.part, Part::Whole | Part::Icon)
                && !(role.part == Part::Whole && node.kind == Kind::Checkbox)
        {
            buf.set_style(
                to_area(clip),
                Style::default().add_modifier(Modifier::REVERSED),
            );
        }
        // All other nearby elements paint above own content and children, in document order.
        for (placement, child) in &placed.nearby {
            if *placement != layout::Placement::BehindContent {
                self.paint(child, Style::default(), true, buf);
            }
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
        let input = node.attr(tag::INPUT);
        // A password shows a dot for each character, unless it is shown.
        let hidden = input.is_some_and(|a| (a.a == 2 || a.a == 3) && a.b & 1 == 0);
        let chars: Vec<char> = if hidden {
            node.text.chars().map(|_| '•').collect()
        } else {
            node.text.chars().collect()
        };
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
        // Each line of the text: its first character and its end (one line
        // unless it has several).
        let multiline = input.is_some_and(|a| a.a == 1);
        let mut lines = Vec::new();
        let mut from = 0;
        for (i, &c) in chars.iter().enumerate() {
            if c == '\n' && multiline {
                lines.push((from, i));
                from = i + 1;
            }
        }
        lines.push((from, chars.len()));
        let on = lines
            .iter()
            .rposition(|&(first, _)| first <= cursor)
            .unwrap_or(0);
        // Scroll down so that the cursor's line is in sight.
        let rows = usize::try_from(content.h.max(1)).unwrap_or(1);
        let top = (on + 1).saturating_sub(rows);
        let w = content.w.max(1);
        let mut cursor_x = content.x;
        let mut cursor_y = content.y;
        for (row, &(first, end)) in lines.iter().enumerate().skip(top).take(rows) {
            let y = content.y + i32::try_from(row - top).unwrap_or(0);
            // Scroll the cursor's line so that the cursor stays in sight.
            // (From the cursor back, as many characters as fit before it.)
            let mut start = first;
            if row == on {
                start = cursor;
                let mut used = 0;
                while start > first {
                    let wide = layout::width(&chars[start - 1].to_string());
                    if used + wide >= w {
                        break;
                    }
                    used += wide;
                    start -= 1;
                }
                cursor_x = content.x + used;
                cursor_y = y;
            }
            let visible: String = chars[start..end].iter().collect();
            put(buf, content.x, y, &visible, clip, style);
        }
        if focused {
            let (x, end) = (cursor_x, lines[on].1);
            let cell = layout::Rect::new(x, cursor_y, 1, 1).intersect(clip);
            if !cell.is_empty() {
                if cursor == end {
                    put(buf, x, cursor_y, " ", clip, style);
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
    let b = node.border;
    let top = i32::from(b.top) + layout::rows(node.padding.top);
    let bottom = i32::from(b.bottom) + layout::rows(node.padding.bottom);
    let left = i32::from(b.left) + layout::cols(node.padding.left);
    let right = i32::from(b.right) + layout::cols(node.padding.right);
    layout::Rect::new(
        rect.x + left,
        rect.y + top,
        (rect.w - left - right).max(0),
        (rect.h - top - bottom).max(0),
    )
}

static HEADING: Attr = Attr {
    tag: tag::BOLD,
    a: 700,
    b: 0,
    text: String::new(),
};

/// A node's attributes, then the decorations of its `focused` state when it applies: the later
/// ones win.
fn looks(node: &Node, focused: bool) -> Vec<&Attr> {
    let states = node
        .states
        .iter()
        .filter(|(s, _)| focused && *s == 2)
        .flat_map(|(_, d)| d);
    // A heading is bold, unless it has a weight of its own.
    let heading = node.is_heading().then_some(&HEADING);
    heading
        .into_iter()
        .chain(&node.attrs)
        .chain(states)
        .collect()
}

fn last<'a>(attrs: &[&'a Attr], tag: u8) -> Option<&'a Attr> {
    attrs.iter().rev().find(|a| a.tag == tag).copied()
}

fn font(base: Style, attrs: &[&Attr]) -> Style {
    let mut style = base;
    for a in attrs {
        style = match a.tag {
            // The weight: semiBold (600) and up is bold; 0 is bold from an older Element.
            tag::BOLD if a.a == 0 || a.a >= 600 => style.add_modifier(Modifier::BOLD),
            tag::BOLD => style.remove_modifier(Modifier::BOLD),
            tag::ITALIC => style.add_modifier(Modifier::ITALIC),
            tag::UNDERLINE => style.add_modifier(Modifier::UNDERLINED),
            tag::STRIKE => style.add_modifier(Modifier::CROSSED_OUT),
            tag::FONT_COLOR => rgb(a.a).map_or(style, |c| style.fg(c)),
            tag::BACKGROUND => rgb(a.a).map_or(style, |c| style.bg(c)),
            _ => style,
        };
    }
    style
}

/// A colour `0xTTRRGGBB`: `None` when fully transparent; any other alpha draws opaque, as a
/// terminal cell has no alpha.
fn rgb(value: i64) -> Option<Color> {
    let v = value.clamp(0, 0xFFFF_FFFF) as u32;
    if v >> 24 == 0xFF {
        return None;
    }
    Some(Color::Rgb((v >> 16) as u8, (v >> 8) as u8, v as u8))
}

fn border(
    buf: &mut Buffer,
    rect: layout::Rect,
    clip: layout::Rect,
    node: &Node,
    sides: layout::Sides,
    color: Option<Color>,
    style: Style,
) {
    if rect.w < 1
        || rect.h < 1
        || (sides.top && sides.bottom && rect.h < 2)
        || (sides.left && sides.right && rect.w < 2)
    {
        return;
    }
    let style = match color {
        Some(c) => style.fg(c),
        None => style,
    };
    let rounded = node.attr(tag::ROUNDED).is_some_and(|a| a.a > 0);
    let (tl, tr, bl, br) = if rounded {
        ("╭", "╮", "╰", "╯")
    } else {
        ("┌", "┐", "└", "┘")
    };
    // `Border.dashed` and `Border.dotted` as the box characters with gaps.
    let (h, v) = match node.attr(tag::BORDER_STYLE).map_or(0, |a| a.a) {
        1 => ("┄", "┆"),
        2 => ("┈", "┊"),
        _ => ("─", "│"),
    };
    let (x0, y0) = (rect.x, rect.y);
    let (x1, y1) = (rect.x + rect.w - 1, rect.y + rect.h - 1);
    for x in x0..=x1 {
        if sides.top {
            put(buf, x, y0, h, clip, style);
        }
        if sides.bottom {
            put(buf, x, y1, h, clip, style);
        }
    }
    for y in y0..=y1 {
        if sides.left {
            put(buf, x0, y, v, clip, style);
        }
        if sides.right {
            put(buf, x1, y, v, clip, style);
        }
    }
    // Corners only where two sides meet.
    for (on, x, y, corner) in [
        (sides.top && sides.left, x0, y0, tl),
        (sides.top && sides.right, x1, y0, tr),
        (sides.bottom && sides.left, x0, y1, bl),
        (sides.bottom && sides.right, x1, y1, br),
    ] {
        if on {
            put(buf, x, y, corner, clip, style);
        }
    }
    if sides.top
        && let Some(title) = node.attr(tag::TITLE)
    {
        let inset = i32::from(sides.left);
        let title = layout::truncate(
            &one_line(&title.text),
            rect.w - inset - i32::from(sides.right),
        );
        put(buf, x0 + inset, y0, &title, clip, style);
    }
}

fn one_line(text: &str) -> String {
    text.chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect()
}

/// If writing or clearing `[x_start, x_end)` on row `y` cuts a 2-cell wide character at either
/// edge, replace the orphaned half with a space so the buffer stays consistent.
fn clear_split_wide(buf: &mut Buffer, x_start: u16, x_end: u16, y: u16) {
    let area = buf.area;
    if y < area.top() || y >= area.bottom() || x_start >= x_end {
        return;
    }
    // Left edge: if `x_start` is the trailing cell of a wide char at `x_start - 1`, blank left.
    if x_start > area.left()
        && x_start < area.right()
        && buf
            .cell((x_start, y))
            .is_some_and(|c| c.symbol().is_empty())
        && let Some(left) = buf.cell_mut((x_start - 1, y))
        && layout::width(left.symbol()) == 2
    {
        left.set_char(' ');
    }
    // Right edge: if `x_end` is the trailing cell of a wide char at `x_end - 1`, blank `x_end`.
    if x_end > area.left()
        && x_end < area.right()
        && buf.cell((x_end, y)).is_some_and(|c| c.symbol().is_empty())
        && buf
            .cell((x_end - 1, y))
            .is_some_and(|c| layout::width(c.symbol()) == 2)
        && let Some(right) = buf.cell_mut((x_end, y))
    {
        right.set_char(' ');
    }
}

/// Clears every cell in `clip` to a space with `style`, repairing any split wide characters at
/// the horizontal edges.
fn clear_rect(buf: &mut Buffer, clip: layout::Rect, style: Style) {
    if clip.is_empty() {
        return;
    }
    let area = to_area(clip).intersection(buf.area);
    if area.is_empty() {
        return;
    }
    for y in area.top()..area.bottom() {
        clear_split_wide(buf, area.left(), area.right(), y);
        for x in area.left()..area.right() {
            if let Some(cell) = buf.cell_mut((x, y)) {
                cell.set_char(' ');
                cell.set_style(style);
            }
        }
    }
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
        {
            clear_split_wide(buf, cx, cx.saturating_add(w as u16), cy);
            if let Some(cell) = buf.cell_mut((cx, cy)) {
                cell.set_char(c);
                cell.set_style(style);
                // The cell after a wide character is covered by it.
                if w == 2
                    && let Some(next) = buf.cell_mut((cx.saturating_add(1), cy))
                {
                    next.set_symbol("");
                }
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::frame;

    /// One element of 12 columns by 3 rows, drawn: its lines.
    fn drawn(nodes: &[(u8, u64, u64, &str)], attrs: &[(u8, i64, i64, &str)]) -> Vec<String> {
        let f = Frame {
            number: 1,
            nodes: frame::build(nodes, attrs).expect("valid frame"),
            error: None,
        };
        let area = Rect::new(0, 0, 12, 3);
        let mut buf = Buffer::empty(area);
        let mut scroll = layout::Scroll::new();
        draw(&f, Focus::default(), area, &mut buf, &mut scroll);
        (0..3)
            .map(|y| {
                let line: String = (0..12).map(|x| buf[(x, y)].symbol()).collect();
                line.trim_end().to_string()
            })
            .collect()
    }

    #[test]
    fn a_marker_is_just_before_the_label_wherever_that_is() {
        let wide = (tag::WIDTH, 2, 96, "0,0");
        let on = (tag::PRESSED, 1, 0, "");
        // Centred and at the end.
        for (align, want) in [(0, "[on]  ab"), (1, "  [on]  ab"), (2, "    [on]  ab")] {
            let nodes = [(6, 1, 2, ""), (1, 1, 1, ""), (5, 0, 0, "ab")];
            let lines = drawn(&nodes, &[wide, on, (tag::ALIGN_X, align, 0, "")]);
            assert_eq!(lines[0], want);
        }
        // A padding of 3 pixels is a column, with the marker after it.
        let nodes = [(6, 1, 2, ""), (5, 0, 0, "ab")];
        assert_eq!(
            drawn(&nodes, &[(tag::PADDING, 0, 3, ""), on])[0],
            " [on]  ab"
        );
        // A label that wraps, with a line for each.
        assert_eq!(
            drawn(
                &[(12, 1, 3, ""), (5, 0, 0, "one two three")],
                &[wide, (tag::URL, 0, 0, "#/"), (tag::CURRENT, 1, 0, "")]
            ),
            ["> one two", "  three", ""]
        );
        // A label that draws nothing, as a decorative image.
        let nodes = [(6, 1, 1, ""), (13, 0, 1, "")];
        assert_eq!(drawn(&nodes, &[on, (tag::SRC, 0, 0, "a.png")])[0], "[on]");
    }

    #[test]
    fn overlay_clears_interior_and_blanks_split_wide_chars() {
        let area = Rect::new(0, 0, 10, 3);
        let mut buf = Buffer::empty(area);
        let screen = layout::Rect::new(0, 0, 10, 3);
        // Row 1 holds five 2-cell wide characters: [0..2), [2..4), [4..6), [6..8), [8..10).
        put(&mut buf, 0, 1, "日本語の文", screen, Style::default());

        // Clear [1..7) on row 1: cuts first char at x=0 (left edge) and fourth char at x=6 (right edge).
        clear_rect(
            &mut buf,
            layout::Rect::new(1, 1, 6, 1),
            Style::default().bg(Color::Blue),
        );

        assert_eq!(buf[(0, 1)].symbol(), " ", "left half of cut wide char");
        for x in 1..7 {
            assert_eq!(buf[(x, 1)].symbol(), " ");
            assert_eq!(buf[(x, 1)].bg, Color::Blue);
        }
        assert_eq!(buf[(7, 1)].symbol(), " ", "right half of cut wide char");
        assert_eq!(buf[(8, 1)].symbol(), "文", "untouched wide char remains");
        assert_eq!(buf[(9, 1)].symbol(), "");
    }

    #[test]
    fn draw_overlay_clears_background_and_respects_behind_content() {
        // Parent el with text "HELLO" + behindContent "BG" + inFront bordered el "X"
        let nodes = vec![
            (1, 3, 2, ""),    // 0: root El (width fill, height fill)
            (5, 0, 0, "ABC"), // 1: text "ABC"
            (10, 1, 1, ""),   // 2: nearby BehindContent
            (5, 0, 0, "___"), // 3: behind text
            (10, 1, 1, ""),   // 4: nearby InFront
            (1, 1, 3, ""),    // 5: centered bordered dialog
            (5, 0, 0, "X"),   // 6: dialog text
        ];
        let attrs = vec![
            (tag::WIDTH, 1, 1, ""),
            (tag::HEIGHT, 1, 1, ""),
            (tag::NEARBY, 0, 0, ""), // BehindContent
            (tag::NEARBY, 1, 0, ""), // InFront
            (tag::BORDER_WIDTH, 1, 0, ""),
            (tag::WIDTH, 2, 24, ""),  // 3 cols
            (tag::HEIGHT, 2, 48, ""), // 3 rows
        ];
        let built = frame::build(&nodes, &attrs).expect("valid frame");
        let f = Frame {
            number: 1,
            nodes: built,
            error: None,
        };
        let area = Rect::new(0, 0, 6, 3);
        let mut buf = Buffer::empty(area);
        let mut scroll = layout::Scroll::new();
        let rects = draw(&f, Focus::default(), area, &mut buf, &mut scroll);
        assert!(rects.is_empty());
        // Top-left corner of dialog at (0,0) has border; interior (1,1) has 'X'.
        assert_eq!(buf[(0, 0)].symbol(), "┌");
        assert_eq!(buf[(1, 1)].symbol(), "X");
        assert_eq!(buf[(2, 2)].symbol(), "┘");
    }

    #[test]
    fn draw_centered_in_front_overlay_clears_interior_through_wrapper() {
        // Root el filled with wide CJK text, plus full-screen inFront wrapper containing
        // a centered bordered dialog box. The inner box must still clear its interior.
        let nodes = vec![
            (1, 2, 2, ""),         // 0: root El
            (5, 0, 0, "日本語文"), // 1: text at row 0 (cols 0..8)
            (10, 1, 1, ""),        // 2: nearby InFront
            (1, 1, 2, ""),         // 3: full-screen transparent wrapper
            (1, 1, 5, ""),         // 4: centered bordered box (4x3)
            (5, 0, 0, "OK"),       // 5: text inside box
        ];
        let attrs = vec![
            (tag::WIDTH, 1, 1, ""),
            (tag::HEIGHT, 1, 1, ""),
            (tag::NEARBY, 1, 0, ""),
            (tag::WIDTH, 1, 1, ""),
            (tag::HEIGHT, 1, 1, ""),
            (tag::ALIGN_X, 1, 0, ""),
            (tag::ALIGN_Y, 1, 0, ""),
            (tag::BORDER_WIDTH, 1, 0, ""),
            (tag::WIDTH, 2, 32, ""),  // 4 cols
            (tag::HEIGHT, 2, 48, ""), // 3 rows
        ];
        let built = frame::build(&nodes, &attrs).expect("valid frame");
        let f = Frame {
            number: 1,
            nodes: built,
            error: None,
        };
        let area = Rect::new(0, 0, 8, 3);
        let mut buf = Buffer::empty(area);
        let mut scroll = layout::Scroll::new();
        draw(&f, Focus::default(), area, &mut buf, &mut scroll);
        // Box sits at x = 2..6, y = 0..3.
        assert_eq!(buf[(2, 0)].symbol(), "┌");
        assert_eq!(buf[(5, 0)].symbol(), "┐");
        // Row 0 had "日" at [0..2), "本" at [2..4), "語" at [4..6), "文" at [6..8).
        // Neither edge cuts a wide char here; let's also check width 7 (box at x=1..5).
        assert_eq!(buf[(0, 0)].symbol(), "日");
        assert_eq!(buf[(6, 0)].symbol(), "文");
        assert_eq!(buf[(3, 1)].symbol(), "O");
        assert_eq!(buf[(4, 1)].symbol(), "K");

        // Now width 7: box sits at x = 1..5, splitting "日" [0..2) and "語" [4..6).
        let narrow = Rect::new(0, 0, 7, 3);
        let mut buf2 = Buffer::empty(narrow);
        let mut scroll2 = layout::Scroll::new();
        draw(&f, Focus::default(), narrow, &mut buf2, &mut scroll2);
        assert_eq!(buf2[(0, 0)].symbol(), " ", "left split wide char blanked");
        assert_eq!(buf2[(1, 0)].symbol(), "┌");
        assert_eq!(buf2[(4, 0)].symbol(), "┐");
        assert_eq!(buf2[(5, 0)].symbol(), " ", "right split wide char blanked");
    }
}
