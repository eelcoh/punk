import Http

## Outbound HTTP requests, gated by `[capabilities.http]` in `punk.toml`.
##
## Every request is checked against the app's allowed origins; redirects are
## not followed automatically, and private, loopback, or link-local IP
## addresses are refused by default to prevent SSRF.
##
## In tests (`expect!` and `simulations`), no real network calls are made:
## stub replies with `Sim.httpReply!` and simulate outages with
## `Sim.down! HttpClient`.
##
## (In this file arguments are in Roc's order: punk passes the last argument
## in punk first to Roc.)
HttpClient := [].{
    ## An outbound HTTP request.
    Request : {
        method : Http.Method,
        url : Str,
        headers : List((Str, Str)),
        body : List(U8),
    }

    ## Why an outbound HTTP request failed. `code` is one of:
    ## - `"not_allowed"`: origin is not in `[capabilities.http].allow`, or no client is configured
    ## - `"ssrf"`: destination resolved to a private, loopback, or link-local IP address
    ## - `"invalid_request"`: malformed URL, method, or header
    ## - `"timeout"`: connect, write, or read timed out
    ## - `"too_large"`: response exceeded the maximum allowed size
    ## - `"network"`: DNS, TCP, TLS, or HTTP protocol error
    HttpErr : [HttpErr({ code : Str, message : Str })]

    ## Sends an outbound HTTP request: in punk `HttpClient.send! req`.
    send! : Request => Try(Http.Response, HttpErr)
    send! = |req| {
        result = send_host!(method_text(req.method), req.url, req.headers, req.body)
        if result.ok {
            Ok({ status: result.status, headers: result.headers, body: result.body })
        } else {
            Err(HttpErr({ code: result.error_code, message: result.error_message }))
        }
    }

    ## Sends a GET request to `url`: in punk `HttpClient.get! "https://api.example.com/health"`.
    get! : Str => Try(Http.Response, HttpErr)
    get! = |url| send!({ method: Get, url, headers: [], body: [] })

    ## Sends a POST request with `body` to `url`. The body comes first here so
    ## punk writes `HttpClient.post! url body` (and `body |> HttpClient.post! url`).
    post! : List(U8), Str => Try(Http.Response, HttpErr)
    post! = |body, url| send!({ method: Post, url, headers: [], body })

    method_text : Http.Method -> Str
    method_text = |how| match how {
        Get => "GET"
        Head => "HEAD"
        Post => "POST"
        Put => "PUT"
        Patch => "PATCH"
        Delete => "DELETE"
        Options => "OPTIONS"
        Other(other) => other
    }

    ## What the host gives: fields of the same alignment in alphabetical order,
    ## `status` (U16) next, `ok` (Bool) last.
    send_host! : Str, Str, List((Str, Str)), List(U8) => {
        body : List(U8),
        error_code : Str,
        error_message : Str,
        headers : List((Str, Str)),
        ok : Bool,
        status : U16,
    }
}
