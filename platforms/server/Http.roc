import HttpCore
import Need

## Requests and responses.
Http := [].{
    ## A request, as the platform received it. `path` starts with `/`
    ## (`/links`), `query` is the text after `?` (empty when there is none),
    ## header names are lower case, and `body` holds its bytes (at most 1 MiB).
    Request : HttpCore.Request

    ## A response. A header name or value the platform can't send (a line
    ## break in it, for instance) or a status outside 100 to 999 turns the
    ## whole response into a 500, so a request can never inject a header.
    Response : HttpCore.Response

    ## Encoded JSON and its HTTP status.
    json : Str, U16 -> Response
    json = |text, status| HttpCore.json(status, text)

    ## An RFC 9457 problem response with a title and status.
    problem : Str, U16 -> Response
    problem = |text, status| HttpCore.problem(status, text)

    ## A 204 response with an empty body.
    no_content : Response
    no_content = { status: 204, headers: [], body: [] }

    ## Translate a route error into a response at the request boundary.
    recover! : Request, (e => Response), (Request => Try(Response, e)) => Response
    recover! = |req, failure, route| match route(req) {
        Ok(response) => response
        Err(error) => failure(error)
    }

    ## Run needs in order and pass the typed values to the handler. Roc takes
    ## the request first, which exposes it as the final argument in punk.
    with! : Request, Need(a), (a => Try(Response, e)) => Try(Response, e)
    with! = |req, need_a, handler| match Need.run!(need_a, req) {
        Err(response) => Ok(response)
        Ok(a) => handler(a)
    }

    with2! : Request, Need(a), Need(b), (a, b => Try(Response, e)) => Try(Response, e)
    with2! = |req, need_a, need_b, handler| match Need.run!(need_a, req) {
        Err(response) => Ok(response)
        Ok(a) => match Need.run!(need_b, req) {
            Err(response) => Ok(response)
            Ok(b) => handler(a, b)
        }
    }

    with3! : Request, Need(a), Need(b), Need(c), (a, b, c => Try(Response, e)) => Try(Response, e)
    with3! = |req, need_a, need_b, need_c, handler| match Need.run!(need_a, req) {
        Err(response) => Ok(response)
        Ok(a) => match Need.run!(need_b, req) {
            Err(response) => Ok(response)
            Ok(b) => match Need.run!(need_c, req) {
                Err(response) => Ok(response)
                Ok(c) => handler(a, b, c)
            }
        }
    }

    ## The method of a request, as a tag, so that a `case` on it can't
    ## misspell one: `Get`, `Post`, ... Any other method is `Other "PURGE"`.
    Method : [Get, Head, Post, Put, Patch, Delete, Options, Other(Str)]

    ## The method of the request, in punk `Http.method req`.
    method : Request -> Method
    method = |req| match req.method {
        "GET" => Get
        "HEAD" => Head
        "POST" => Post
        "PUT" => Put
        "PATCH" => Patch
        "DELETE" => Delete
        "OPTIONS" => Options
        other => Other(other)
    }

    ## The parts of the path of the request, in punk `Http.segments req`:
    ## `/notes/n12` is `["notes", "n12"]` and `/` is `[]`. A slash at the
    ## end makes no difference (`/notes/` is `["notes"]`), and each part is
    ## percent-decoded (`/notes/a%20b` is `["notes", "a b"]`), as Elm's
    ## `Url.Parser` does. A part that doesn't decode to UTF-8 stays as it is.
    segments : Request -> List(Str)
    segments = |req| {
        parts = Str.split_on(req.path, "/")
        without_first = match List.first(parts) {
            Ok(first) if first == "" => List.drop_first(parts, 1)
            _ => parts
        }
        without_last = match List.last(without_first) {
            Ok(last) if last == "" => List.drop_last(without_first, 1)
            _ => without_first
        }
        List.map(without_last, percent_decode)
    }

    ## The value of a header of the request, in punk
    ## `Http.header "authorization" req`: `Nothing` when it has none. The
    ## name may be in any case. With the header more than once, the first.
    header : Request, Str -> [Just(Str), Nothing]
    header = |req, name| {
        wanted = Str.with_ascii_lowercased(name)
        match List.find_first(req.headers, |(n, _)| Str.with_ascii_lowercased(n) == wanted) {
            Ok((_, value)) => Just(value)
            Err(_) => Nothing
        }
    }

    ## A request with this method and path, and no headers or body: for an
    ## `expect` on a function that routes requests. In punk
    ## `Http.request Get "/notes/n12"`. A query after `?` goes into `query`.
    request : Str, Method -> Request
    request = |target, how| match Str.split_first(target, "?") {
        Ok({ before, after }) => { method: method_text(how), path: before, query: after, headers: [], body: [] }
        Err(_) => { method: method_text(how), path: target, query: "", headers: [], body: [] }
    }

    method_text : Method -> Str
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

    percent_decode : Str -> Str
    percent_decode = |part| {
        bytes = Str.to_utf8(part)
        if List.contains(bytes, 37) {
            match Str.from_utf8(decode_from(bytes, 0, [])) {
                Ok(decoded) => decoded
                Err(_) => part
            }
        } else {
            part
        }
    }

    ## The bytes from index `i` on, with each `%` and two hexadecimal digits
    ## as the byte they stand for; a `%` without them stays a `%`.
    decode_from : List(U8), U64, List(U8) -> List(U8)
    decode_from = |bytes, i, done| match List.get(bytes, i) {
        Err(_) => done
        Ok(byte) if byte == 37 => match (hex_digit(bytes, i + 1), hex_digit(bytes, i + 2)) {
            (Ok(high), Ok(low)) => decode_from(bytes, i + 3, List.append(done, high * 16 + low))
            _ => decode_from(bytes, i + 1, List.append(done, byte))
        }
        Ok(byte) => decode_from(bytes, i + 1, List.append(done, byte))
    }

    hex_digit : List(U8), U64 -> Try(U8, [NotHex])
    hex_digit = |bytes, i| match List.get(bytes, i) {
        Ok(c) if c >= 48 and c <= 57 => Ok(c - 48)
        Ok(c) if c >= 65 and c <= 70 => Ok(c - 55)
        Ok(c) if c >= 97 and c <= 102 => Ok(c - 87)
        _ => Err(NotHex)
    }
}
