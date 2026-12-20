//! The screen as the punk app describes it: a frame of ADR 0027 (`Element.frame` in
//! `platforms/tui/Element.roc`), read from Roc's values into a tree the host owns.
//!
//! A frame is a flat list of nodes in tree order. Each node has a kind, its number of children,
//! its number of attributes and a text; the attributes of all nodes follow in one list, in the
//! same order. Event attributes hold an index into the app's handler table, which stays on the
//! Roc side: the host only ever reports `(frame, index, payload)`.
//!
//! A frame over a bound (nodes, attributes, text, nesting) or with a broken shape is not drawn:
//! the host shows an error line and the app keeps running.

use ambit_roc_abi::{Element, RocList, RocStr};

/// The format's major version. Bumped when an old host would misread a frame.
pub const VERSION: u64 = 2;
/// At most this many nodes in a frame.
pub const MAX_NODES: usize = 65_536;
/// At most this many attributes on one node.
pub const MAX_ATTRS: usize = 64;
/// At most this many bytes in one text.
pub const MAX_TEXT: usize = 64 * 1024;
/// At most this deep: the layout pass recurses, and a frame must not exhaust the host's stack.
pub const MAX_DEPTH: usize = 256;

/// `{ a : I64, b : I64, tag : U8, text : Str }`: the `I64`s first, then the `Str`, then the `U8`.
#[repr(C)]
pub(crate) struct RocAttr {
    a: i64,
    b: i64,
    text: RocStr,
    tag: u8,
}

// SAFETY: it holds a `Str`.
unsafe impl Element for RocAttr {
    const REFCOUNTED: bool = true;
}

/// `{ attrs : U64, kind : U8, size : U64, text : Str }`: the `U64`s, the `Str`, then the `U8`.
#[repr(C)]
pub(crate) struct RocNode {
    attrs: u64,
    size: u64,
    text: RocStr,
    kind: u8,
}

// SAFETY: it holds a `Str`.
unsafe impl Element for RocNode {
    const REFCOUNTED: bool = true;
}

/// A handler index, as an element of the `List(U64)` the host passes to the app.
#[repr(transparent)]
pub(crate) struct Index(pub u64);

// SAFETY: a plain number.
unsafe impl Element for Index {
    const REFCOUNTED: bool = false;
}

/// What a node is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    None,
    El,
    Row,
    Column,
    Paragraph,
    Text,
    Button,
    TextInput,
    Checkbox,
    Table,
}

impl Kind {
    fn from_wire(kind: u8) -> Option<Kind> {
        Some(match kind {
            0 => Kind::None,
            1 => Kind::El,
            2 => Kind::Row,
            3 => Kind::Column,
            4 => Kind::Paragraph,
            5 => Kind::Text,
            6 => Kind::Button,
            7 => Kind::TextInput,
            8 => Kind::Checkbox,
            9 => Kind::Table,
            _ => return None,
        })
    }
}

/// Attribute tags (`Element.roc`, `Font.roc`, ...). Lengths: `a` is 0 shrink, 1 fill, 2 px and
/// `b` the portion or pixels; the text is `min,max` in pixels (0: none).
pub mod tag {
    pub const WIDTH: u8 = 1;
    pub const HEIGHT: u8 = 2;
    /// `a` = top << 21 | right, `b` = bottom << 21 | left.
    pub const PADDING: u8 = 7;
    /// `a` = x, `b` = y.
    pub const SPACING: u8 = 8;
    /// `a`: 0 start, 1 center, 2 end.
    pub const ALIGN_X: u8 = 9;
    pub const ALIGN_Y: u8 = 10;
    pub const SCROLL_Y: u8 = 11;
    pub const IN_VIEW: u8 = 12;
    pub const ID: u8 = 13;
    pub const BOLD: u8 = 20;
    pub const ITALIC: u8 = 21;
    pub const UNDERLINE: u8 = 22;
    pub const STRIKE: u8 = 23;
    /// `a` = 0xRRGGBB.
    pub const FONT_COLOR: u8 = 24;
    pub const FONT_SIZE: u8 = 25;
    pub const FONT_FAMILY: u8 = 26;
    pub const TEXT_ALIGN: u8 = 27;
    pub const BACKGROUND: u8 = 30;
    pub const BORDER_WIDTH: u8 = 40;
    pub const BORDER_COLOR: u8 = 41;
    pub const ROUNDED: u8 = 42;
    pub const TITLE: u8 = 43;
    /// Events: `a` is the handler's index.
    pub const ON_CLICK: u8 = 50;
    pub const ON_KEY: u8 = 51;
    pub const ON_FOCUS: u8 = 52;
    pub const ON_LOSE_FOCUS: u8 = 53;
    pub const ON_CHANGE: u8 = 60;
    /// `a`: 1 when ticked.
    pub const CHECKED: u8 = 62;
    pub const ON_TOGGLE: u8 = 63;
    /// `a`: 0 left, 1 right, 2 above, 3 hidden (the text is the hidden label).
    pub const LABEL: u8 = 64;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attr {
    pub tag: u8,
    pub a: i64,
    pub b: i64,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    pub kind: Kind,
    pub text: String,
    pub attrs: Vec<Attr>,
    pub children: Vec<usize>,
    pub parent: Option<usize>,
    /// Which child of its parent it is: with the parent's, the node's path in the tree.
    pub nth: usize,
}

impl Node {
    pub fn attr(&self, tag: u8) -> Option<&Attr> {
        self.attrs.iter().rev().find(|a| a.tag == tag)
    }

    pub fn has(&self, tag: u8) -> bool {
        self.attrs.iter().any(|a| a.tag == tag)
    }

    /// The handler index of an event attribute.
    pub fn handler(&self, tag: u8) -> Option<u64> {
        self.attr(tag).and_then(|a| u64::try_from(a.a).ok())
    }

    pub fn id(&self) -> Option<&str> {
        self.attr(tag::ID).map(|a| a.text.as_str())
    }

    /// Whether Tab can move here: inputs, and elements with `onClick` or `onKey`.
    pub fn focusable(&self) -> bool {
        match self.kind {
            Kind::TextInput | Kind::Checkbox => true,
            _ => self.has(tag::ON_CLICK) || self.has(tag::ON_KEY),
        }
    }
}

/// A frame the host read: its number, and its nodes (the root is 0), or why it can't be drawn.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Frame {
    pub number: u64,
    pub nodes: Vec<Node>,
    pub error: Option<String>,
}

impl Frame {
    pub(crate) fn read(
        number: u64,
        version: u64,
        nodes: &RocList<RocNode>,
        attrs: &RocList<RocAttr>,
    ) -> Frame {
        // Refused before anything is copied: a runaway view costs the host no memory.
        let refused = if version != VERSION {
            Some(format!(
                "the frame has format version {version}, this host reads {VERSION}"
            ))
        } else if nodes.as_slice().len() > MAX_NODES {
            Some(format!(
                "the frame has {} nodes, more than {MAX_NODES}",
                nodes.as_slice().len()
            ))
        } else if attrs.as_slice().len() > MAX_NODES * MAX_ATTRS {
            Some(format!(
                "the frame has {} attributes, more than {}",
                attrs.as_slice().len(),
                MAX_NODES * MAX_ATTRS
            ))
        } else {
            None
        };
        if let Some(error) = refused {
            tracing::error!(%error, "the app's view can't be drawn");
            return Frame {
                number,
                nodes: Vec::new(),
                error: Some(error),
            };
        }
        let wire: Vec<(u8, u64, u64, &str)> = nodes
            .as_slice()
            .iter()
            .map(|n| (n.kind, n.size, n.attrs, n.text.as_str()))
            .collect();
        let attrs: Vec<(u8, i64, i64, &str)> = attrs
            .as_slice()
            .iter()
            .map(|a| (a.tag, a.a, a.b, a.text.as_str()))
            .collect();
        match build(&wire, &attrs) {
            Ok(nodes) => Frame {
                number,
                nodes,
                error: None,
            },
            Err(error) => {
                tracing::error!(%error, "the app's view can't be drawn");
                Frame {
                    number,
                    nodes: Vec::new(),
                    error: Some(error),
                }
            }
        }
    }

    /// Indices of the focusable nodes, in tree (and so Tab) order.
    pub fn focusables(&self) -> Vec<usize> {
        (0..self.nodes.len())
            .filter(|&i| self.nodes[i].focusable())
            .collect()
    }

    /// The node and its ancestors, nearest first.
    pub fn ancestry(&self, mut at: usize) -> Vec<usize> {
        let mut out = vec![at];
        while let Some(p) = self.nodes.get(at).and_then(|n| n.parent) {
            out.push(p);
            at = p;
        }
        out
    }

    /// The child indices from the root down to the node.
    pub fn path(&self, at: usize) -> Vec<usize> {
        let mut path: Vec<usize> = self
            .ancestry(at)
            .iter()
            .map(|&i| self.nodes[i].nth)
            .collect();
        path.pop();
        path.reverse();
        path
    }

    /// The node with this `id`, or else at this path, if it is focusable.
    pub fn find(&self, key: &FocusKey) -> Option<usize> {
        let found = match key {
            FocusKey::Id(id) => (0..self.nodes.len()).find(|&i| self.nodes[i].id() == Some(id)),
            FocusKey::Path(path) => self
                .focusables()
                .into_iter()
                .find(|&i| self.path(i) == *path),
        };
        found.filter(|&i| self.nodes[i].focusable())
    }

    /// How focus finds an element again in the next frame.
    pub fn key(&self, at: usize) -> FocusKey {
        match self.nodes[at].id() {
            Some(id) => FocusKey::Id(id.to_string()),
            None => FocusKey::Path(self.path(at)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FocusKey {
    Id(String),
    Path(Vec<usize>),
}

/// The tree of a frame: `nodes` as `(kind, children, attributes, text)`.
pub fn build(
    nodes: &[(u8, u64, u64, &str)],
    attrs: &[(u8, i64, i64, &str)],
) -> Result<Vec<Node>, String> {
    if nodes.is_empty() {
        return Err("the frame has no nodes".into());
    }
    if nodes.len() > MAX_NODES {
        return Err(format!(
            "the frame has {} nodes, more than {MAX_NODES}",
            nodes.len()
        ));
    }
    let mut out: Vec<Node> = Vec::with_capacity(nodes.len());
    // Open nodes: their index and how many children they still wait for.
    let mut open: Vec<(usize, u64)> = Vec::new();
    let mut next_attr = 0usize;
    for (i, &(kind, size, count, text)) in nodes.iter().enumerate() {
        let kind =
            Kind::from_wire(kind).ok_or_else(|| format!("node {i} has an unknown kind {kind}"))?;
        if i > 0 && open.is_empty() {
            return Err(format!("node {i} is outside the root"));
        }
        let count = usize::try_from(count).unwrap_or(usize::MAX);
        if count > MAX_ATTRS {
            return Err(format!(
                "node {i} has {count} attributes, more than {MAX_ATTRS}"
            ));
        }
        if text.len() > MAX_TEXT {
            return Err(format!(
                "node {i} has a text of {} bytes, more than {MAX_TEXT}",
                text.len()
            ));
        }
        let end = next_attr
            .checked_add(count)
            .filter(|&e| e <= attrs.len())
            .ok_or_else(|| format!("node {i} has more attributes than the frame"))?;
        let mut own = Vec::with_capacity(count);
        for &(tag, a, b, t) in &attrs[next_attr..end] {
            if t.len() > MAX_TEXT {
                return Err(format!(
                    "an attribute of node {i} has a text over {MAX_TEXT} bytes"
                ));
            }
            own.push(Attr {
                tag,
                a,
                b,
                text: t.to_string(),
            });
        }
        next_attr = end;
        let parent = open.last().map(|&(p, _)| p);
        let nth = match open.last_mut() {
            Some((p, waiting)) => {
                *waiting -= 1;
                let p = *p;
                out[p].children.push(i);
                out[p].children.len() - 1
            }
            None => 0,
        };
        out.push(Node {
            kind,
            text: text.to_string(),
            attrs: own,
            children: Vec::new(),
            parent,
            nth,
        });
        let allowed = match kind {
            Kind::None | Kind::Text => Some(0),
            Kind::El | Kind::Button => Some(1),
            Kind::TextInput | Kind::Checkbox => Some(2),
            Kind::Row | Kind::Column | Kind::Paragraph | Kind::Table => None,
        };
        if allowed.is_some_and(|n| size != n) {
            return Err(format!("node {i} ({kind:?}) has {size} children"));
        }
        if size > 0 {
            if size > MAX_NODES as u64 {
                return Err(format!("node {i} has {size} children"));
            }
            open.push((i, size));
            if open.len() > MAX_DEPTH {
                return Err(format!("the frame nests deeper than {MAX_DEPTH}"));
            }
        }
        while matches!(open.last(), Some(&(_, 0))) {
            open.pop();
        }
    }
    if !open.is_empty() {
        return Err("the frame ends before all children came".into());
    }
    if next_attr != attrs.len() {
        return Err("the frame has attributes that belong to no node".into());
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_a_tree_in_order() {
        let nodes = [(3, 2, 1, ""), (5, 0, 0, "a"), (1, 1, 0, ""), (5, 0, 0, "b")];
        let attrs = [(tag::SPACING, 8, 8, "")];
        let tree = build(&nodes, &attrs).unwrap();
        assert_eq!(tree[0].children, vec![1, 2]);
        assert_eq!(tree[2].children, vec![3]);
        assert_eq!(tree[3].parent, Some(2));
        assert_eq!(tree[0].attrs.len(), 1);
        let frame = Frame {
            number: 1,
            nodes: tree,
            error: None,
        };
        assert_eq!(frame.path(3), vec![1, 0]);
        assert_eq!(frame.ancestry(3), vec![3, 2, 0]);
    }

    #[test]
    fn refuses_broken_frames() {
        assert!(build(&[], &[]).is_err());
        assert!(build(&[(3, 2, 0, ""), (5, 0, 0, "a")], &[]).is_err());
        assert!(build(&[(5, 0, 0, "a"), (5, 0, 0, "b")], &[]).is_err());
        assert!(build(&[(10, 0, 0, "")], &[]).is_err());
        // Leaves have no children, and an el has exactly one.
        assert!(build(&[(5, 1, 0, "a"), (5, 0, 0, "b")], &[]).is_err());
        assert!(build(&[(1, 2, 0, ""), (5, 0, 0, "a"), (5, 0, 0, "b")], &[]).is_err());
        assert!(build(&[(1, 0, 0, "")], &[]).is_err());
        assert!(build(&[(1, 0, 1, "")], &[]).is_err());
        assert!(build(&[(5, 0, 0, "")], &[(1, 0, 0, "")]).is_err());
        let deep: Vec<(u8, u64, u64, &str)> = (0..=MAX_DEPTH)
            .map(|_| (1, 1, 0, ""))
            .chain([(5, 0, 0, "x")])
            .collect();
        assert!(build(&deep, &[]).unwrap_err().contains("deeper"));
        let big = "x".repeat(MAX_TEXT + 1);
        assert!(build(&[(5, 0, 0, big.as_str())], &[]).is_err());
    }
}
