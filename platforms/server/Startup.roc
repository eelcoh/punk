import Config

Startup := [].{
    ## The host sends arguments as entries with the reserved name NUL, which
    ## cannot be an environment variable name. Older hosts send settings only.
    decode! : Config.Decoder(a) => Try(a, Str)
    decode! = |decoder| {
        entries = settings_host!()
        settings = List.keep_if(entries, |(name, _)| name != "\u(0)")
        args = List.map(List.keep_if(entries, |(name, _)| name == "\u(0)"), |(_, value)| value)
        Config.decode_with_args(settings, decoder, args)
    }

    settings_host! : () => List((Str, Str))
}
