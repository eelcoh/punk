## Settings explicitly supplied to a CLI app with the PUNK_ENV_ prefix.
Env := [].{
    ## For example, `Env.get! "GREETING"` reads `PUNK_ENV_GREETING`.
    get! : Str => [Just(Str), Nothing]
    get! = |name| match get_host!(name) {
        Ok(value) => Just(value)
        Err(_) => Nothing
    }

    get_host! : Str => Try(Str, Str)
}
