#!/bin/sh
# End-to-end checks for #616:
# - the exact example from issue #616 compiles and passes tests with no warning
# - a module defining every single-letter name (a..z) and common short names
#   can call and partially apply every Elm/number builtin wrapper, field
#   accessor, bare tag, fold callback, and derived equality/comparison without
#   any duplicate-definition warning or error.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "fresh-names.sh: $*" >&2
    exit 1
}

check_clean() {
    name=$1
    dir="$work/$name"
    mkdir -p "$dir/src"
    printf '[app]\nplatform = "cli"\n' > "$dir/punk.toml"
    cat > "$dir/src/Main.punk"
    if ! (cd "$dir" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err"); then
        cat "$work/out" "$work/err" >&2
        fail "$name failed punk check"
    fi
    if grep -qi "duplicate definition\|warning" "$work/out" "$work/err"; then
        cat "$work/out" "$work/err" >&2
        fail "$name emitted a warning"
    fi
    if ! (cd "$dir" && "$punk" test src/Main.punk > "$work/test.out" 2> "$work/test.err"); then
        cat "$work/test.out" "$work/test.err" >&2
        fail "$name failed punk test"
    fi
}

# 1. Exact reproduction from issue #616.
check_clean issue_616 <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


type Problem
    = Nope


m : Str -> Str
m id =
    id


first : List (Maybe Int) -> List Int
first items =
    List.keepOks (fn item = Result.fromMaybe Nope item) items


expect first [ Just 1, Nothing, Just 3 ] == [ 1, 3 ]


main! _ =
    Stdout.line! (m "ok")
PUNK

# 2. Every single-letter top-level name (a..z), common short names, and camelCase
#    variants of old translator names (punkRecord, punkX, punkA1, punkFirst, ...)
#    coexisting with every builtin wrapper (including partially applied),
#    accessors, bare tags, fold callbacks, and derived equality/comparison.
check_clean all_letters_and_wrappers <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


a : Int
a =
    1


b : Int
b =
    2


c : Int
c =
    3


d : Int
d =
    4


e : Int
e =
    5


f : Int
f =
    6


g : Int
g =
    7


h : Int
h =
    8


i : Int
i =
    9


j : Int
j =
    10


k : Int
k =
    11


l : Int
l =
    12


m : Int
m =
    13


n : Int
n =
    14


o : Int
o =
    15


p : Int
p =
    16


q : Int
q =
    17


r : Int
r =
    18


s : Int
s =
    19


t : Int
t =
    20


u : Int
u =
    21


v : Int
v =
    22


w : Int
w =
    23


x : Int
x =
    24


y : Int
y =
    25


z : Int
z =
    26


xs : Int
xs =
    27


ss : Int
ss =
    28


acc : Int
acc =
    29


item : Int
item =
    30


key : Int
key =
    31


ka : Int
ka =
    32


kb : Int
kb =
    33


dict : Int
dict =
    34


it : Int
it =
    35


sub : Int
sub =
    36


bytes : Int
bytes =
    37


starts : Int
starts =
    38


from : Int
from =
    39


to : Int
to =
    40


back : Int
back =
    41


right : Int
right =
    42


left : Int
left =
    43


count : Int
count =
    44


value : Int
value =
    45


shifted : Int
shifted =
    46


first : Int
first =
    47


best : Int
best =
    48


record : Int
record =
    49


row : Int
row =
    50


user : Int
user =
    51


punkRecord : Int
punkRecord =
    52


punkX : Int
punkX =
    53


punkY : Int
punkY =
    54


punkA1 : Int
punkA1 =
    55


punkFirst : Int
punkFirst =
    56


punkBest : Int
punkBest =
    57


type Parcel
    = Parcel Int Str
    | EmptyParcel


type alias Scored =
    { score : Int
    }


sumTopLevels : Int
sumTopLevels =
    a + b + c + d + e + f + g + h + i + j + k + l + m + n + o + p + q + r + s + t + u + v + w + x + y + z + xs + ss + acc + item + key + ka + kb + dict + it + sub + bytes + starts + from + to + back + right + left + count + value + shifted + first + best + record + row + user + punkRecord + punkX + punkY + punkA1 + punkFirst + punkBest


-- List helpers (partially applied where arity >= 2)
rangeFrom1 : Int -> List Int
rangeFrom1 =
    List.range 1


headOf : List Int -> Maybe Int
headOf =
    List.head


tailOf : List Int -> Maybe (List Int)
tailOf =
    List.tail


maxOf : List Int -> Maybe Int
maxOf =
    List.maximum


minOf : List Int -> Maybe Int
minOf =
    List.minimum


lenOf : List Int -> Int
lenOf =
    List.length


idxMap : List Int -> List Int
idxMap =
    List.indexedMap (fn argIdx argVal = argIdx + argVal)


sortNums : List Int -> List Int
sortNums =
    List.sort


sortByScore : List Scored -> List Scored
sortByScore =
    List.sortBy .score


sortWithCmp : List Int -> List Int
sortWithCmp =
    List.sortWith Basics.compare


takeTwo : List Int -> List Int
takeTwo =
    List.take 2


dropOne : List Int -> List Int
dropOne =
    List.drop 1


singleOf : Int -> List Int
singleOf =
    List.singleton


hasOne : List Int -> Bool
hasOne =
    List.isMember 1


-- Lookups that give a Maybe where Roc gives a Try (ADR 0037)
firstOf : List Int -> Maybe Int
firstOf =
    List.first


expect firstOf [ 4, 6 ] == Just 4


lastOf : List Int -> Maybe Int
lastOf =
    List.last


expect lastOf [ 4, 6 ] == Just 6


minFromRoc : List Int -> Maybe Int
minFromRoc =
    List.min


expect minFromRoc [ 4, 6 ] == Just 4


maxFromRoc : List Int -> Maybe Int
maxFromRoc =
    List.max


expect maxFromRoc [ 4, 6 ] == Just 6


getAt1 : List Int -> Maybe Int
getAt1 =
    List.get 1


expect getAt1 [ 4, 6 ] == Just 6


subscriptAt1 : List Int -> Maybe Int
subscriptAt1 =
    List.subscript 1


expect subscriptAt1 [ 4, 6 ] == Just 6


getWrapAt1 : List Int -> Maybe Int
getWrapAt1 =
    List.getWrap 1


expect getWrapAt1 [ 4, 6 ] == Just 6


findFirstBig : List Int -> Maybe Int
findFirstBig =
    List.findFirst (fn argVal = argVal > 1)


expect findFirstBig [ 4, 6 ] == Just 4


findLastBig : List Int -> Maybe Int
findLastBig =
    List.findLast (fn argVal = argVal > 1)


expect findLastBig [ 4, 6 ] == Just 6


findFirstIndexBig : List Int -> Maybe U64
findFirstIndexBig =
    List.findFirstIndex (fn argVal = argVal > 1)


expect findFirstIndexBig [ 4, 6 ] == Just 0


findLastIndexBig : List Int -> Maybe U64
findLastIndexBig =
    List.findLastIndex (fn argVal = argVal > 1)


expect findLastIndexBig [ 4, 6 ] == Just 1


splitFirstAt4 : List Int -> Maybe { before : List Int, after : List Int }
splitFirstAt4 =
    List.splitFirst 4


expect splitFirstAt4 [ 4, 6 ] == Just { before = [], after = [ 6 ] }


splitLastAt4 : List Int -> Maybe { before : List Int, after : List Int }
splitLastAt4 =
    List.splitLast 4


expect splitLastAt4 [ 4, 6 ] == Just { before = [], after = [ 6 ] }


readNums : List Str -> List Int
readNums =
    List.filterMap String.toInt


expect readNums [ "1", "no" ] == [ 1 ]


getKeyA : Dict Str Int -> Maybe Int
getKeyA =
    Dict.get "a"


expect getKeyA (Dict.single "a" 1) == Just 1


subscriptKeyA : Dict Str Int -> Maybe Int
subscriptKeyA =
    Dict.subscript "a"


expect subscriptKeyA (Dict.single "a" 1) == Just 1


bumpKeyA : Dict Str Int -> Dict Str Int
bumpKeyA =
    Dict.update "a" (Maybe.map (fn argVal = argVal + 1))


expect bumpKeyA (Dict.single "a" 1) == Dict.single "a" 2


minOfIter : Iter Int -> Maybe Int
minOfIter =
    Iter.min


expect minOfIter (List.iter [ 4, 6 ]) == Just 4


maxOfIter : Iter Int -> Maybe Int
maxOfIter =
    Iter.max


expect maxOfIter (List.iter [ 4, 6 ]) == Just 6


productOfIter : Iter Int -> Maybe Int
productOfIter =
    Iter.product


expect productOfIter (List.iter [ 4, 6 ]) == Just 24


knownLen : Iter Int -> Maybe U64
knownLen =
    Iter.lenIfKnown


expect knownLen (List.iter [ 4, 6 ]) == Just 2


expect Range.lenIfKnown (1 ..< 3) == Just 2


addMaybe : Maybe Int -> Maybe Int
addMaybe =
    Maybe.map2 (fn argOne argTwo = argOne + argTwo) (Just 1)


expect addMaybe (Just 2) == Just 3


splitFirstEq : Str -> Maybe { before : Str, after : Str }
splitFirstEq =
    Str.splitFirst "="


expect splitFirstEq "a=b" == Just { before = "a", after = "b" }


splitLastEq : Str -> Maybe { before : Str, after : Str }
splitLastEq =
    Str.splitLast "="


expect splitLastEq "a=b" == Just { before = "a", after = "b" }


dropAb : Str -> Maybe Str
dropAb =
    Str.dropPrefixCaselessAscii "AB"


expect dropAb "abc" == Just "c"


readI8 : Str -> Maybe I8
readI8 =
    I8.fromStr


expect readI8 "7" == Just 7


readI16 : Str -> Maybe I16
readI16 =
    I16.fromStr


expect readI16 "7" == Just 7


readI32 : Str -> Maybe I32
readI32 =
    I32.fromStr


expect readI32 "7" == Just 7


readI64 : Str -> Maybe I64
readI64 =
    I64.fromStr


expect readI64 "7" == Just 7


readI128 : Str -> Maybe I128
readI128 =
    I128.fromStr


expect readI128 "7" == Just 7


readU8 : Str -> Maybe U8
readU8 =
    U8.fromStr


expect readU8 "7" == Just 7


readU16 : Str -> Maybe U16
readU16 =
    U16.fromStr


expect readU16 "7" == Just 7


readU32 : Str -> Maybe U32
readU32 =
    U32.fromStr


expect readU32 "7" == Just 7


readU64 : Str -> Maybe U64
readU64 =
    U64.fromStr


expect readU64 "7" == Just 7


readU128 : Str -> Maybe U128
readU128 =
    U128.fromStr


expect readU128 "7" == Just 7


readF32 : Str -> Maybe F32
readF32 =
    F32.fromStr


expect readF32 "7" == Just 7


readF64 : Str -> Maybe F64
readF64 =
    F64.fromStr


expect readF64 "7" == Just 7


readDec : Str -> Maybe Dec
readDec =
    Dec.fromStr


expect readDec "7" == Just 7


-- Dict and Iter helpers
filterDict : Dict Str Int -> Dict Str Int
filterDict =
    Dict.filter (fn _ argVal = argVal > 0)


takeIter : List Int
takeIter =
    letFn = Iter.take 2
    I64.to 1 5 |> letFn |> List.fromIter


-- Tuple helpers (including nested template values and partial application)
pairWith1 : Str -> ( Int, Str )
pairWith1 =
    Tuple.pair 1


mapFirstInc : ( Int, Str ) -> ( Int, Str )
mapFirstInc =
    Tuple.mapFirst (fn argVal = argVal + 1)


mapSecondLen : ( Int, Str ) -> ( Int, Int )
mapSecondLen =
    Tuple.mapSecond String.length


nestedTupleMap : ( ( Int, Str ), Bool ) -> ( Int, Bool )
nestedTupleMap =
    Tuple.mapFirst Tuple.first


secondFromPair : ( Int, Str ) -> Str
secondFromPair =
    Tuple.second


-- Maybe and Result helpers (partially applied)
defaultZero : Maybe Int -> Int
defaultZero =
    Maybe.withDefault 0


mapMaybeInc : Maybe Int -> Maybe Int
mapMaybeInc =
    Maybe.map (fn argVal = argVal + 1)


andThenMaybe : Maybe Int -> Maybe Int
andThenMaybe =
    Maybe.andThen (fn argVal = Just (argVal + 1))


andThenResult : Result Int Str -> Result Int Str
andThenResult =
    Result.andThen (fn argVal = Ok (argVal + 1))


toMaybeRes : Result Int Str -> Maybe Int
toMaybeRes =
    Result.toMaybe


fromMaybeRes : Maybe Int -> Result Int Str
fromMaybeRes =
    Result.fromMaybe "missing"


-- String helpers (partially applied where arity >= 2)
strLen : Str -> Int
strLen =
    String.length


sliceStart : Int -> Str -> Str
sliceStart =
    String.slice 0


leftTwo : Str -> Str
leftTwo =
    String.left 2


rightTwo : Str -> Str
rightTwo =
    String.right 2


dropLeftOne : Str -> Str
dropLeftOne =
    String.dropLeft 1


dropRightOne : Str -> Str
dropRightOne =
    String.dropRight 1


toChars : Str -> List Str
toChars =
    String.toList


unconsStr : Str -> Maybe ( Str, Str )
unconsStr =
    String.uncons


indexesOfA : Str -> List Int
indexesOfA =
    String.indexes "a"


indicesOfA : Str -> List Int
indicesOfA =
    String.indices "a"


cmpToA : Str -> Order
cmpToA =
    String.compare "a"


splitLines : Str -> List Str
splitLines =
    String.lines


splitWords : Str -> List Str
splitWords =
    String.words


parseNum : Str -> Maybe Int
parseNum =
    String.toInt


showNum : Int -> Str
showNum =
    String.fromInt


prependHi : Str -> Str
prependHi =
    String.append "hi "


joinAll : List Str -> Str
joinAll =
    String.concat


repeatTwice : Str -> Str
repeatTwice =
    String.repeat 2


-- Basics helpers
cmpToOne : Int -> Order
cmpToOne =
    compare 1


toIntFn : U64 -> Int
toIntFn =
    toInt


fromIntFn : Int -> U64
fromIntFn =
    fromInt


toFloatFn : Int -> Float
toFloatFn =
    toFloat


minWith10 : Int -> Int
minWith10 =
    min 10


maxWith10 : Int -> Int
maxWith10 =
    max 10


idFn : Int -> Int
idFn =
    identity


-- Numbers helpers (operators, modBy/remainderBy, checked ops, shifts, conversions)
remByTwo : Int -> Int
remByTwo argVal =
    argVal % 2


modByThree : Int -> Int
modByThree =
    modBy 3


remByThree : Int -> Int
remByThree =
    remainderBy 3


addChecked1 : Int -> Result Int _
addChecked1 =
    Int.checkedAdd 1


subChecked1 : Int -> Result Int _
subChecked1 =
    Int.checkedSub 1


mulChecked2 : Int -> Result Int _
mulChecked2 =
    Int.checkedMul 2


divChecked2 : Int -> Result Int (DivByZero | Overflow)
divChecked2 =
    Int.checkedDiv 2


remChecked2 : Int -> Result Int _
remChecked2 =
    Int.checkedRem 2


remI8Checked : I8 -> Result I8 _
remI8Checked =
    I8.checkedRem 2


remU8Checked : U8 -> Result U8 _
remU8Checked =
    U8.checkedRem 2


shlI8 : I8 -> I8
shlI8 =
    I8.shiftLeft 1


shlI8Checked : I8 -> Result I8 (OutOfRange | Overflow)
shlI8Checked =
    I8.checkedShiftLeft 1


shrI64 : I64 -> I64
shrI64 =
    I64.shiftRight 1


shrI64Checked : I64 -> Result I64 _
shrI64Checked =
    I64.checkedShiftRight 1


shrZfU64 : U64 -> U64
shrZfU64 =
    U64.shiftRightZf 1


shrZfU64Checked : U64 -> Result U64 _
shrZfU64Checked =
    U64.checkedShiftRightZf 1


widenI8 : I8 -> Result I64 _
widenI8 =
    I8.checkedToI64


narrowI64 : I64 -> I8
narrowI64 =
    I64.toI8


narrowI64Checked : I64 -> Result I8 _
narrowI64Checked =
    I64.checkedToI8


exactToFloat : Int -> Float
exactToFloat =
    Int.toFloat


exactToFloatChecked : Int -> Result Float _
exactToFloatChecked =
    Int.checkedToFloat


exactToInt : Float -> Int
exactToInt =
    Float.toInt


exactToIntChecked : Float -> Result Int _
exactToIntChecked =
    Float.checkedToInt


-- Bare tags, partial tags, and fold callback wrapper
makeParcel : Int -> Str -> Parcel
makeParcel =
    Parcel


makeParcelWith1 : Str -> Parcel
makeParcelWith1 =
    Parcel 1


wrapJusts : List Int -> List (Maybe Int)
wrapJusts =
    List.map Just


insertAll : List Int -> Set Int
insertAll argList =
    List.fold Set.insert Set.empty argList


expect rangeFrom1 3 == [ 1, 2, 3 ]
expect headOf [ 1, 2 ] == Just 1
expect tailOf [ 1, 2 ] == Just [ 2 ]
expect maxOf [ 1, 5, 2 ] == Just 5
expect minOf [ 1, 5, 2 ] == Just 1
expect lenOf [ 1, 2 ] == 2
expect idxMap [ 10, 20 ] == [ 10, 21 ]
expect sortNums [ 3, 1, 2 ] == [ 1, 2, 3 ]
expect sortByScore [ { score = 2 }, { score = 1 } ] == [ { score = 1 }, { score = 2 } ]
expect sortWithCmp [ 3, 1, 2 ] == [ 1, 2, 3 ]
expect takeTwo [ 1, 2, 3 ] == [ 1, 2 ]
expect dropOne [ 1, 2, 3 ] == [ 2, 3 ]
expect singleOf 7 == [ 7 ]
expect hasOne [ 1, 2 ] == True
expect filterDict (Dict.insert "a" 1 Dict.empty) == Dict.insert "a" 1 Dict.empty
expect takeIter == [ 1, 2 ]
expect pairWith1 "ok" == ( 1, "ok" )
expect mapFirstInc ( 1, "a" ) == ( 2, "a" )
expect mapSecondLen ( 1, "ab" ) == ( 1, 2 )
expect nestedTupleMap ( ( 9, "a" ), True ) == ( 9, True )
expect secondFromPair ( 1, "z" ) == "z"
expect defaultZero Nothing == 0
expect mapMaybeInc (Just 1) == Just 2
expect andThenMaybe (Just 1) == Just 2
expect andThenResult (Ok 1) == Ok 2
expect toMaybeRes (Ok 1) == Just 1
expect fromMaybeRes (Just 1) == Ok 1
expect strLen "abc" == 3
expect sliceStart 2 "abcd" == "ab"
expect leftTwo "abcd" == "ab"
expect rightTwo "abcd" == "cd"
expect dropLeftOne "abcd" == "bcd"
expect dropRightOne "abcd" == "abc"
expect toChars "ab" == [ "a", "b" ]
expect unconsStr "ab" == Just ( "a", "b" )
expect indexesOfA "abca" == [ 0, 3 ]
expect indicesOfA "abca" == [ 0, 3 ]
expect cmpToA "b" == LT
expect splitLines "a\nb" == [ "a", "b" ]
expect splitWords "a b" == [ "a", "b" ]
expect parseNum "42" == Just 42
expect showNum 42 == "42"
expect prependHi "there" == "hi there"
expect joinAll [ "a", "b" ] == "ab"
expect repeatTwice "ab" == "abab"
expect cmpToOne 2 == LT
expect toIntFn (fromIntFn 5) == 5
expect toFloatFn 5 == 5.0
expect minWith10 4 == 4
expect maxWith10 4 == 10
expect idFn 7 == 7
expect remByTwo 5 == 1
expect modByThree -1 == 2
expect remByThree -1 == -1
expect addChecked1 2 == Ok 3
expect subChecked1 5 == Ok 4
expect mulChecked2 3 == Ok 6
expect divChecked2 6 == Ok 3
expect remChecked2 5 == Ok 1
expect remI8Checked 5 == Ok 1
expect remU8Checked 5 == Ok 1
expect shlI8 3 == 6
expect shlI8Checked 3 == Ok 6
expect shrI64 8 == 4
expect shrI64Checked 8 == Ok 4
expect shrZfU64 8 == 4
expect shrZfU64Checked 8 == Ok 4
expect widenI8 7 == Ok 7
expect narrowI64 7 == 7
expect narrowI64Checked 7 == Ok 7
expect exactToFloat 7 == 7.0
expect exactToFloatChecked 7 == Ok 7.0
expect exactToInt 7.0 == 7
expect exactToIntChecked 7.0 == Ok 7
expect makeParcel 1 "x" == makeParcelWith1 "x"
expect makeParcel 1 "x" /= EmptyParcel
expect wrapJusts [ 1, 2 ] == [ Just 1, Just 2 ]
expect Set.len (insertAll [ 1, 2 ]) == 2


main! _ =
    Stdout.line! (String.fromInt sumTopLevels)
PUNK

# 3. Derived comparison methods (is_lt/is_lte/is_gt/is_gte) alongside top-level
#    x, y, punkX, punkY.
dir="$work/derived_cmp"
mkdir -p "$dir/src"
printf '[app]\nplatform = "cli"\n' > "$dir/punk.toml"
cat > "$dir/src/Rank.punk" <<'PUNK'
module Rank exposing (Rank, make, compare, sum)


type Rank
    = Rank Int


make : Int -> Rank
make val =
    Rank val


x : Int
x =
    1


y : Int
y =
    2


punkX : Int
punkX =
    3


punkY : Int
punkY =
    4


sum : Int
sum =
    x + y + punkX + punkY


compare : Rank -> Rank -> Order
compare (Rank lhs) (Rank rhs) =
    Basics.compare lhs rhs
PUNK
cat > "$dir/src/Main.punk" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout
import Rank


expect Rank.make 1 < Rank.make 2
expect Rank.make 2 > Rank.make 1
expect Rank.make 1 <= Rank.make 1
expect Rank.make 2 >= Rank.make 2


main! _ =
    Stdout.line! (String.fromInt Rank.sum)
PUNK
if ! (cd "$dir" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err"); then
    cat "$work/out" "$work/err" >&2
    fail "derived_cmp failed punk check"
fi
if grep -qi "duplicate definition\|warning" "$work/out" "$work/err"; then
    cat "$work/out" "$work/err" >&2
    fail "derived_cmp emitted a warning"
fi
if ! (cd "$dir" && "$punk" test src/Main.punk > "$work/test.out" 2> "$work/test.err"); then
    cat "$work/test.out" "$work/test.err" >&2
    fail "derived_cmp failed punk test"
fi

# 4. A user-defined `punk_1` would reach Roc unchanged and clash with the
#    translator's own `punk_1`: `punk check` refuses the prefix (P710, #634).
dir="$work/user_punk_1"
mkdir -p "$dir/src"
printf '[app]\nplatform = "cli"\n' > "$dir/punk.toml"
cat > "$dir/src/Main.punk" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


punk_1 : Int
punk_1 =
    1


headOf : List Int -> Maybe Int
headOf =
    List.head


main! _ =
    Stdout.line! (String.fromInt (Maybe.withDefault punk_1 (headOf [ 2 ])))
PUNK
if (cd "$dir" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err"); then
    cat "$work/out" "$work/err" >&2
    fail "user_punk_1 passed punk check"
fi
if ! grep -qF 'P710: names that start with `punk_` are reserved for the compiler' "$work/out" "$work/err" ||
    ! grep -qF "src/Main.punk:7:1" "$work/out" "$work/err"; then
    cat "$work/out" "$work/err" >&2
    fail "user_punk_1 was not reported as P710 at its definition"
fi
if grep -qi "duplicate definition" "$work/out" "$work/err"; then
    cat "$work/out" "$work/err" >&2
    fail "user_punk_1 still reached Roc"
fi

# 5. A record field is no binding in Roc: it may start with `punk_`.
check_clean punk_field <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


type alias Settings =
    { punk_1 : Int
    }


settings : Settings
settings =
    { punk_1 = 1 }


firstOf : List Int -> Int
firstOf items =
    Maybe.withDefault settings.punk_1 (List.head items)


expect firstOf [] == 1
expect { settings | punk_1 = 2 }.punk_1 == 2


main! _ =
    Stdout.line! (String.fromInt (firstOf [ 2 ]))
PUNK

# 6. A camelCase name such as `punkListHead` becomes `punk_list_head` in Roc;
#    the translator's helpers are called `punk__list_head` (#636). The module
#    of case 2 uses every wrapper: next to each helper it got, a definition
#    with the helper's name in camelCase must be just another name.
mkdir -p "$work/roc"
(cd "$work/all_letters_and_wrappers" && PUNK_DUMP_ROC="$work/roc" "$punk" check --no-cache src/Main.punk > "$work/out" 2>&1) || {
    cat "$work/out" >&2
    fail "could not write the Roc of all_letters_and_wrappers"
}
cat "$work"/roc/* | sed -nE 's/^punk__([a-z0-9_]+) = .*/\1/p' | sort -u > "$work/helpers"
# Every helper of elm.zig is there, so a new one gets its case here.
sed -nE 's/.*define\("([a-z0-9_]+)".*/\1/p' src/punk/elm.zig | sort -u > "$work/defined"
missing=$(comm -23 "$work/defined" "$work/helpers")
[ -z "$missing" ] || fail "case 2 doesn't use these helpers: $missing"
{
    cat "$work/all_letters_and_wrappers/src/Main.punk"
    camel=$(sed -E 's/^/_/; s/_([a-z0-9])/\U\1/g' "$work/helpers")
    # A fold with two accumulators keeps them in a record named by the translator.
    printf '\n\ncountAndSum : List Int -> { size : Int, total : Int }\ncountAndSum nums =\n    fold num in nums into size = 0, total = 0\n        { size = size + 1, total = total + num + punkFold1 }\n\n\nexpect (countAndSum [ 2, 3 ]).total == 7\n'
    for name in $camel Fold1; do
        printf '\n\npunk%s : Int\npunk%s =\n    1\n\n\nexpect punk%s == 1\n' "$name" "$name" "$name"
    done
} > "$work/camel.punk"
check_clean camel_case_helpers < "$work/camel.punk"

echo "fresh-names.sh: ok"
