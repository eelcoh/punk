import Cmd
import RemoteData

## Requests to a server, as Elm's `Http`, with the answer as `WebData`
## (ADR 0030): `Success` with the value, or `Failure` with an `Http.Error`.
##
##     init =
##         ( { matches = Loading }
##         , Http.get
##             { url = "https://api.example.com/matches"
##             , expect = Http.expectJson GotMatches (D.parse (D.list match))
##             }
##         )
##
## The page may only reach the origins in `[capabilities.http] allow` in
## `punk.toml` (`"self"` for its own). The shim checks every request before
## it sends it, and the page's Content-Security-Policy allows no others.
## A request goes without cookies, doesn't follow redirects (a redirect is a
## `NetworkError`: call the final URL), and gives up after 30 seconds unless
## its `timeout` says otherwise.
##
## (In this file the arguments are in Roc's order: punk passes the value a
## function works on last, so `Http.header name value` is
## `header(value, name)` here.)
Http := [].{

    ## Why a request failed.
    ##
    ## - `BadUrl`: the URL doesn't parse.
    ## - `NotAllowed`: the platform refused it before sending anything: its
    ##   origin isn't allowed, a header the browser forbids, a body over
    ##   16 MiB, or more than 64 requests on their way.
    ## - `Timeout`: no answer in time.
    ## - `NetworkError`: no answer, a redirect, or one the page's policy
    ##   blocked.
    ## - `BadStatus`: an answer with a status that isn't 2xx, and its body.
    ## - `BadBody`: the body is over 16 MiB, or `expectJson`'s decoder
    ##   doesn't accept it (with its message).
    Error : [BadUrl(Str), NotAllowed(Str), Timeout, NetworkError, BadStatus(I64, Str), BadBody(Str)]

    ## The answer as it came, for `expectStringResponse`. The names end in
    ## `_`, as in Elm, so that they don't clash with those of `Error`.
    ##
    ## - `GoodStatus_`: an answer with a 2xx status, and its body.
    ## - `BadStatus_`: an answer with another status, and its body.
    ## - `BadUrl_`, `NotAllowed_`, `Timeout_`, `NetworkError_`: no answer, as
    ##   in `Error`.
    ## - `BadBody_`: the body is over 16 MiB or isn't UTF-8 text.
    Response(body) : [BadUrl_(Str), NotAllowed_(Str), Timeout_, NetworkError_, BadBody_(Str), BadStatus_(Http.Metadata, body), GoodStatus_(Http.Metadata, body)]

    ## What comes with the body of an answer. The names in `headers` are in
    ## lowercase; a header that was sent more than once has its values with
    ## `, ` between them. From another origin the browser gives a few safe
    ## ones (`content-type`, `last-modified`, ...) and those the server names
    ## in `Access-Control-Expose-Headers`. `statusText` is empty over HTTP/2.
    Metadata : { headers : Dict(Str, Str), status_code : I64, status_text : Str, url : Str }

    ## What to do with the answer: the message it becomes.
    Expect(msg) : (U8, U64, Str, Str -> msg)

    ## A request's body: its content type and its text.
    Body : { mime : Str, text : Str }

    ## A request's header.
    Header : (Str, Str)

    ## No body.
    empty_body : () -> Http.Body
    empty_body = || { mime: "", text: "" }

    ## JSON text as the body, from the app's own encoder: in punk
    ## `Http.jsonBody (E.encode 0 value)`.
    json_body : Str -> Http.Body
    json_body = |text| { mime: "application/json", text }

    ## Text with this content type as the body: `Http.stringBody mime text`.
    string_body : Str, Str -> Http.Body
    string_body = |text, mime| { mime, text }

    ## A header: `Http.header "Authorization" ("Bearer " ++ token)`. A name
    ## the Fetch standard forbids (`Cookie`, `Host`, `Origin`, `Sec-…`, …)
    ## makes the request fail with `NotAllowed`.
    header : Str, Str -> Http.Header
    header = |value, name| (name, value)

    ## The body as text: `Http.expectString GotPage`.
    expect_string : (RemoteData(Http.Error, Str) -> msg) -> Http.Expect(msg)
    expect_string = |to_msg| |outcome, status, _, body| to_msg(result(outcome, status, body, |text| Ok(text)))

    ## The body decoded as JSON: `Http.expectJson GotMatches (D.parse decoder)`.
    ## A body the decoder refuses is a `BadBody` with its message.
    expect_json : (Str -> Try(a, Str)), (RemoteData(Http.Error, a) -> msg) -> Http.Expect(msg)
    expect_json = |decode, to_msg| |outcome, status, _, body| to_msg(result(outcome, status, body, decode))

    ## Only whether it worked: `Http.expectWhatever Saved`.
    expect_whatever : (RemoteData(Http.Error, {}) -> msg) -> Http.Expect(msg)
    expect_whatever = |to_msg| |outcome, status, _, body| to_msg(result(outcome, status, body, |_| Ok({})))

    ## The whole answer, with its headers: `Http.expectStringResponse GotPage
    ## toResult`, where `toResult` says for each `Http.Response Str` whether
    ## it is `Ok` or what is wrong, in a type of the app's own.
    expect_string_response : (Http.Response(Str) -> Try(a, x)), (RemoteData(x, a) -> msg) -> Http.Expect(msg)
    expect_string_response = |to_result, to_msg| |outcome, status, head, body| match to_result(response(outcome, status, head, body)) {
        Ok(a) => to_msg(Success(a))
        Err(x) => to_msg(Failure(x))
    }

    ## A GET request: `Http.get { url = url, expect = expect }`. (punk writes
    ## a field named as a Roc keyword with a `_` after it: `expect_`.)
    get : { expect_ : Http.Expect(msg), url : Str } -> Cmd(msg)
    get = |r| Cmd.fetch({ method: "GET", url: r.url, headers: [], body: "", mime: "", timeout: 0, on_reply: r.expect_ })

    ## A POST request: `Http.post { url = url, body = body, expect = expect }`.
    post : { body : Http.Body, expect_ : Http.Expect(msg), url : Str } -> Cmd(msg)
    post = |r| Cmd.fetch({ method: "POST", url: r.url, headers: [], body: r.body.text, mime: r.body.mime, timeout: 0, on_reply: r.expect_ })

    ## Any request. `timeout` is in milliseconds, `Nothing` for 30 seconds.
    request : { body : Http.Body, expect_ : Http.Expect(msg), headers : List(Http.Header), method : Str, timeout : [Just(F64), Nothing], url : Str } -> Cmd(msg)
    request = |r| {
        timeout = match r.timeout {
            Just(ms) => if ms < 1.0 1 else if ms > 600000.0 600000 else match F64.floor_to_u64_try(ms) {
                Ok(n) => n
                Err(_) => 600000
            }
            Nothing => 0
        }
        Cmd.fetch({ method: r.method, url: r.url, headers: r.headers, body: r.body.text, mime: r.body.mime, timeout, on_reply: r.expect_ })
    }

    ## A short English sentence for the error, to show the person.
    error_text : Http.Error -> Str
    error_text = |error| match error {
        BadUrl(url) => "The address ${url} is not valid."
        NotAllowed(reason) => "The app may not make this request (${reason})."
        Timeout => "The server took too long to answer."
        NetworkError => "The server could not be reached."
        BadStatus(status, _) => "The server answered with status ${status.to_str()}."
        BadBody(message) => "The server's answer could not be read: ${message}"
    }

    ## The shim's answer as a `Response`; `outcome` as in `result`.
    response : U8, U64, Str, Str -> Http.Response(Str)
    response = |outcome, status, head, body| match outcome {
        0 => GoodStatus_(metadata(status, head), body)
        1 => BadUrl_(body)
        2 => NotAllowed_(body)
        3 => Timeout_
        5 => BadStatus_(metadata(status, head), body)
        6 => BadBody_(body)
        _ => NetworkError_
    }

    ## `head` is the URL, `status ` and the status text, and `name:value`
    ## for each header, each on a line (`headOf` in `shim/browser.mjs`).
    metadata : U64, Str -> Http.Metadata
    metadata = |status, head| {
        lines = Str.split_on(head, "\n")
        line = |i| match List.get(lines, i) {
            Ok(text) => text
            Err(_) => ""
        }
        headers = List.fold(List.drop_first(lines, 2), Dict.empty(), |acc, text| match Str.split_first(text, ":") {
            Ok({ before, after }) => Dict.insert(acc, before, after)
            Err(_) => acc
        })
        { headers, status_code: status.to_i64_wrap(), status_text: Str.drop_prefix(line(1), "status "), url: line(0) }
    }

    ## The shim's answer as `WebData`: `outcome` is 0 for an answer with a
    ## 2xx status, 1 `BadUrl`, 2 `NotAllowed`, 3 `Timeout`, 4 `NetworkError`,
    ## 5 `BadStatus`, 6 `BadBody`; `body` is the body or the reason.
    result : U8, U64, Str, (Str -> Try(a, Str)) -> RemoteData(Http.Error, a)
    result = |outcome, status, body, decode| match outcome {
        0 => match decode(body) {
            Ok(a) => Success(a)
            Err(message) => Failure(BadBody(message))
        }
        1 => Failure(BadUrl(body))
        2 => Failure(NotAllowed(body))
        3 => Failure(Timeout)
        5 => Failure(BadStatus(status.to_i64_wrap(), body))
        6 => Failure(BadBody(body))
        _ => Failure(NetworkError)
    }
}
