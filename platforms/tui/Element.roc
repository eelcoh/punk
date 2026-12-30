## What the screen shows, as elm-ui's `Element` (ADR 0027): elements with
## attributes, laid out by the same rules in the terminal and in the browser.
##
##     view : Model -> Element Msg
##     view model =
##         Element.column [ Element.width Element.fill, Element.spacing 16 ]
##             [ Element.el [ Font.bold ] (Element.text "Counter")
##             , Input.button [ Border.width 1 ]
##                 { onPress = Just Increment, label = Element.text "+" }
##             ]
##
## Lengths are pixels. The terminal draws 8 px as one column and 16 px as one
## row (half up, at least 1 when not 0).
##
## (In this file the arguments are in Roc's order: punk passes the value a
## function works on last, so `Element.el attrs child` is `el(child, attrs)`
## here, and `Element.paddingXY 8 0` is `padding_xy(0, 8)`.)
##
## This file is shared by the UI platforms: the copy in each platform must
## match `platforms/ui/element/` (see `test/ui/sync.sh`).
Element(msg) := [
    None,
    Text(Str),
    Node(U8, List(Element.Attribute(msg)), List(Element(msg)), Str),
].{

    ## Something about an element: its size, its look, or what it does.
    Attribute(msg) : [Plain(U8, I64, I64, Str), Event(U8, Element.Handler(msg)), Nearby(I64, Element(msg)), State(I64, List({ a : I64, b : I64, tag : U8, text : Str }))]

    ## What an event attribute turns into a message: plain (a click), the new
    ## text of an input, the new state of a checkbox, or a key it may use.
    Handler(msg) : [
        Msg(msg),
        Change(Str -> msg),
        Toggle(Bool -> msg),
        Key(Element.Key -> [Just(msg), Nothing]),
    ]

    ## A length: `fill`, `shrink`, `px n` or `fillPortion n`, maybe with a
    ## `minimum` and a `maximum` (in pixels; 0 is none).
    Length : { kind : I64, max : I64, min : I64, value : I64 }

    ## A colour, as `rgb255 r g b` or `rgba r g b alpha` (alpha from 0,
    ## invisible, to 255, opaque).
    Color : { alpha : I64, blue : I64, green : I64, red : I64 }

    ## A key. `Char "a"` is a character with shift already applied (`"A"`,
    ## not `"a"` and shift), `Ctrl "c"` and `Alt "x"` a character with that
    ## modifier held.
    Key : [
        Char(Str),
        Ctrl(Str),
        Alt(Str),
        Enter,
        Esc,
        Backspace,
        Delete,
        Tab,
        BackTab,
        Up,
        Down,
        Left,
        Right,
        Home,
        End,
        PageUp,
        PageDown,
        Insert,
        F(I64),
    ]

    # --- Elements ---------------------------------------------------------

    ## Nothing. (A function here, so that it can be an element of any
    ## message: punk writes `Element.none`.)
    none : () -> Element(msg)
    none = || None

    ## Text. In a `fill` parent it wraps at the parent's width; elsewhere it
    ## is cut with `…`.
    text : Str -> Element(msg)
    text = |t| Text(t)

    ## One element with attributes.
    el : Element(msg), List(Element.Attribute(msg)) -> Element(msg)
    el = |child, attrs| Node(1, attrs, [child], "")

    ## Elements beside each other.
    row : List(Element(msg)), List(Element.Attribute(msg)) -> Element(msg)
    row = |children, attrs| Node(2, attrs, children, "")

    ## Elements beside each other that wrap to a new line where the row is
    ## full (as elm-ui's `wrappedRow`; `spacingXY x y` spaces the lines).
    wrapped_row : List(Element(msg)), List(Element.Attribute(msg)) -> Element(msg)
    wrapped_row = |children, attrs| Node(11, attrs, children, "")

    ## Elements above each other.
    column : List(Element(msg)), List(Element.Attribute(msg)) -> Element(msg)
    column = |children, attrs| Node(3, attrs, children, "")

    ## Pieces of text that wrap as one flow.
    paragraph : List(Element(msg)), List(Element.Attribute(msg)) -> Element(msg)
    paragraph = |children, attrs| Node(4, attrs, children, "")

    ## A link: its label, and the address it goes to (ADR 0027, amendment
    ## "links and images"). The address is a fragment route (`#/teams/3`),
    ## a page of the app's own site (`/help`), `mailto:...` when punk.toml
    ## says `mailto = true`, or an `https://` address whose origin is in
    ## `[capabilities.links] allow`. Any other address leaves the label as
    ## text. In the terminal, Enter on a link hands its address to the
    ## program that runs the app.
    link : { label : Element(msg), url : Str }, List(Element.Attribute(msg)) -> Element(msg)
    link = |config, attrs| Node(12, List.append(attrs, Plain(67, 0, 0, config.url)), [config.label], "")

    ## A link that opens in a new tab of the browser.
    new_tab_link : { label : Element(msg), url : Str }, List(Element.Attribute(msg)) -> Element(msg)
    new_tab_link = |config, attrs| Node(12, List.append(attrs, Plain(67, 1, 0, config.url)), [config.label], "")

    ## An image: a file of `[assets]` (`assets/flags/nl.svg`) or an
    ## `https://` address whose origin is in `[capabilities.images] allow`.
    ## The description is for screen readers and for the terminal, which
    ## draws it in place of the image; `""` marks a decorative image.
    image : { description : Str, src : Str }, List(Element.Attribute(msg)) -> Element(msg)
    image = |config, attrs| Node(13, List.concat(attrs, [Plain(68, 0, 0, config.src), Plain(69, 0, 0, config.description)]), [], "")

    ## A column definition for `Element.table`.
    Column(record, msg) : { header : Element(msg), view : record -> Element(msg), width : Element.Length }

    ## A column definition for `Element.indexedTable`.
    IndexedColumn(record, msg) : { header : Element(msg), view : I64, record -> Element(msg), width : Element.Length }

    ## Rows of aligned columns, as elm-ui's `Element.table`.
    table : { columns : List(Element.Column(record, msg)), data : List(record) }, List(Element.Attribute(msg)) -> Element(msg)
    table = |config, attrs| {
        indexed_columns = List.map(
            config.columns,
            |col| { header: col.header, view: |_, item| (col.view)(item), width: col.width },
        )
        indexed_table({ columns: indexed_columns, data: config.data }, attrs)
    }

    ## Rows of aligned columns with each row's 0-based index, as elm-ui's
    ## `Element.indexedTable`.
    indexed_table : { columns : List(Element.IndexedColumn(record, msg)), data : List(record) }, List(Element.Attribute(msg)) -> Element(msg)
    indexed_table = |config, attrs| {
        if List.is_empty(config.columns) {
            Node(9, attrs, [], "")
        } else {
            header_cells = List.map(config.columns, |col| Node(1, [width(col.width)], [col.header], ""))
            header_row = Node(2, [], header_cells, "")
            data_rows = List.map_with_index(
                config.data,
                |item, idx| {
                    i = idx.to_i64_wrap()
                    cells = List.map(config.columns, |col| (col.view)(i, item))
                    Node(2, [], cells, "")
                },
            )
            Node(9, attrs, List.prepend(data_rows, header_row), "")
        }
    }

    ## The same element, its messages wrapped: for a part of the app with its
    ## own messages, as Elm's `Element.map`.
    map : Element(a), (a -> b) -> Element(b)
    map = |element, f| match element {
        None => None
        Text(t) => Text(t)
        Node(kind, attrs, children, t) => Node(kind, List.map(attrs, |a| map_attribute(a, f)), List.map(children, |c| map(c, f)), t)
    }

    map_attribute : Element.Attribute(a), (a -> b) -> Element.Attribute(b)
    map_attribute = |attr, f| match attr {
        Plain(tag, a, b, t) => Plain(tag, a, b, t)
        Event(tag, h) => Event(tag, map_handler(h, f))
        Nearby(slot, elem) => Nearby(slot, map(elem, f))
        State(state, decos) => State(state, decos)
    }

    map_handler : Element.Handler(a), (a -> b) -> Element.Handler(b)
    map_handler = |handler, f| match handler {
        Msg(m) => Msg(f(m))
        Change(g) => Change(|t| f(g(t)))
        Toggle(g) => Toggle(|b| f(g(b)))
        Key(g) => Key(|k| match g(k) {
            Just(m) => Just(f(m))
            Nothing => Nothing
        })
    }

    # --- Size -------------------------------------------------------------

    width : Element.Length -> Element.Attribute(msg)
    width = |length| Plain(1, length.kind, length.value, sizes(length))

    height : Element.Length -> Element.Attribute(msg)
    height = |length| Plain(2, length.kind, length.value, sizes(length))

    ## The minimum and maximum travel with the length, as `min,max` text.
    sizes : Element.Length -> Str
    sizes = |length| "${length.min.to_str()},${length.max.to_str()}"

    ## As small as the content.
    shrink : Element.Length
    shrink = { kind: 0, value: 0, min: 0, max: 0 }

    ## What is left, shared with the other `fill` children.
    fill : Element.Length
    fill = { kind: 1, value: 1, min: 0, max: 0 }

    ## What is left, shared in proportion: `fillPortion 2` gets twice as much
    ## as `fill`.
    fill_portion : I64 -> Element.Length
    fill_portion = |n| { kind: 1, value: clamp(n, 1, 65535), min: 0, max: 0 }

    ## Exactly this many pixels.
    px : I64 -> Element.Length
    px = |n| { kind: 2, value: clamp(n, 0, 1048576), min: 0, max: 0 }

    ## At least this many pixels.
    minimum : Element.Length, I64 -> Element.Length
    minimum = |length, n| { ..length, min: clamp(n, 0, 1048576) }

    ## At most this many pixels.
    maximum : Element.Length, I64 -> Element.Length
    maximum = |length, n| { ..length, max: clamp(n, 0, 1048576) }

    # --- Space ------------------------------------------------------------

    padding : I64 -> Element.Attribute(msg)
    padding = |n| padding_each({ top: n, right: n, bottom: n, left: n })

    padding_xy : I64, I64 -> Element.Attribute(msg)
    padding_xy = |y, x| padding_each({ top: y, right: x, bottom: y, left: x })

    ## Padding per side; the wire packs top and right in one number, and
    ## bottom and left in the other.
    padding_each : { bottom : I64, left : I64, right : I64, top : I64 } -> Element.Attribute(msg)
    padding_each = |p| Plain(
        7,
        clamp(p.top, 0, 1048576) * 2097152 + clamp(p.right, 0, 1048576),
        clamp(p.bottom, 0, 1048576) * 2097152 + clamp(p.left, 0, 1048576),
        "",
    )

    ## Space between children.
    spacing : I64 -> Element.Attribute(msg)
    spacing = |n| spacing_xy(n, n)

    spacing_xy : I64, I64 -> Element.Attribute(msg)
    spacing_xy = |y, x| Plain(8, clamp(x, 0, 1048576), clamp(y, 0, 1048576), "")

    # --- Alignment --------------------------------------------------------

    align_left : () -> Element.Attribute(msg)
    align_left = || Plain(9, 0, 0, "")

    center_x : () -> Element.Attribute(msg)
    center_x = || Plain(9, 1, 0, "")

    align_right : () -> Element.Attribute(msg)
    align_right = || Plain(9, 2, 0, "")

    align_top : () -> Element.Attribute(msg)
    align_top = || Plain(10, 0, 0, "")

    center_y : () -> Element.Attribute(msg)
    center_y = || Plain(10, 1, 0, "")

    align_bottom : () -> Element.Attribute(msg)
    align_bottom = || Plain(10, 2, 0, "")

    # --- Scrolling, identity ----------------------------------------------

    ## The children scroll up and down when they don't fit; the one marked
    ## `inView` stays in sight.
    scrollbar_y : () -> Element.Attribute(msg)
    scrollbar_y = || Plain(11, 0, 0, "")

    ## The element its nearest `scrollbarY` ancestor keeps in sight.
    in_view : () -> Element.Attribute(msg)
    in_view = || Plain(12, 0, 0, "")

    ## A name for the element, for `Cmd.focus` and for keeping focus.
    id : Str -> Element.Attribute(msg)
    id = |name| Plain(13, 0, 0, name)

    # --- Nearby elements and overlays (ADR 0027 amendment) ----------------

    ## Placed behind the parent's content inside its border box.
    behind_content : Element(msg) -> Element.Attribute(msg)
    behind_content = |elem| Nearby(0, elem)

    ## Placed over the parent inside its border box; traps focus while it holds
    ## a focusable element.
    in_front : Element(msg) -> Element.Attribute(msg)
    in_front = |elem| Nearby(1, elem)

    ## Anchored directly above the parent's border box.
    above : Element(msg) -> Element.Attribute(msg)
    above = |elem| Nearby(2, elem)

    ## Anchored directly below the parent's border box.
    below : Element(msg) -> Element.Attribute(msg)
    below = |elem| Nearby(3, elem)

    ## Anchored directly to the left of the parent's border box.
    on_left : Element(msg) -> Element.Attribute(msg)
    on_left = |elem| Nearby(4, elem)

    ## Anchored directly to the right of the parent's border box.
    on_right : Element(msg) -> Element.Attribute(msg)
    on_right = |elem| Nearby(5, elem)

    # --- Colours ----------------------------------------------------------

    ## A colour from three numbers from 0 to 255.
    rgb255 : I64, I64, I64 -> Element.Color
    rgb255 = |blue, red, green| { red: clamp(red, 0, 255), green: clamp(green, 0, 255), blue: clamp(blue, 0, 255), alpha: 255 }

    ## A colour from three numbers from 0 to 255 and an alpha from 0 to 1.
    rgba255 : F64, I64, I64, I64 -> Element.Color
    rgba255 = |opacity, red, green, blue| { ..rgb255(blue, red, green), alpha: unit(opacity) }

    ## A colour from three numbers from 0 to 1.
    rgb : F64, F64, F64 -> Element.Color
    rgb = |blue, red, green| rgb255(unit(blue), unit(red), unit(green))

    ## A colour from four numbers from 0 to 1, the last its alpha.
    rgba : F64, F64, F64, F64 -> Element.Color
    rgba = |opacity, red, green, blue| { ..rgb(blue, red, green), alpha: unit(opacity) }

    unit : F64 -> I64
    unit = |x| if x <= 0.0 0 else if x >= 1.0 255 else match (x * 255.0).round_to_i64_try() {
        Ok(n) => n
        Err(_) => 0
    }

    ## The colour as one number, `0xTTRRGGBB` with `TT` its transparency
    ## (255 minus alpha), so that an opaque colour is `0xRRGGBB`.
    color_value : Element.Color -> I64
    color_value = |c| (255 - clamp(c.alpha, 0, 255)) * 16777216 + c.red * 65536 + c.green * 256 + c.blue

    ## Pixels as a whole number, saturating.
    whole : F64 -> I64
    whole = |x| if x <= -1048576.0 -1048576 else if x >= 1048576.0 1048576 else match x.round_to_i64_try() {
        Ok(n) => n
        Err(_) => 0
    }

    ## How opaque the element is, from 0 (invisible) to 1 (the browser
    ## only; the terminal draws it as it is).
    alpha : F64 -> Element.Attribute(msg)
    alpha = |x| Plain(15, clamp(whole(x * 1000.0), 0, 1000), 0, "")

    ## A pointer (hand) as the mouse cursor over the element (the browser
    ## only).
    pointer : () -> Element.Attribute(msg)
    pointer = || Plain(16, 0, 0, "")

    ## Cut off what the content draws outside the element. The terminal
    ## always does.
    clip : () -> Element.Attribute(msg)
    clip = || Plain(17, 3, 0, "")

    clip_x : () -> Element.Attribute(msg)
    clip_x = || Plain(17, 1, 0, "")

    clip_y : () -> Element.Attribute(msg)
    clip_y = || Plain(17, 2, 0, "")

    # --- States ------------------------------------------------------------

    ## Attributes that apply while the mouse is over the element (the
    ## browser only), as elm-ui's `mouseOver`. Only decorations count:
    ## colours, `Border.shadow` and its kin, `Element.alpha`, the font's
    ## weight, slant and lines. Others are left out.
    mouse_over : List(Element.Attribute(msg)) -> Element.Attribute(msg)
    mouse_over = |attrs| State(1, decorations(attrs))

    ## Attributes that apply while the element, or something in it, has the
    ## focus: in the terminal too.
    focused : List(Element.Attribute(msg)) -> Element.Attribute(msg)
    focused = |attrs| State(2, decorations(attrs))

    ## Attributes that apply while the mouse button is down on the element
    ## (the browser only).
    mouse_down : List(Element.Attribute(msg)) -> Element.Attribute(msg)
    mouse_down = |attrs| State(3, decorations(attrs))

    decorations : List(Element.Attribute(msg)) -> List({ a : I64, b : I64, tag : U8, text : Str })
    decorations = |attrs| List.keep_oks(
        attrs,
        |attr| match attr {
            Plain(tag, x, y, t) =>
                if decoration(tag) Ok({ a: x, b: y, tag, text: t }) else Err({})
            _ => Err({})
        },
    )

    ## The tags a state may change: alpha 15, font 20-24, background 30,
    ## border colour 41, shadow 46.
    decoration : U8 -> Bool
    decoration = |tag| tag == 15 or (tag >= 20 and tag <= 24) or tag == 30 or tag == 41 or tag == 46

    # --- For the other modules of the layer ---------------------------------

    ## An attribute with plain values (see the tags in `frame`).
    attribute : U8, I64, I64, Str -> Element.Attribute(msg)
    attribute = |tag, a, b, t| Plain(tag, a, b, t)

    ## An event attribute.
    event : U8, Element.Handler(msg) -> Element.Attribute(msg)
    event = |tag, handler| Event(tag, handler)

    ## An element of a kind the other modules make (a button, an input).
    node : U8, List(Element.Attribute(msg)), List(Element(msg)), Str -> Element(msg)
    node = |kind, attrs, children, t| Node(kind, attrs, children, t)

    clamp : I64, I64, I64 -> I64
    clamp = |n, low, high| if n < low low else if n > high high else n

    # --- The frame --------------------------------------------------------

    ## The element as the host reads it, with the format's version: the nodes in tree order (each with
    ## its kind, its number of children, its number of attributes and its
    ## text), the attributes of all nodes in the same order, and the handlers
    ## that event attributes point to by index. The format is version 6 of
    ## ADR 0027 (4 added the text input tags 65 and 66, #365, and links and
    ## images, #364; 5 radio groups, #646; 6 `Input.pressed` and `Region`, #647):
    ##
    ## - kinds: 0 none, 1 el, 2 row, 3 column, 4 paragraph, 5 text,
    ##   6 button, 7 text input, 8 checkbox, 9 table, 10 nearby,
    ##   11 wrapped row, 12 link, 13 image, 14 radio group (its label, then its
    ##   options), 15 radio option;
    ## - attribute tags: see `platforms/tui/host/src/frame.rs`.
    frame : Element(msg) -> { attrs : List({ a : I64, b : I64, tag : U8, text : Str }), handlers : List(Element.Handler(msg)), nodes : List({ attrs : U64, kind : U8, size : U64, text : Str }), version : U64 }
    frame = |element| {
        f = encode(element, { attrs: [], handlers: [], nodes: [] })
        { attrs: f.attrs, handlers: f.handlers, nodes: f.nodes, version: format_version }
    }

    ## The major version of the frame format. A host refuses a frame of a
    ## version it doesn't know.
    format_version : U64
    format_version = 6

    encode : Element(msg), { attrs : List({ a : I64, b : I64, tag : U8, text : Str }), handlers : List(Element.Handler(msg)), nodes : List({ attrs : U64, kind : U8, size : U64, text : Str }) } -> { attrs : List({ a : I64, b : I64, tag : U8, text : Str }), handlers : List(Element.Handler(msg)), nodes : List({ attrs : U64, kind : U8, size : U64, text : Str }) }
    encode = |element, acc| match element {
        None => { ..acc, nodes: List.append(acc.nodes, { attrs: 0, kind: 0, size: 0, text: "" }) }
        Text(t) => { ..acc, nodes: List.append(acc.nodes, { attrs: 0, kind: 5, size: 0, text: t }) }
        Node(kind, attrs, children, t) => {
            split = List.fold(
                attrs,
                { regular: [], nearby: [], extra: 0 },
                |s, attr| match attr {
                    Nearby(slot, elem) => { ..s, nearby: List.append(s.nearby, { slot, elem }) }
                    State(_, decos) => { ..s, regular: List.append(s.regular, attr), extra: s.extra + List.len(decos) }
                    _ => { ..s, regular: List.append(s.regular, attr) }
                },
            )
            with_attrs = List.fold(
                split.regular,
                {
                    ..acc,
                    nodes: List.append(
                        acc.nodes,
                        { attrs: List.len(split.regular) + split.extra, kind, size: List.len(children) + List.len(split.nearby), text: t },
                    ),
                },
                |a, attr| match attr {
                    Plain(tag, x, y, s) => { ..a, attrs: List.append(a.attrs, { a: x, b: y, tag, text: s }) }
                    Event(tag, handler) => {
                        attrs: List.append(a.attrs, { a: List.len(a.handlers).to_i64_wrap(), b: 0, tag, text: "" }),
                        handlers: List.append(a.handlers, handler),
                        nodes: a.nodes,
                    }
                    Nearby(_, _) => a
                    # A state is a marker (tag 18: `a` the state, `b` how many follow) and
                    # the decorations it applies.
                    State(state, decos) => {
                        ..a,
                        attrs: List.concat(
                            List.append(a.attrs, { a: state, b: List.len(decos).to_i64_wrap(), tag: 18, text: "" }),
                            decos,
                        ),
                    }
                },
            )
            with_children = List.fold(children, with_attrs, |a, child| encode(child, a))
            List.fold(
                split.nearby,
                with_children,
                |a, entry| encode(
                    entry.elem,
                    {
                        nodes: List.append(a.nodes, { attrs: 1, kind: 10, size: 1, text: "" }),
                        attrs: List.append(a.attrs, { a: entry.slot, b: 0, tag: 14, text: "" }),
                        handlers: a.handlers,
                    },
                ),
            )
        }
    }
}
