import Element

## Things to press and fill in, as elm-ui's `Input`. They can get focus (Tab
## moves it). In the terminal Enter or Space presses a button, Space ticks a
## checkbox, and a text input is edited where it is: the platform keeps the
## cursor, as a browser does.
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
