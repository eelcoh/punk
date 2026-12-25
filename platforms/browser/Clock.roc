import Sub

## The time, as Elm's `Time.every`.
##
##     Clock.every 1000 Tick
Clock := [].{
    ## A message every this many milliseconds, with the time then (in
    ## milliseconds since 1970), as Elm's `Time.every`: a subscription, so it
    ## runs while `subscriptions` gives it.
    every : (I64 -> msg), I64 -> Sub(msg)
    every = |to_msg, ms| Sub.every(ms, to_msg)
}
