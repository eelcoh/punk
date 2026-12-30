import Element

## What a part of the page is for, as elm-ui's `Region`: a screen reader uses
## it to list the headings and to jump between the parts. It changes nothing
## about the layout, and gives no focus.
##
##     Element.column [ Region.mainContent ]
##         [ Element.el [ Region.heading 1, Font.size 24 ] (Element.text "Tasks")
##         , ...
##         ]
##
## These say something about an `el`, `row`, `wrappedRow`, `column` or
## `paragraph`; on another element (a button, an input) they are left out, with
## a warning. Of several on one element the last counts. The terminal draws a
## heading bold.
##
## (Arguments in Roc's order, as in `Element.roc`.)
Region := [].{
    ## What the page is about: one per page.
    main_content : () -> Element.Attribute(msg)
    main_content = || region(1, 0)

    ## A list of links to other pages, or to parts of this one.
    navigation : () -> Element.Attribute(msg)
    navigation = || region(2, 0)

    ## Something beside the main content, such as a sidebar.
    aside : () -> Element.Attribute(msg)
    aside = || region(3, 0)

    ## The foot of the page: who made it, the terms.
    footer : () -> Element.Attribute(msg)
    footer = || region(4, 0)

    ## A heading, from level 1 (the title of the page) to 6. The size of its
    ## text is up to `Font.size`. For a heading that is a link, put this on an
    ## `Element.el` around the link.
    heading : I64 -> Element.Attribute(msg)
    heading = |level| region(5, Element.clamp(level, 1, 6))

    region : I64, I64 -> Element.Attribute(msg)
    region = |part, level| Element.attribute(74, part, level, "")

    ## A name for screen readers, for a button with only an icon or to tell two
    ## `navigation`s apart. It is read instead of what the element shows. An
    ## input keeps the name of its label.
    description : Str -> Element.Attribute(msg)
    description = |name| Element.attribute(75, 0, 0, name)

    ## On the link to the step the user is at, in a list of steps: a screen
    ## reader says "current step", and the terminal draws `> ` before it. Not
    ## in elm-ui.
    current : () -> Element.Attribute(msg)
    current = || Element.attribute(73, 1, 0, "")
}
