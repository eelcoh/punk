import Http
import Secret
import SecretSetting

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

    ## A field for an outbound request. Secret fields carry a setting reference.
    Header :: [TextHeader((Str, Str)), SecretReference((Str, Str, Str))].{
        to_inspect : Header -> Str
        to_inspect = |_| "<header>"
    }

    ## Adds an ordinary text header: `HttpClient.textHeader name value`.
    text_header : Str, Str -> Header
    text_header = |value, name| TextHeader((name, value))

    ## Adds a secret header: `HttpClient.secretHeader name prefix secret`.
    secret_header : Secret, Str, Str -> Header
    secret_header = |secret, name, prefix| SecretReference((name, prefix, SecretSetting.name(Secret.setting(secret))))

    ## Why an outbound HTTP request failed. `code` is one of:
    ## - `"not_allowed"`: origin is not in `[capabilities.http].allow`, or no client is configured
    ## - `"ssrf"`: destination resolved to a private, loopback, or link-local IP address
    ## - `"invalid_request"`: malformed URL, method, or header
    ## - `"timeout"`: connect, write, or read timed out
    ## - `"busy"`: all eight outbound exchange slots are still occupied (Hermit only)
    ## - `"too_large"`: response exceeded the maximum allowed size
    ## - `"network"`: DNS, TCP, TLS, or HTTP protocol error
    HttpErr : [HttpErr({ code : Str, message : Str })]

    ## Sends an outbound HTTP request: in punk `HttpClient.send! req`.
    send! : Request => Try(Http.Response, HttpErr)
    send! = |req| response(send_host!(method_text(req.method), req.url, req.headers, req.body))

    ## Sends a request with additional fields: `HttpClient.sendWithHeaders! headers request`.
    send_with_headers! : Request, List(Header) => Try(Http.Response, HttpErr)
    send_with_headers! = |req, headers| {
        fields = List.fold(headers, { text: req.headers, secrets: [] }, |all, header| match header {
            TextHeader(pair) => { ..all, text: List.append(all.text, pair) }
            SecretReference(reference) => { ..all, secrets: List.append(all.secrets, reference) }
        })
        response(send_with_secrets_host!(method_text(req.method), req.url, fields.text, req.body, fields.secrets))
    }

    response : HostResult -> Try(Http.Response, HttpErr)
    response = |result| {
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
    HostResult : {
        body : List(U8),
        error_code : Str,
        error_message : Str,
        headers : List((Str, Str)),
        ok : Bool,
        status : U16,
    }

    send_host! : Str, Str, List((Str, Str)), List(U8) => HostResult
    send_with_secrets_host! : Str, Str, List((Str, Str)), List(U8), List((Str, Str, Str)) => HostResult
}
