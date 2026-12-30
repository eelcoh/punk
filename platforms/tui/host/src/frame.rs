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

use std::sync::atomic::{AtomicU8, Ordering};

use ambit_roc_abi::{Element, RocList, RocStr};

/// The format's major version. Bumped when an old host would misread a frame.
/// 4 adds tags 65 and 66 (#365): a host that skipped them would show a password.
/// 5 adds radio groups (#646): kinds 14 and 15, and tags 70 and 71.
/// 6 adds `Input.pressed` and `Region` (#647): tags 72 to 75.
pub const VERSION: u64 = 6;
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
    Nearby,
    /// A row that wraps its children to new lines (`Element.wrappedRow`).
    WrappedRow,
    /// `Element.link` and `newTabLink`: its label, and its URL in tag 67.
    Link,
    /// `Element.image`: its source in tag 68 and its description in tag 69.
    Image,
    /// `Input.radio` and `radioRow`: its label, then its options. Tag 70 says which is chosen.
    RadioGroup,
    /// `Input.option`: its label. Only ever a child of a `RadioGroup`.
    RadioOption,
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
            10 => Kind::Nearby,
            11 => Kind::WrappedRow,
            12 => Kind::Link,
            13 => Kind::Image,
            14 => Kind::RadioGroup,
            15 => Kind::RadioOption,
            _ => return None,
        })
    }
}

/// Where a `Kind::Nearby` wrapper places its child relative to its parent (ADR 0027 amendment).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Placement {
    BehindContent,
    InFront,
    Above,
    Below,
    OnLeft,
    OnRight,
}

impl Placement {
    fn from_wire(code: i64) -> Option<Placement> {
        Some(match code {
            0 => Placement::BehindContent,
            1 => Placement::InFront,
            2 => Placement::Above,
            3 => Placement::Below,
            4 => Placement::OnLeft,
            5 => Placement::OnRight,
            _ => return None,
        })
    }

    fn to_wire(self) -> usize {
        match self {
            Placement::BehindContent => 0,
            Placement::InFront => 1,
            Placement::Above => 2,
            Placement::Below => 3,
            Placement::OnLeft => 4,
            Placement::OnRight => 5,
        }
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
    /// `a`: 0 behindContent, 1 inFront, 2 above, 3 below, 4 onLeft, 5 onRight.
    pub const NEARBY: u8 = 14;
    /// `Element.alpha`: `a` in thousandths (the browser only).
    pub const ALPHA: u8 = 15;
    /// `Element.pointer` (the browser only).
    pub const POINTER: u8 = 16;
    /// `a`: 1 clipX, 2 clipY, 3 both (the terminal always clips).
    pub const CLIP: u8 = 17;
    /// A state (`Element.mouseOver` 1, `focused` 2, `mouseDown` 3) in `a`; the `b` attributes
    /// after it are the decorations that apply in that state.
    pub const STATE: u8 = 18;

    /// The tags a state may change: alpha, the font's weight, slant, lines and colour, the
    /// background, the border's colour and shadows.
    pub fn decoration(tag: u8) -> bool {
        matches!(
            tag,
            ALPHA | BOLD..=FONT_COLOR | BACKGROUND | BORDER_COLOR | SHADOW
        )
    }
    /// The weight: `a` 100 to 900 (0 from an older Element: bold).
    pub const BOLD: u8 = 20;
    pub const ITALIC: u8 = 21;
    pub const UNDERLINE: u8 = 22;
    pub const STRIKE: u8 = 23;
    /// `a` = 0xTTRRGGBB, `TT` the transparency (255 minus alpha): an opaque colour is 0xRRGGBB.
    pub const FONT_COLOR: u8 = 24;
    pub const FONT_SIZE: u8 = 25;
    pub const FONT_FAMILY: u8 = 26;
    pub const TEXT_ALIGN: u8 = 27;
    /// `a` in hundredths of a pixel (the browser only).
    pub const LETTER_SPACING: u8 = 28;
    pub const WORD_SPACING: u8 = 29;
    pub const BACKGROUND: u8 = 30;
    pub const BORDER_WIDTH: u8 = 40;
    pub const BORDER_COLOR: u8 = 41;
    pub const ROUNDED: u8 = 42;
    pub const TITLE: u8 = 43;
    /// `Border.widthEach`: `a` = top << 21 | right, `b` = bottom << 21 | left.
    pub const BORDER_EACH: u8 = 44;
    /// `a`: 0 solid, 1 dashed, 2 dotted.
    pub const BORDER_STYLE: u8 = 45;
    /// `a` the colour, `b` 1 inside, the text `x,y,size,blur` in pixels (the browser only).
    pub const SHADOW: u8 = 46;
    /// Events: `a` is the handler's index.
    pub const ON_CLICK: u8 = 50;
    pub const ON_KEY: u8 = 51;
    pub const ON_FOCUS: u8 = 52;
    pub const ON_LOSE_FOCUS: u8 = 53;
    pub const ON_CHANGE: u8 = 60;
    /// `a`: 1 when ticked. On a radio option: 1 when it has the value that is chosen (of
    /// options with the same value, `RADIO` names the first).
    pub const CHECKED: u8 = 62;
    pub const ON_TOGGLE: u8 = 63;
    /// `a`: 0 left, 1 right, 2 above, 3 hidden (the text is the hidden label).
    pub const LABEL: u8 = 64;
    /// On a text input, `a`: 1 several lines, 2 a current password, 3 a new
    /// password (none: one line); `b`: 1 shows a password, 2 checks spelling.
    pub const INPUT: u8 = 65;
    /// On a text input, `a`: 1 numeric, 2 decimal. Only the browser uses it.
    pub const INPUT_MODE: u8 = 66;
    /// A link's URL in the text; `a`: 1 opens a new tab (the browser only).
    pub const URL: u8 = 67;
    /// An image's source in the text.
    pub const SRC: u8 = 68;
    /// An image's description in the text.
    pub const DESCRIPTION: u8 = 69;
    /// On a radio group, `a`: which option is chosen, counted from 0, or -1; `b`: 1 when the
    /// options are beside each other.
    pub const RADIO: u8 = 70;
    /// An event, on a radio option: `a` is the handler's index.
    pub const ON_SELECT: u8 = 71;
    /// `Input.pressed`, on a button: `a` is 1 when it is on, else 0.
    pub const PRESSED: u8 = 72;
    /// `Region.current`, on a link: `a` is 1, the current step.
    pub const CURRENT: u8 = 73;
    /// `Region`, on a container, `a`: 1 main content, 2 navigation, 3 aside, 4 footer, 5 a
    /// heading of level `b` (1 to 6; 0 on the others). The browser gives them their role.
    pub const REGION: u8 = 74;
    /// `Region.description`: the name for a screen reader in the text (the browser only).
    pub const NAME: u8 = 75;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attr {
    pub tag: u8,
    pub a: i64,
    pub b: i64,
    pub text: String,
}

/// A state (1 mouse over, 2 focused, 3 mouse down) and the decorations that apply in it.
pub type State = (i64, Vec<Attr>);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    pub kind: Kind,
    pub text: String,
    pub attrs: Vec<Attr>,
    /// The decorations of `Element.mouseOver` (1), `focused` (2) and `mouseDown` (3), by state.
    pub states: Vec<State>,
    pub children: Vec<usize>,
    /// Nearby wrapper nodes attached to this node: `(placement, wrapper_node_index)`.
    pub nearby: Vec<(Placement, usize)>,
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

    /// What the terminal draws before the label of a button with `Input.pressed` or a link with
    /// `Region.current`, both states of a button as wide, so that its label stays in place.
    pub fn marker(&self) -> Option<&'static str> {
        match self.kind {
            Kind::Button => self
                .attr(tag::PRESSED)
                .map(|a| if a.a == 1 { "[on]  " } else { "[off] " }),
            Kind::Link => self.attr(tag::CURRENT).map(|_| "> "),
            _ => None,
        }
    }

    pub fn is_heading(&self) -> bool {
        self.attr(tag::REGION).is_some_and(|a| a.a == 5)
    }

    pub fn id(&self) -> Option<&str> {
        self.attr(tag::ID).map(|a| a.text.as_str())
    }

    /// The options of a radio group (its first child is its label).
    pub fn options(&self) -> &[usize] {
        match self.kind {
            Kind::RadioGroup => self.children.get(1..).unwrap_or_default(),
            _ => &[],
        }
    }

    /// The option of a radio group that Tab enters it at: the chosen one, or the first.
    pub fn entry(&self) -> usize {
        self.attr(tag::RADIO)
            .and_then(|a| usize::try_from(a.a).ok())
            .unwrap_or(0)
    }

    /// Whether Tab can move here: inputs, links, and elements with `onClick` or `onKey`.
    pub fn focusable(&self) -> bool {
        match self.kind {
            Kind::TextInput | Kind::Checkbox | Kind::Link => true,
            // One stop for the whole group, and none when it has no options.
            Kind::RadioGroup => !self.options().is_empty(),
            Kind::RadioOption => false,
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

    /// Whether `node` is `root` itself or a descendant of `root`.
    pub fn subtree_contains(&self, root: usize, mut node: usize) -> bool {
        loop {
            if node == root {
                return true;
            }
            match self.nodes.get(node).and_then(|n| n.parent) {
                Some(p) => node = p,
                None => return false,
            }
        }
    }

    /// All `inFront` nearby wrapper nodes whose subtree holds at least one focusable element,
    /// in document (and so paint) order.
    pub fn in_front_scopes(&self) -> Vec<usize> {
        let mut has_focusable = vec![false; self.nodes.len()];
        for i in (0..self.nodes.len()).rev() {
            let node = &self.nodes[i];
            has_focusable[i] = node.focusable()
                || node.children.iter().any(|&c| has_focusable[c])
                || node.nearby.iter().any(|&(_, w)| has_focusable[w]);
        }
        let mut scopes = Vec::new();
        for node in &self.nodes {
            for &(placement, wrapper) in &node.nearby {
                if placement == Placement::InFront && has_focusable[wrapper] {
                    scopes.push(wrapper);
                }
            }
        }
        scopes.sort_unstable();
        scopes
    }

    /// The active focus scope: the topmost focusable `inFront` wrapper, if any.
    pub fn active_scope(&self) -> Option<usize> {
        self.in_front_scopes().last().copied()
    }

    /// A stable key identifying an `inFront` focus scope across frames.
    pub fn scope_key(&self, scope: usize) -> FocusKey {
        if let Some(&child) = self.nodes.get(scope).and_then(|n| n.children.first())
            && let Some(id) = self.nodes[child].id()
        {
            return FocusKey::Id(id.to_string());
        }
        FocusKey::Path(self.path(scope))
    }

    /// Focusable nodes inside `scope` (or the whole frame when `scope` is `None`), in pre-order.
    pub fn scope_focusables(&self, scope: Option<usize>) -> Vec<usize> {
        let Some(s) = scope else {
            return self.focusables();
        };
        if s >= self.nodes.len() {
            return Vec::new();
        }
        let mut out = Vec::new();
        let mut stack = vec![s];
        while let Some(i) = stack.pop() {
            let node = &self.nodes[i];
            if node.focusable() {
                out.push(i);
            }
            for &(_, w) in node.nearby.iter().rev() {
                stack.push(w);
            }
            for &c in node.children.iter().rev() {
                stack.push(c);
            }
        }
        out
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

    /// The node and its ancestors up to `scope` (stopping before background ancestors).
    pub fn ancestry_in_scope(&self, mut at: usize, scope: Option<usize>) -> Vec<usize> {
        let mut out = vec![at];
        while Some(at) != scope {
            match self.nodes.get(at).and_then(|n| n.parent) {
                Some(p) => {
                    out.push(p);
                    at = p;
                }
                None => break,
            }
        }
        out
    }

    /// The child indices from the root down to the node. Nearby wrappers use a distinct segment
    /// encoding `(placement, same_placement_index)` so changes to the parent's regular children
    /// or other nearby placements do not shift the path.
    pub fn path(&self, at: usize) -> Vec<usize> {
        let mut path: Vec<usize> = self
            .ancestry(at)
            .iter()
            .map(|&i| path_step(&self.nodes[i]))
            .collect();
        path.pop();
        path.reverse();
        path
    }

    /// The node with this `id`, or else at this path, if it is focusable.
    pub fn find(&self, key: &FocusKey) -> Option<usize> {
        self.find_in_scope(key, None)
    }

    /// The node with this `id`, or else at this path, if it is focusable and inside `scope`.
    pub fn find_in_scope(&self, key: &FocusKey, scope: Option<usize>) -> Option<usize> {
        let in_scope = |i: usize| scope.is_none_or(|s| self.subtree_contains(s, i));
        let found = match key {
            FocusKey::Id(id) => {
                (0..self.nodes.len()).find(|&i| in_scope(i) && self.nodes[i].id() == Some(id))
            }
            FocusKey::Path(path) => self
                .scope_focusables(scope)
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

fn path_step(node: &Node) -> usize {
    if node.kind == Kind::Nearby
        && let Some(pl) = node
            .attr(tag::NEARBY)
            .and_then(|a| Placement::from_wire(a.a))
    {
        return usize::MAX - (pl.to_wire() * MAX_NODES + node.nth);
    }
    node.nth
}

/// A node's attributes without its states, and the states: each marker with the decorations
/// after it. A count past the node's attributes, a marker inside a state, an unknown state or
/// an attribute that isn't a decoration refuses the frame.
fn split_states(i: usize, attrs: Vec<Attr>) -> Result<(Vec<Attr>, Vec<State>), String> {
    let mut own = Vec::with_capacity(attrs.len());
    let mut states = Vec::new();
    let mut rest = attrs.into_iter();
    while let Some(attr) = rest.next() {
        if attr.tag != tag::STATE {
            own.push(attr);
            continue;
        }
        if !(1..=3).contains(&attr.a) {
            return Err(format!("node {i} has a state {} that isn't one", attr.a));
        }
        let count = usize::try_from(attr.b)
            .map_err(|_| format!("node {i} has a state of {} attributes", attr.b))?;
        let mut decorations = Vec::with_capacity(count.min(MAX_ATTRS));
        for _ in 0..count {
            let d = rest
                .next()
                .ok_or_else(|| format!("node {i} has a state with more attributes than it has"))?;
            if !tag::decoration(d.tag) {
                return Err(format!(
                    "node {i} has attribute {} in a state, which isn't a decoration",
                    d.tag
                ));
            }
            decorations.push(d);
        }
        states.push((attr.a, decorations));
    }
    Ok((own, states))
}

/// A link has its URL (tag 67) and an image its source (68), each once and at most
/// `links::MAX_URL` bytes, and no other node has those tags or a description (69), as the
/// browser's shim checks.
fn addresses(i: usize, kind: Kind, attrs: &[Attr]) -> Result<(), String> {
    let count = |t: u8| attrs.iter().filter(|a| a.tag == t).count();
    for (t, want) in [
        (tag::URL, usize::from(kind == Kind::Link)),
        (tag::SRC, usize::from(kind == Kind::Image)),
    ] {
        if count(t) != want {
            return Err(format!(
                "node {i} ({kind:?}) has {} attributes {t}, not {want}",
                count(t)
            ));
        }
    }
    if count(tag::DESCRIPTION) > usize::from(kind == Kind::Image) {
        return Err(format!(
            "node {i} ({kind:?}) has a description it can't have"
        ));
    }
    if attrs
        .iter()
        .any(|a| (a.tag == tag::URL || a.tag == tag::SRC) && a.text.len() > crate::links::MAX_URL)
    {
        return Err(format!(
            "node {i} has a URL over {} bytes",
            crate::links::MAX_URL
        ));
    }
    Ok(())
}

/// The attributes of `Input.pressed` and `Region` hold values they can have, on any node. On a
/// node they say nothing about they are left out, with a warning: an app must not break on them.
fn meanings(i: usize, kind: Kind, attrs: &mut Vec<Attr>) -> Result<(), String> {
    for a in attrs.iter() {
        let valid = match a.tag {
            tag::PRESSED => (a.a == 0 || a.a == 1) && a.b == 0,
            tag::CURRENT => a.a == 1 && a.b == 0,
            tag::REGION => match a.a {
                1..=4 => a.b == 0,
                5 => (1..=6).contains(&a.b),
                _ => false,
            },
            _ => true,
        };
        if !valid {
            return Err(format!(
                "node {i} ({kind:?}) has attribute {} with {} and {}",
                a.tag, a.a, a.b
            ));
        }
    }
    let container = matches!(
        kind,
        Kind::El | Kind::Row | Kind::WrappedRow | Kind::Column | Kind::Paragraph
    );
    attrs.retain(|a| {
        let (bit, name, fits) = match a.tag {
            tag::PRESSED => (0, "Input.pressed", kind == Kind::Button),
            tag::CURRENT => (1, "Region.current", kind == Kind::Link),
            tag::REGION => (2, "a Region", container),
            tag::NAME => (
                3,
                "Region.description",
                container || matches!(kind, Kind::Button | Kind::Link),
            ),
            _ => return true,
        };
        // Once per attribute: the same view comes with every frame.
        static WARNED: AtomicU8 = AtomicU8::new(0);
        if !fits && WARNED.fetch_or(1 << bit, Ordering::Relaxed) & (1 << bit) == 0 {
            tracing::warn!(
                node = i,
                "{name} says nothing about a {kind:?}, so it is left out"
            );
        }
        fits
    });
    Ok(())
}

fn allowed_children(kind: Kind) -> Option<usize> {
    match kind {
        Kind::None | Kind::Text | Kind::Image => Some(0),
        Kind::El | Kind::Button | Kind::Nearby | Kind::Link | Kind::RadioOption => Some(1),
        Kind::TextInput | Kind::Checkbox => Some(2),
        Kind::Row
        | Kind::WrappedRow
        | Kind::Column
        | Kind::Paragraph
        | Kind::Table
        | Kind::RadioGroup => None,
    }
}

fn check_arity(idx: usize, out: &[Node]) -> Result<(), String> {
    let node = &out[idx];
    if let Some(expected) = allowed_children(node.kind)
        && node.children.len() != expected
    {
        return Err(format!(
            "node {idx} ({:?}) has {} children",
            node.kind,
            node.children.len()
        ));
    }
    if node.kind == Kind::RadioGroup {
        check_radio(idx, out)?;
    }
    Ok(())
}

/// A radio option has its handler (tag 71) and whether it has the chosen value (62), a group
/// which option is chosen (70), each once, and no other node has 70 or 71. As the browser's shim
/// checks.
fn radio_tags(i: usize, kind: Kind, attrs: &[Attr]) -> Result<(), String> {
    for (t, on) in [
        (tag::RADIO, Kind::RadioGroup),
        (tag::ON_SELECT, Kind::RadioOption),
    ] {
        let count = attrs.iter().filter(|a| a.tag == t).count();
        if count != usize::from(kind == on) {
            return Err(format!("node {i} ({kind:?}) has {count} attributes {t}"));
        }
    }
    if kind != Kind::RadioOption {
        return Ok(());
    }
    let valid = attrs.len() == 2
        && attrs.iter().any(|a| a.tag == tag::ON_SELECT && a.a >= 0)
        && attrs
            .iter()
            .any(|a| a.tag == tag::CHECKED && (a.a == 0 || a.a == 1));
    if !valid {
        return Err(format!("node {i} is not a valid radio option"));
    }
    Ok(())
}

/// A radio group is a label and then options only, and the one it says is chosen is the first
/// that has the chosen value.
fn check_radio(idx: usize, out: &[Node]) -> Result<(), String> {
    let node = &out[idx];
    let is_option = |&c: &usize| out[c].kind == Kind::RadioOption;
    if node.children.first().is_none_or(is_option) || !node.options().iter().all(is_option) {
        return Err(format!("node {idx} is not a label with radio options"));
    }
    let first = node
        .options()
        .iter()
        .position(|&c| out[c].attr(tag::CHECKED).is_some_and(|a| a.a == 1));
    let says = node.attr(tag::RADIO).map_or((-1, 0), |a| (a.a, a.b));
    if says.0 != first.map_or(-1, |n| n as i64) || !(0..=1).contains(&says.1) {
        return Err(format!(
            "node {idx} has the radio option {} chosen, and that isn't so",
            says.0
        ));
    }
    Ok(())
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
    // Open nodes: their index and how many children (regular + nearby) they still wait for.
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
        let (mut own, states) = split_states(i, own)?;
        addresses(i, kind, &own)?;
        radio_tags(i, kind, &own)?;
        meanings(i, kind, &mut own)?;
        let parent = open.last().map(|&(p, _)| p);
        if kind == Kind::RadioOption && parent.is_none_or(|p| out[p].kind != Kind::RadioGroup) {
            return Err(format!("node {i} is a radio option outside a group"));
        }
        let placement = if kind == Kind::Nearby {
            let Some(p) = parent else {
                return Err(format!("node {i} (Nearby) cannot be the frame root"));
            };
            if matches!(
                out[p].kind,
                Kind::None | Kind::Text | Kind::Nearby | Kind::RadioOption
            ) {
                return Err(format!(
                    "node {i} (Nearby) cannot attach to {:?}",
                    out[p].kind
                ));
            }
            if size != 1 {
                return Err(format!("node {i} (Nearby) must have 1 child, has {size}"));
            }
            if own.len() != 1 || own[0].tag != tag::NEARBY {
                return Err(format!(
                    "node {i} (Nearby) must have exactly one NEARBY attribute"
                ));
            }
            let code = own[0].a;
            Some(
                Placement::from_wire(code)
                    .ok_or_else(|| format!("node {i} (Nearby) has invalid placement {code}"))?,
            )
        } else {
            None
        };
        let nth = match open.last_mut() {
            Some((p, waiting)) => {
                *waiting -= 1;
                let p = *p;
                if let Some(pl) = placement {
                    let nth = out[p].nearby.iter().filter(|&&(x, _)| x == pl).count();
                    out[p].nearby.push((pl, i));
                    nth
                } else {
                    if !out[p].nearby.is_empty() {
                        return Err(format!(
                            "node {i} ({kind:?}) cannot follow a Nearby child of node {p}"
                        ));
                    }
                    let nth = out[p].children.len();
                    out[p].children.push(i);
                    nth
                }
            }
            None => 0,
        };
        out.push(Node {
            kind,
            text: text.to_string(),
            attrs: own,
            states,
            children: Vec::new(),
            nearby: Vec::new(),
            parent,
            nth,
        });
        if size > 0 {
            if size > MAX_NODES as u64 {
                return Err(format!("node {i} has {size} children"));
            }
            open.push((i, size));
            if open.len() > MAX_DEPTH {
                return Err(format!("the frame nests deeper than {MAX_DEPTH}"));
            }
        } else {
            check_arity(i, &out)?;
        }
        while let Some(&(top, 0)) = open.last() {
            open.pop();
            check_arity(top, &out)?;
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
    fn states_are_kept_apart_from_the_attributes() {
        let attrs = [
            (tag::BACKGROUND, 1, 0, ""),
            (tag::STATE, 2, 2, ""),
            (tag::BACKGROUND, 2, 0, ""),
            (tag::BOLD, 700, 0, ""),
            (tag::STATE, 1, 0, ""),
            (tag::ID, 0, 0, "x"),
        ];
        let tree = build(&[(1, 1, 6, ""), (5, 0, 0, "a")], &attrs).unwrap();
        let node = &tree[0];
        assert_eq!(node.attr(tag::BACKGROUND).map(|a| a.a), Some(1));
        assert_eq!(node.attrs.len(), 2);
        assert_eq!(node.states.len(), 2);
        assert_eq!(node.states[0].0, 2);
        assert_eq!(
            node.states[0].1.iter().map(|a| a.tag).collect::<Vec<_>>(),
            [tag::BACKGROUND, tag::BOLD]
        );
        assert!(node.states[1].1.is_empty());
    }

    #[test]
    fn refuses_broken_frames() {
        assert!(build(&[], &[]).is_err());
        assert!(build(&[(3, 2, 0, ""), (5, 0, 0, "a")], &[]).is_err());
        assert!(build(&[(5, 0, 0, "a"), (5, 0, 0, "b")], &[]).is_err());
        assert!(build(&[(12, 0, 0, "")], &[]).is_err());
        // States: a count past the node's attributes, a non-decoration, an unknown state.
        assert!(
            build(
                &[(5, 0, 2, "a")],
                &[(tag::STATE, 1, 2, ""), (tag::BACKGROUND, 1, 0, "")]
            )
            .is_err()
        );
        assert!(
            build(
                &[(5, 0, 2, "a")],
                &[(tag::STATE, 1, 1, ""), (tag::WIDTH, 1, 0, "")]
            )
            .is_err()
        );
        assert!(
            build(
                &[(5, 0, 2, "a")],
                &[(tag::STATE, 4, 1, ""), (tag::BACKGROUND, 1, 0, "")]
            )
            .is_err()
        );
        assert!(
            build(
                &[(5, 0, 2, "a")],
                &[(tag::STATE, 1, 1, ""), (tag::STATE, 1, 0, "")]
            )
            .is_err()
        );
        // A wrapped row (11) is a kind like a row.
        assert!(build(&[(11, 1, 0, ""), (5, 0, 0, "a")], &[]).is_ok());
        // A link (12) has one label and one URL; an image (13) no children, one source and
        // at most one description; no other node has those tags (#364).
        let link = build(
            &[(12, 1, 1, ""), (5, 0, 0, "a")],
            &[(tag::URL, 0, 0, "#/x")],
        )
        .unwrap();
        assert!(link[0].focusable());
        assert!(build(&[(12, 1, 0, ""), (5, 0, 0, "a")], &[]).is_err());
        assert!(build(&[(12, 0, 1, "")], &[(tag::URL, 0, 0, "#/x")]).is_err());
        assert!(
            build(
                &[(12, 1, 2, ""), (5, 0, 0, "a")],
                &[(tag::URL, 0, 0, "#/x"), (tag::URL, 0, 0, "#/y")]
            )
            .is_err()
        );
        let long = format!("#{}", "x".repeat(crate::links::MAX_URL));
        assert!(
            build(
                &[(12, 1, 1, ""), (5, 0, 0, "a")],
                &[(tag::URL, 0, 0, long.as_str())]
            )
            .is_err()
        );
        assert!(
            build(
                &[(13, 0, 2, "")],
                &[
                    (tag::SRC, 0, 0, "assets/a.png"),
                    (tag::DESCRIPTION, 0, 0, "A")
                ]
            )
            .is_ok()
        );
        assert!(build(&[(13, 0, 1, "")], &[(tag::DESCRIPTION, 0, 0, "A")]).is_err());
        assert!(
            build(
                &[(13, 1, 1, ""), (5, 0, 0, "a")],
                &[(tag::SRC, 0, 0, "assets/a.png")]
            )
            .is_err()
        );
        assert!(build(&[(5, 0, 1, "a")], &[(tag::URL, 0, 0, "#/x")]).is_err());
        assert!(build(&[(1, 1, 1, ""), (5, 0, 0, "a")], &[(tag::SRC, 0, 0, "x")]).is_err());
        assert!(build(&[(5, 0, 1, "a")], &[(tag::DESCRIPTION, 0, 0, "x")]).is_err());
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

    /// A group with a label and an option per flag, whether it has the chosen value.
    fn radio(says: i64, across: i64, same: &[i64]) -> Result<Vec<Node>, String> {
        let mut nodes = vec![(14, 1 + same.len() as u64, 2, ""), (5, 0, 0, "Size")];
        let mut attrs = vec![(tag::RADIO, says, across, ""), (tag::LABEL, 2, 0, "")];
        for (i, &s) in same.iter().enumerate() {
            nodes.extend([(15, 1, 2, ""), (5, 0, 0, "o")]);
            attrs.extend([(tag::ON_SELECT, i as i64, 0, ""), (tag::CHECKED, s, 0, "")]);
        }
        build(&nodes, &attrs)
    }

    #[test]
    fn a_radio_group_is_one_stop_and_says_which_option_is_chosen() {
        let tree = radio(1, 0, &[0, 1, 1]).unwrap();
        assert_eq!(tree[0].options(), [2, 4, 6]);
        assert_eq!(tree[0].entry(), 1);
        let frame = Frame {
            number: 1,
            nodes: tree,
            error: None,
        };
        assert_eq!(frame.focusables(), [0]);
        assert_eq!(radio(-1, 1, &[0, 0]).unwrap()[0].entry(), 0);
        // An empty group is no stop.
        assert!(!radio(-1, 0, &[]).unwrap()[0].focusable());
    }

    #[test]
    fn refuses_a_broken_radio_group() {
        // The chosen option past the end, below -1, not the first with the value, or none said.
        for (says, same) in [
            (2, &[0, 1][..]),
            (-2, &[0, 0]),
            (1, &[1, 1]),
            (-1, &[1, 0]),
            (0, &[0, 0]),
            (0, &[]),
        ] {
            assert!(radio(says, 0, same).is_err(), "{says} {same:?}");
        }
        assert!(radio(-1, 2, &[0]).is_err());
        assert!(radio(0, 0, &[2]).is_err());
        let group = [(tag::RADIO, -1, 0, "")];
        let option = [(tag::ON_SELECT, 0, 0, ""), (tag::CHECKED, 0, 0, "")];
        let with = |more: &[(u8, i64, i64, &'static str)]| [&group[..], more].concat();
        let label = (5, 0, 0, "a");
        // No label, an option in its place, and something else among the options.
        assert!(build(&[(14, 0, 1, "")], &group).is_err());
        assert!(build(&[(14, 1, 1, ""), (15, 1, 2, ""), label], &with(&option)).is_err());
        assert!(build(&[(14, 2, 1, ""), label, label], &group).is_err());
        // An option on its own, without a handler, with a wrong one, or with more.
        assert!(build(&[(15, 1, 2, ""), label], &option).is_err());
        let one = |n, attrs: &[(u8, i64, i64, &'static str)]| {
            build(
                &[(14, 2, 1, ""), label, (15, 1, n, ""), label],
                &with(attrs),
            )
        };
        assert!(one(2, &option).is_ok());
        assert!(one(1, &option[1..]).is_err());
        assert!(one(1, &option[..1]).is_err());
        assert!(one(2, &[(tag::ON_SELECT, -1, 0, ""), option[1]]).is_err());
        assert!(one(3, &[option[0], option[1], (tag::ID, 0, 0, "x")]).is_err());
        // The tags of a group and an option on another node.
        assert!(build(&[(5, 0, 1, "a")], &group).is_err());
        assert!(build(&[(5, 0, 1, "a")], &option[..1]).is_err());
        assert!(build(&[(14, 1, 2, ""), label], &with(&group)).is_err());
    }

    #[test]
    fn reads_states_and_regions_and_leaves_out_what_says_nothing() {
        let own = |kind: u8, size: u64, attrs: &[(u8, i64, i64, &str)]| {
            let mut nodes = vec![(kind, size, attrs.len() as u64, "")];
            nodes.extend((0..size).map(|_| (5, 0, 0, "a")));
            build(&nodes, attrs).map(|t| t[0].attrs.iter().map(|a| a.tag).collect::<Vec<_>>())
        };
        let all = |more: &[(u8, i64, i64, &'static str)]| {
            [
                more,
                &[
                    (tag::PRESSED, 1, 0, ""),
                    (tag::CURRENT, 1, 0, ""),
                    (tag::REGION, 5, 6, ""),
                    (tag::NAME, 0, 0, "n"),
                ],
            ]
            .concat()
        };
        for kind in [1, 2, 3, 4, 11] {
            assert_eq!(own(kind, 1, &all(&[])), Ok(vec![tag::REGION, tag::NAME]));
        }
        assert_eq!(own(6, 1, &all(&[])), Ok(vec![tag::PRESSED, tag::NAME]));
        let url = (tag::URL, 0, 0, "#/");
        assert_eq!(
            own(12, 1, &all(&[url])),
            Ok(vec![tag::URL, tag::CURRENT, tag::NAME])
        );
        assert_eq!(own(8, 2, &all(&[])), Ok(vec![]));
        assert_eq!(own(9, 0, &all(&[])), Ok(vec![]));
        assert_eq!(
            own(13, 0, &all(&[(tag::SRC, 0, 0, "a.png")])),
            Ok(vec![tag::SRC])
        );
        // Values they can't have refuse the frame, also on a node they say nothing about.
        for wrong in [
            (tag::PRESSED, 2, 0, ""),
            (tag::PRESSED, -1, 0, ""),
            (tag::PRESSED, 1, 1, ""),
            (tag::CURRENT, 0, 0, ""),
            (tag::CURRENT, 2, 0, ""),
            (tag::REGION, 0, 0, ""),
            (tag::REGION, 6, 0, ""),
            (tag::REGION, 1, 1, ""),
            (tag::REGION, 5, 0, ""),
            (tag::REGION, 5, 7, ""),
        ] {
            assert!(own(1, 1, &[wrong]).is_err(), "{wrong:?}");
            assert!(own(6, 1, &[wrong]).is_err(), "{wrong:?}");
        }
    }

    #[test]
    fn parses_nearby_and_refuses_invalid_nearby_shapes() {
        // Valid: El(1 regular child + 1 inFront nearby child holding a button).
        let nodes = [
            (1, 2, 0, ""),   // 0: El
            (5, 0, 0, "bg"), // 1: regular child
            (10, 1, 1, ""),  // 2: Nearby wrapper (inFront)
            (6, 1, 1, ""),   // 3: Button
            (5, 0, 0, "ok"), // 4: label
        ];
        let attrs = [(tag::NEARBY, 1, 0, ""), (tag::ON_CLICK, 0, 0, "")];
        let tree = build(&nodes, &attrs).unwrap();
        assert_eq!(tree[0].children, vec![1]);
        assert_eq!(tree[0].nearby, vec![(Placement::InFront, 2)]);
        assert_eq!(tree[2].children, vec![3]);
        let frame = Frame {
            number: 1,
            nodes: tree,
            error: None,
        };
        assert_eq!(frame.active_scope(), Some(2));
        assert_eq!(frame.scope_focusables(Some(2)), vec![3]);
        assert_eq!(frame.ancestry_in_scope(3, Some(2)), vec![3, 2]);

        // Refused: Nearby at root.
        assert!(
            build(
                &[(10, 1, 1, ""), (5, 0, 0, "x")],
                &[(tag::NEARBY, 1, 0, "")]
            )
            .unwrap_err()
            .contains("root")
        );
        // Refused: bad placement code.
        assert!(
            build(
                &[(3, 1, 0, ""), (10, 1, 1, ""), (5, 0, 0, "x")],
                &[(tag::NEARBY, 6, 0, "")]
            )
            .unwrap_err()
            .contains("placement")
        );
        // Refused: bad arity (size != 1, attrs != 1, wrong tag).
        assert!(build(&[(3, 1, 0, ""), (10, 0, 1, "")], &[(tag::NEARBY, 1, 0, "")]).is_err());
        assert!(
            build(
                &[
                    (3, 1, 0, ""),
                    (10, 2, 1, ""),
                    (5, 0, 0, "a"),
                    (5, 0, 0, "b")
                ],
                &[(tag::NEARBY, 1, 0, "")]
            )
            .is_err()
        );
        assert!(build(&[(3, 1, 0, ""), (10, 1, 0, ""), (5, 0, 0, "x")], &[]).is_err());
        assert!(
            build(
                &[(3, 1, 0, ""), (10, 1, 1, ""), (5, 0, 0, "x")],
                &[(tag::ID, 0, 0, "nope")]
            )
            .is_err()
        );
        // Refused: El with 0 regular children and 1 Nearby child.
        assert!(
            build(
                &[(1, 1, 0, ""), (10, 1, 1, ""), (5, 0, 0, "x")],
                &[(tag::NEARBY, 1, 0, "")]
            )
            .is_err()
        );
        // Refused: nesting deeper than MAX_DEPTH through Nearby wrappers.
        let mut deep_nodes = Vec::new();
        let mut deep_attrs = Vec::new();
        for _ in 0..=MAX_DEPTH {
            deep_nodes.push((3, 1, 0, ""));
            deep_nodes.push((10, 1, 1, ""));
            deep_attrs.push((tag::NEARBY, 1, 0, ""));
        }
        deep_nodes.push((5, 0, 0, "x"));
        assert!(
            build(&deep_nodes, &deep_attrs)
                .unwrap_err()
                .contains("deeper")
        );
    }

    #[test]
    fn in_front_scopes_excludes_non_focusable_and_orders_nested_dialogs() {
        let nodes = vec![
            (3, 3, 0, ""),  // 0: root Column (3 nearby children)
            (10, 1, 1, ""), // 1: nearby InFront (toast, non-focusable)
            (5, 0, 0, "ok"),
            (10, 1, 1, ""), // 3: nearby InFront (outer dialog, focusable)
            (1, 2, 0, ""),  // 4: outer dialog El (1 regular child + 1 nested nearby)
            (6, 1, 1, ""),  // 5: outer button (focusable)
            (5, 0, 0, "outer"),
            (10, 1, 1, ""), // 7: nearby InFront (nested dialog, focusable)
            (6, 1, 1, ""),  // 8: nested button (focusable)
            (5, 0, 0, "inner"),
            (10, 1, 1, ""), // 10: nearby InFront (second toast, non-focusable)
            (5, 0, 0, "done"),
        ];
        let attrs = vec![
            (tag::NEARBY, 1, 0, ""),
            (tag::NEARBY, 1, 0, ""),
            (tag::ON_CLICK, 0, 0, ""),
            (tag::NEARBY, 1, 0, ""),
            (tag::ON_CLICK, 1, 0, ""),
            (tag::NEARBY, 1, 0, ""),
        ];
        let tree = build(&nodes, &attrs).expect("valid frame");
        let frame = Frame {
            number: 1,
            nodes: tree,
            error: None,
        };
        assert_eq!(frame.in_front_scopes(), vec![3, 7]);
        assert_eq!(frame.active_scope(), Some(7));
    }

    #[test]
    fn scope_and_nearby_focus_keys_ignore_regular_children_and_other_placements() {
        // Frame A: Column with 1 regular text child and 1 InFront dialog holding 1 un-id'd button.
        let frame_a = Frame {
            number: 1,
            nodes: build(
                &[
                    (3, 2, 0, ""),  // 0: Column
                    (5, 0, 0, "a"), // 1: regular row 0
                    (10, 1, 1, ""), // 2: Nearby InFront
                    (6, 1, 1, ""),  // 3: un-id'd button
                    (5, 0, 0, "ok"),
                ],
                &[(tag::NEARBY, 1, 0, ""), (tag::ON_CLICK, 0, 0, "")],
            )
            .expect("valid frame A"),
            error: None,
        };
        // Frame B: Column with 3 regular text children, a BehindContent sibling, and the same InFront dialog.
        let frame_b = Frame {
            number: 2,
            nodes: build(
                &[
                    (3, 5, 0, ""),   // 0: Column
                    (5, 0, 0, "a"),  // 1: regular row 0
                    (5, 0, 0, "b"),  // 2: regular row 1
                    (5, 0, 0, "c"),  // 3: regular row 2
                    (10, 1, 1, ""),  // 4: Nearby BehindContent
                    (5, 0, 0, "bg"), // 5
                    (10, 1, 1, ""),  // 6: Nearby InFront
                    (6, 1, 1, ""),   // 7: un-id'd button
                    (5, 0, 0, "ok"),
                ],
                &[
                    (tag::NEARBY, 0, 0, ""),
                    (tag::NEARBY, 1, 0, ""),
                    (tag::ON_CLICK, 0, 0, ""),
                ],
            )
            .expect("valid frame B"),
            error: None,
        };

        assert_eq!(frame_a.scope_key(2), frame_b.scope_key(6));
        assert_eq!(frame_a.key(3), frame_b.key(7));
        assert_eq!(frame_b.find_in_scope(&frame_a.key(3), Some(6)), Some(7));

        // Regular child after a Nearby child on the same parent is refused.
        assert!(
            build(
                &[
                    (3, 2, 0, ""),
                    (10, 1, 1, ""),
                    (5, 0, 0, "x"),
                    (5, 0, 0, "late")
                ],
                &[(tag::NEARBY, 1, 0, "")]
            )
            .unwrap_err()
            .contains("cannot follow a Nearby child")
        );
    }
}
