import Cmd

## Time, as Elm's `Time`: a `Posix` is a moment, the same everywhere on
## Earth, and a `Zone` says what the clock on the wall shows then.
##
##     Time.toHour zone match.kickoff
##     Time.here GotZone
##
## Unlike Elm's, the zone of `Time.here` knows the changes of its offset
## (summer time) from 1970 to 2100, so a date in winter shows its winter
## hour in summer too. Month and weekday names are the app's: they depend
## on its language.
##
## (Arguments in Roc's order, as in `Element.roc`: `toHour zone posix` is
## `to_hour(posix, zone)` here. The tui and browser platforms share this
## file, from `platforms/ui/time`.)
Time := [].{
    ## A moment: milliseconds since 1970-01-01 at 00:00 UTC.
    Posix :: { millis : I64 }.{
        is_eq : Posix, Posix -> Bool
        is_eq = |a, b| a.millis == b.millis

        to_inspect : Posix -> Str
        to_inspect = |p| "Posix ${p.millis.to_str()}"
    }

    ## Where a clock is: its offset from UTC in minutes before its first
    ## era, and its eras, newest first: from `start` (minutes since 1970)
    ## on, the offset is `offset`.
    Zone :: { eras : List({ offset : I64, start : I64 }), offset : I64 }.{
        is_eq : Zone, Zone -> Bool
        is_eq = |a, b| a.offset == b.offset and a.eras == b.eras

        to_inspect : Zone -> Str
        to_inspect = |z| "Zone ${z.offset.to_str()} (${List.len(z.eras).to_str()} changes)"
    }

    Month : [Jan, Feb, Mar, Apr, May, Jun, Jul, Aug, Sep, Oct, Nov, Dec]

    Weekday : [Mon, Tue, Wed, Thu, Fri, Sat, Sun]

    millis_to_posix : I64 -> Posix
    millis_to_posix = |millis| { millis: millis }

    posix_to_millis : Posix -> I64
    posix_to_millis = |p| p.millis

    ## UTC: no offset, ever.
    utc : Zone
    utc = { eras: [], offset: 0 }

    ## A zone of your own, as Elm's `customZone`: the offset in minutes,
    ## and the changes of it, newest first.
    custom_zone : List({ offset : I64, start : I64 }), I64 -> Zone
    custom_zone = |eras, offset| { eras: eras, offset: offset }

    ## The zone the app runs in, as a message. In the browser it is the
    ## page's; in the terminal the one the program that runs the app gives
    ## (UTC when it gives none). It uses the clock: `clock = true` under
    ## `[capabilities]` in punk.toml.
    here : (Zone -> msg) -> Cmd(msg)
    here = |to_msg| Cmd.zone(|text| to_msg(from_text(text)))

    ## The zone as the platform writes it: the offset, then `start offset`
    ## pairs, newest first. Anything else is UTC.
    from_text : Str -> Zone
    from_text = |text| {
        words = Str.split_on(text, " ")
        numbers = List.keep_oks(words, |w| I64.from_str(w))
        match numbers {
            [offset, .. as pairs] if List.len(numbers) == List.len(words) => { eras: eras_of(pairs, []), offset: offset }
            _ => utc
        }
    }

    eras_of : List(I64), List({ offset : I64, start : I64 }) -> List({ offset : I64, start : I64 })
    eras_of = |pairs, acc| match pairs {
        [start, offset, .. as rest] => eras_of(rest, List.append(acc, { offset: offset, start: start }))
        _ => acc
    }

    to_year : Posix, Zone -> I64
    to_year = |p, z| civil(p, z).0

    to_month : Posix, Zone -> Month
    to_month = |p, z| match civil(p, z).1 {
        1 => Jan
        2 => Feb
        3 => Mar
        4 => Apr
        5 => May
        6 => Jun
        7 => Jul
        8 => Aug
        9 => Sep
        10 => Oct
        11 => Nov
        _ => Dec
    }

    ## The day of the month, 1 to 31.
    to_day : Posix, Zone -> I64
    to_day = |p, z| civil(p, z).2

    to_weekday : Posix, Zone -> Weekday
    # 1970-01-01 was a Thursday.
    to_weekday = |p, z| match I64.mod_by(I64.div_floor_by(minutes(p, z), 1440) + 3, 7) {
        0 => Mon
        1 => Tue
        2 => Wed
        3 => Thu
        4 => Fri
        5 => Sat
        _ => Sun
    }

    to_hour : Posix, Zone -> I64
    to_hour = |p, z| I64.div_floor_by(I64.mod_by(minutes(p, z), 1440), 60)

    to_minute : Posix, Zone -> I64
    to_minute = |p, z| I64.mod_by(minutes(p, z), 60)

    ## Seconds and milliseconds are the same in every zone.
    to_second : Posix, Zone -> I64
    to_second = |p, _| I64.mod_by(I64.div_floor_by(p.millis, 1000), 60)

    to_millis : Posix, Zone -> I64
    to_millis = |p, _| I64.mod_by(p.millis, 1000)

    ## Minutes since 1970 on the zone's wall clock.
    minutes : Posix, Zone -> I64
    minutes = |p, z| {
        utc_minutes = I64.div_floor_by(p.millis, 60_000)
        utc_minutes + offset_at(z.eras, utc_minutes, z.offset)
    }

    offset_at : List({ offset : I64, start : I64 }), I64, I64 -> I64
    offset_at = |eras, at, before| match List.find_first(eras, |era| era.start <= at) {
        Ok(era) => era.offset
        Err(_) => before
    }

    ## Year, month and day of the wall clock (Howard Hinnant's algorithm).
    civil : Posix, Zone -> (I64, I64, I64)
    civil = |p, z| {
        z0 = I64.div_floor_by(minutes(p, z), 1440) + 719_468
        era = I64.div_floor_by(z0, 146_097)
        doe = z0 - era * 146_097
        yoe = I64.div_trunc_by(doe - I64.div_trunc_by(doe, 1460) + I64.div_trunc_by(doe, 36_524) - I64.div_trunc_by(doe, 146_096), 365)
        doy = doe - (365 * yoe + I64.div_trunc_by(yoe, 4) - I64.div_trunc_by(yoe, 100))
        mp = I64.div_trunc_by(5 * doy + 2, 153)
        d = doy - I64.div_trunc_by(153 * mp + 2, 5) + 1
        m = if mp < 10 mp + 3 else mp - 9
        y = yoe + era * 400
        (if m <= 2 y + 1 else y, m, d)
    }
}
