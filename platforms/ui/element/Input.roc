import Element

## Things to press and fill in, as elm-ui's `Input`. They can get focus (Tab
## moves it). In the terminal Enter or Space presses a button, Space ticks a
## checkbox, the arrows choose in a radio group, and a text input is edited
## where it is: the platform keeps the cursor, as a browser does.
##
##     Input.text []
##         { onChange = SearchChanged
##         , text = model.search
##         , placeholder = Just (Input.placeholder [] (Element.text "Search"))
##         , label = Input.labelLeft [] (Element.text "Find: ")
##         }
##
## Not as in elm-ui: in the browser the `Element.height` of an input includes a
## `labelAbove`.
##
## (Arguments in Roc's order, as in `Element.roc`.)
Input := [].{
    ## What an input is called, and where that is drawn.
    Label(msg) : { attrs : List(Element.Attribute(msg)), element : Element(msg), position : I64, text : Str }

    ## What an empty text input shows.
    Placeholder(msg) : { attrs : List(Element.Attribute(msg)), element : Element(msg) }

    ## A button. With `onPress = Nothing` it is drawn but does nothing.
    button : { label : Element(msg), on_press : [Just(msg), Nothing] }, List(Element.Attribute(msg)) -> Element(msg)
    button = |b, attrs| {
        events = match b.on_press {
            Just(msg) => [Element.event(50, Msg(msg))]
            Nothing => []
        }
        Element.node(6, List.concat(attrs, events), [b.label], "")
    }

    ## On a button that switches something: whether it is on now. A screen
    ## reader says so, and the terminal draws `[on]` or `[off]` before the
    ## label, so keep the label the same ("Bold"). It is only what the button
    ## shows: the model changes it, on `onPress`. Not in elm-ui.
    pressed : Bool -> Element.Attribute(msg)
    pressed = |on| Element.attribute(72, if on 1 else 0, 0, "")

    ## A line of text to edit. Every change is a message with the new text;
    ## the model keeps it and gives it back as `text`.
    text : { label : Input.Label(msg), on_change : Str -> msg, placeholder : [Just(Input.Placeholder(msg)), Nothing], text : Str }, List(Element.Attribute(msg)) -> Element(msg)
    text = |t, attrs| field(0, 0, t, attrs)

    ## Text over several lines, such as a comment. Enter starts a new line;
    ## `spellcheck` asks the browser to mark misspelled words (the terminal
    ## has none). It grows with its text unless it has a height.
    multiline : { label : Input.Label(msg), on_change : Str -> msg, placeholder : [Just(Input.Placeholder(msg)), Nothing], spellcheck : Bool, text : Str }, List(Element.Attribute(msg)) -> Element(msg)
    multiline = |t, attrs| field(1, if t.spellcheck 2 else 0, { label: t.label, on_change: t.on_change, placeholder: t.placeholder, text: t.text }, attrs)

    ## A password the user already has, to log in. Its characters are
    ## hidden unless `show` is true. A browser may offer the saved one.
    current_password : { label : Input.Label(msg), on_change : Str -> msg, placeholder : [Just(Input.Placeholder(msg)), Nothing], show : Bool, text : Str }, List(Element.Attribute(msg)) -> Element(msg)
    current_password = |t, attrs| field(2, if t.show 1 else 0, { label: t.label, on_change: t.on_change, placeholder: t.placeholder, text: t.text }, attrs)

    ## A password the user makes up now, to sign up or change it. A browser
    ## may suggest a strong one.
    new_password : { label : Input.Label(msg), on_change : Str -> msg, placeholder : [Just(Input.Placeholder(msg)), Nothing], show : Bool, text : Str }, List(Element.Attribute(msg)) -> Element(msg)
    new_password = |t, attrs| field(3, if t.show 1 else 0, { label: t.label, on_change: t.on_change, placeholder: t.placeholder, text: t.text }, attrs)

    ## On a text input: the text is a number, so a phone shows its keyboard
    ## of digits. Only a hint: the user can still type anything, and the
    ## terminal ignores it. `decimal` adds the decimal point.
    numeric : Element.Attribute(msg)
    numeric = Element.attribute(66, 1, 0, "")

    decimal : Element.Attribute(msg)
    decimal = Element.attribute(66, 2, 0, "")

    ## A text input: `kind` 0 a line, 1 several lines, 2 a current password,
    ## 3 a new one; `flags` 1 shows a password, 2 checks the spelling.
    field : U8, U8, { label : Input.Label(msg), on_change : Str -> msg, placeholder : [Just(Input.Placeholder(msg)), Nothing], text : Str }, List(Element.Attribute(msg)) -> Element(msg)
    field = |kind, flags, t, attrs| {
        shown = match t.placeholder {
            Just(p) => Element.el(p.element, p.attrs)
            Nothing => Element.none()
        }
        kind_attrs = if kind == 0 [] else [Element.attribute(65, kind.to_i64(), flags.to_i64(), "")]
        Element.node(
            7,
            List.concat(attrs, List.concat(kind_attrs, [Element.event(60, Change(t.on_change)), label_attribute(t.label)])),
            [label_element(t.label), shown],
            t.text,
        )
    }

    ## A box to tick. `icon` draws it: `Input.defaultCheckbox` is `[x]` or
    ## `[ ]`.
    checkbox : { checked : Bool, icon : Bool -> Element(msg), label : Input.Label(msg), on_change : Bool -> msg }, List(Element.Attribute(msg)) -> Element(msg)
    checkbox = |c, attrs| Element.node(
        8,
        List.concat(attrs, [Element.event(63, Toggle(c.on_change)), Element.attribute(62, if c.checked 1 else 0, 0, ""), label_attribute(c.label)]),
        [label_element(c.label), (c.icon)(c.checked)],
        "",
    )

    ## The checkbox as the terminal draws it.
    default_checkbox : Bool -> Element(msg)
    default_checkbox = |checked| Element.text(if checked "[x]" else "[ ]")

    ## One choice of a `radio` or `radioRow`: its value, and what is drawn next
    ## to the marker. (A record here; punk code only passes it on.)
    Option(value, msg) : { label : Element(msg), value : value }

    ## A choice for a `radio`. Its element is also its name for a screen
    ## reader, so give it a text, or an image with a description, and nothing
    ## to press or fill in.
    option : Element(msg), value -> Input.Option(value, msg)
    option = |label, value| { label, value }

    ## One choice out of several, below each other:
    ##
    ##     Input.radio [ Element.spacing 8 ]
    ##         { onChange = SizeChosen
    ##         , options =
    ##             [ Input.option Small (Element.text "Small")
    ##             , Input.option Large (Element.text "Large")
    ##             ]
    ##         , selected = Just model.size
    ##         , label = Input.labelAbove [] (Element.text "Size")
    ##         }
    ##
    ## The model keeps the choice and gives it back as `selected`; with
    ## `Nothing`, or a value that isn't among the options, none is marked. Tab
    ## goes to the group once, the arrows choose, round the ends, and Space
    ## chooses the option with the focus. Choosing what is `selected` already
    ## sends no message. Give every option another value: of equal ones only
    ## the first is marked. Padding, border, background and spacing are those
    ## of the options, as in elm-ui.
    radio : { label : Input.Label(msg), on_change : value -> msg, options : List(Input.Option(value, msg)), selected : [Just(value), Nothing] }, List(Element.Attribute(msg)) -> Element(msg) where [value.is_eq : value, value -> Bool]
    radio = |r, attrs| radio_group(0, r, attrs)

    ## The same, with the options beside each other.
    radio_row : { label : Input.Label(msg), on_change : value -> msg, options : List(Input.Option(value, msg)), selected : [Just(value), Nothing] }, List(Element.Attribute(msg)) -> Element(msg) where [value.is_eq : value, value -> Bool]
    radio_row = |r, attrs| radio_group(1, r, attrs)

    ## The host gets the place of the first option with the selected value (-1
    ## for none), and of each option whether it has that value: it never sees
    ## the values themselves. `across` is 1 for a row.
    radio_group : I64, { label : Input.Label(msg), on_change : value -> msg, options : List(Input.Option(value, msg)), selected : [Just(value), Nothing] }, List(Element.Attribute(msg)) -> Element(msg) where [value.is_eq : value, value -> Bool]
    radio_group = |across, r, attrs| {
        chosen = |value| match r.selected {
            Just(s) => s == value
            Nothing => False
        }
        place = match List.find_first_index(r.options, |o| chosen(o.value)) {
            Ok(i) => i.to_i64_wrap()
            Err(_) => -1
        }
        options = List.map(
            r.options,
            |o| Element.node(15, [Element.event(71, Msg((r.on_change)(o.value))), Element.attribute(62, if chosen(o.value) 1 else 0, 0, "")], [o.label], ""),
        )
        Element.node(
            14,
            List.concat(attrs, [Element.attribute(70, place, across, ""), label_attribute(r.label)]),
            List.prepend(options, label_element(r.label)),
            "",
        )
    }

    placeholder : Element(msg), List(Element.Attribute(msg)) -> Input.Placeholder(msg)
    placeholder = |element, attrs| { attrs, element }

    label_left : Element(msg), List(Element.Attribute(msg)) -> Input.Label(msg)
    label_left = |element, attrs| { attrs, element, position: 0, text: "" }

    label_right : Element(msg), List(Element.Attribute(msg)) -> Input.Label(msg)
    label_right = |element, attrs| { attrs, element, position: 1, text: "" }

    label_above : Element(msg), List(Element.Attribute(msg)) -> Input.Label(msg)
    label_above = |element, attrs| { attrs, element, position: 2, text: "" }

    ## A label that isn't drawn: screen readers still read it.
    label_hidden : Str -> Input.Label(msg)
    label_hidden = |t| { attrs: [], element: Element.none(), position: 3, text: t }

    label_attribute : Input.Label(msg) -> Element.Attribute(msg)
    label_attribute = |l| Element.attribute(64, l.position, 0, l.text)

    label_element : Input.Label(msg) -> Element(msg)
    label_element = |l| if l.position == 3 Element.none() else Element.el(l.element, l.attrs)
}
