import HttpCore

## An opaque recipe for reading a typed value from an HTTP request.
Need(a) :: { run : HttpCore.Request => Try(a, HttpCore.Response) }.{
    ## Create a need from a request check.
    custom : (HttpCore.Request => Try(a, HttpCore.Response)) -> Need(a)
    custom = |read| { run: read }

    ## Decode a UTF-8 request body, or return an HTTP 400 problem.
    body : (Str -> Try(a, Str)) -> Need(a)
    body = |parse| {
        run: |req| match Str.from_utf8(req.body) {
            Err(_) => Err(HttpCore.problem(400, "Request body must be valid UTF-8"))
            Ok(text) => match parse(text) {
                Ok(value) => Ok(value)
                Err(message) => Err(HttpCore.problem(400, message))
            }
        },
    }

    ## Evaluate a need. Used by Http.with!, Http.with2!, and Http.with3!.
    run! : Need(a), HttpCore.Request => Try(a, HttpCore.Response)
    run! = |need, req| (need.run)(req)
}
