//! The types of Elm's basics and of the builtin modules punk programs use
//! most, for the shadow type checker (infer.zig, #355). Written in punk:
//! a `-- module X` comment puts the annotations below it in module `X`.
//! A name missing here is unknown to the checker, not an error.

pub const source =
    \\type Bool
    \\    = True
    \\    | False
    \\
    \\type Maybe a
    \\    = Just a
    \\    | Nothing
    \\
    \\type Result ok err
    \\    = Ok ok
    \\    | Err err
    \\
    \\type Order
    \\    = LT
    \\    | EQ
    \\    | GT
    \\
    \\identity : a -> a
    \\always : a -> b -> a
    \\not : Bool -> Bool
    \\compare : comparable -> comparable -> Order
    \\min : comparable -> comparable -> comparable
    \\max : comparable -> comparable -> comparable
    \\abs : number -> number
    \\negate : number -> number
    \\modBy : Int -> Int -> Int
    \\remainderBy : Int -> Int -> Int
    \\toFloat : Int -> Float
    \\toInt : U64 -> Int
    \\fromInt : Int -> U64
    \\round : Float -> Int
    \\floor : Float -> Int
    \\ceiling : Float -> Int
    \\truncate : Float -> Int
    \\sqrt : Float -> Float
    \\clamp : number -> number -> number -> number
    \\
    \\-- module Basics
    \\compare : comparable -> comparable -> Order
    \\
    \\-- module List
    \\map : (a -> b) -> List a -> List b
    \\map2 : (a -> b -> c) -> List a -> List b -> List c
    \\indexedMap : (Int -> a -> b) -> List a -> List b
    \\filter : (a -> Bool) -> List a -> List a
    \\keepIf : (a -> Bool) -> List a -> List a
    \\dropIf : (a -> Bool) -> List a -> List a
    \\filterMap : (a -> Maybe b) -> List a -> List b
    \\keepOks : (a -> Result b e) -> List a -> List b
    \\mapTry : (a -> Result b e) -> List a -> Result (List b) e
    \\foldl : (a -> b -> b) -> b -> List a -> b
    \\foldr : (a -> b -> b) -> b -> List a -> b
    \\length : List a -> Int
    \\len : List a -> U64
    \\isEmpty : List a -> Bool
    \\reverse : List a -> List a
    \\member : equatable -> List equatable -> Bool
    \\isMember : equatable -> List equatable -> Bool
    \\contains : equatable -> List equatable -> Bool
    \\all : (a -> Bool) -> List a -> Bool
    \\any : (a -> Bool) -> List a -> Bool
    \\countIf : (a -> Bool) -> List a -> U64
    \\append : a -> List a -> List a
    \\concat : List a -> List a -> List a
    \\concatMap : (a -> List b) -> List a -> List b
    \\joinMap : (a -> List b) -> List a -> List b
    \\first : List a -> Maybe a
    \\last : List a -> Maybe a
    \\min : List comparable -> Maybe comparable
    \\max : List comparable -> Maybe comparable
    \\get : U64 -> List a -> Maybe a
    \\subscript : U64 -> List a -> Maybe a
    \\getWrap : U64 -> List a -> Maybe a
    \\findFirst : (a -> Bool) -> List a -> Maybe a
    \\findLast : (a -> Bool) -> List a -> Maybe a
    \\findFirstIndex : (a -> Bool) -> List a -> Maybe U64
    \\findLastIndex : (a -> Bool) -> List a -> Maybe U64
    \\splitFirst : equatable -> List equatable -> Maybe { before : List equatable, after : List equatable }
    \\splitLast : equatable -> List equatable -> Maybe { before : List equatable, after : List equatable }
    \\head : List a -> Maybe a
    \\tail : List a -> Maybe (List a)
    \\take : Int -> List a -> List a
    \\drop : Int -> List a -> List a
    \\sum : List number -> number
    \\product : List number -> number
    \\maximum : List comparable -> Maybe comparable
    \\minimum : List comparable -> Maybe comparable
    \\sort : List comparable -> List comparable
    \\sortBy : (a -> comparable) -> List a -> List a
    \\sortWith : (a -> a -> Order) -> List a -> List a
    \\range : Int -> Int -> List Int
    \\repeat : U64 -> a -> List a
    \\singleton : a -> List a
    \\partition : (a -> Bool) -> List a -> ( List a, List a )
    \\iter : List a -> Iter a
    \\fromIter : Iter a -> List a
    \\
    \\-- module Dict
    \\filter : (k -> v -> Bool) -> Dict k v -> Dict k v
    \\keepIf : (( k, v ) -> Bool) -> Dict k v -> Dict k v
    \\get : equatable -> Dict equatable v -> Maybe v
    \\subscript : equatable -> Dict equatable v -> Maybe v
    \\update : equatable -> (Maybe v -> Maybe v) -> Dict equatable v -> Dict equatable v
    \\iter : Dict k v -> Iter ( k, v )
    \\fromIter : Iter ( k, v ) -> Dict k v
    \\
    \\-- module Set
    \\filter : (a -> Bool) -> Set a -> Set a
    \\keepIf : (a -> Bool) -> Set a -> Set a
    \\iter : Set a -> Iter a
    \\fromIter : Iter a -> Set a
    \\
    \\-- module Iter
    \\iter : Iter a -> Iter a
    \\single : a -> Iter a
    \\prepended : a -> Iter a -> Iter a
    \\concat : Iter a -> Iter a -> Iter a
    \\append : a -> Iter a -> Iter a
    \\map : (a -> b) -> Iter a -> Iter b
    \\withIndex : Iter a -> Iter ( U64, a )
    \\filter : (a -> Bool) -> Iter a -> Iter a
    \\keepIf : (a -> Bool) -> Iter a -> Iter a
    \\dropIf : (a -> Bool) -> Iter a -> Iter a
    \\sum : Iter number -> number
    \\product : Iter number -> Maybe number
    \\min : Iter comparable -> Maybe comparable
    \\max : Iter comparable -> Maybe comparable
    \\lenIfKnown : Iter a -> Maybe U64
    \\take : Int -> Iter a -> Iter a
    \\takeFirst : U64 -> Iter a -> Iter a
    \\dropFirst : U64 -> Iter a -> Iter a
    \\stepBy : U64 -> Iter a -> Iter a
    \\
    \\-- module String
    \\fromInt : Int -> Str
    \\fromFloat : Float -> Str
    \\toInt : Str -> Maybe Int
    \\toFloat : Str -> Maybe Float
    \\length : Str -> Int
    \\isEmpty : Str -> Bool
    \\append : Str -> Str -> Str
    \\concat : List Str -> Str
    \\join : Str -> List Str -> Str
    \\split : Str -> Str -> List Str
    \\trim : Str -> Str
    \\trimLeft : Str -> Str
    \\trimRight : Str -> Str
    \\contains : Str -> Str -> Bool
    \\startsWith : Str -> Str -> Bool
    \\endsWith : Str -> Str -> Bool
    \\replace : Str -> Str -> Str -> Str
    \\repeat : Int -> Str -> Str
    \\toUpper : Str -> Str
    \\toLower : Str -> Str
    \\left : Int -> Str -> Str
    \\right : Int -> Str -> Str
    \\dropLeft : Int -> Str -> Str
    \\dropRight : Int -> Str -> Str
    \\lines : Str -> List Str
    \\words : Str -> List Str
    \\reverse : Str -> Str
    \\slice : Int -> Int -> Str -> Str
    \\toList : Str -> List Str
    \\uncons : Str -> Maybe ( Str, Str )
    \\indexes : Str -> Str -> List Int
    \\indices : Str -> Str -> List Int
    \\compare : Str -> Str -> Order
    \\
    \\-- module Str
    \\toUtf8 : Str -> List U8
    \\fromUtf8 : List U8 -> Result Str e
    \\splitOn : Str -> Str -> List Str
    \\joinWith : Str -> List Str -> Str
    \\concat : Str -> Str -> Str
    \\isEmpty : Str -> Bool
    \\startsWith : Str -> Str -> Bool
    \\endsWith : Str -> Str -> Bool
    \\contains : Str -> Str -> Bool
    \\trim : Str -> Str
    \\dropPrefix : Str -> Str -> Str
    \\dropSuffix : Str -> Str -> Str
    \\countUtf8Bytes : Str -> U64
    \\inspect : a -> Str
    \\splitFirst : Str -> Str -> Maybe { before : Str, after : Str }
    \\splitLast : Str -> Str -> Maybe { before : Str, after : Str }
    \\dropPrefixCaselessAscii : Str -> Str -> Maybe Str
    \\
    \\-- module I8
    \\fromStr : Str -> Maybe I8
    \\
    \\-- module I16
    \\fromStr : Str -> Maybe I16
    \\
    \\-- module I32
    \\fromStr : Str -> Maybe I32
    \\
    \\-- module I64
    \\fromStr : Str -> Maybe Int
    \\
    \\-- module I128
    \\fromStr : Str -> Maybe I128
    \\
    \\-- module U8
    \\fromStr : Str -> Maybe U8
    \\
    \\-- module U16
    \\fromStr : Str -> Maybe U16
    \\
    \\-- module U32
    \\fromStr : Str -> Maybe U32
    \\
    \\-- module U64
    \\fromStr : Str -> Maybe U64
    \\
    \\-- module U128
    \\fromStr : Str -> Maybe U128
    \\
    \\-- module F32
    \\fromStr : Str -> Maybe F32
    \\
    \\-- module F64
    \\fromStr : Str -> Maybe Float
    \\
    \\-- module Dec
    \\fromStr : Str -> Maybe Dec
    \\
    \\-- module Range
    \\lenIfKnown : Range a -> Maybe U64
    \\
    \\-- module Maybe
    \\map : (a -> b) -> Maybe a -> Maybe b
    \\map2 : (a -> b -> c) -> Maybe a -> Maybe b -> Maybe c
    \\andThen : (a -> Maybe b) -> Maybe a -> Maybe b
    \\withDefault : a -> Maybe a -> a
    \\
    \\-- module Result
    \\map : (a -> b) -> Result a e -> Result b e
    \\mapError : (e -> f) -> Result a e -> Result a f
    \\map2 : (a -> b -> c) -> Result a e -> Result b e -> Result c e
    \\andThen : (a -> Result b e) -> Result a e -> Result b e
    \\withDefault : a -> Result a e -> a
    \\toMaybe : Result a e -> Maybe a
    \\fromMaybe : e -> Maybe a -> Result a e
    \\
    \\-- module Tuple
    \\first : ( a, b ) -> a
    \\second : ( a, b ) -> b
    \\pair : a -> b -> ( a, b )
    \\mapFirst : (a -> c) -> ( a, b ) -> ( c, b )
    \\mapSecond : (b -> c) -> ( a, b ) -> ( a, c )
    \\
;
