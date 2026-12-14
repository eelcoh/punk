## Shared request and response types for Http and Need.
HttpCore := [].{
    ## A request, as the platform received it. `path` starts with `/`
    ## (`/links`), `query` is the text after `?` (empty when there is none),
    ## header names are lower case, and `body` holds its bytes (at most 1 MiB).
    Request : {
        method : Str,
        path : Str,
        query : Str,
        headers : List((Str, Str)),
        body : List(U8),
    }

    ## A response. A header name or value the platform can't send (a line
    ## break in it, for instance) or a status outside 100 to 999 turns the
    ## whole response into a 500, so a request can never inject a header.
    Response : {
        status : U16,
        headers : List((Str, Str)),
        body : List(U8),
    }

    json : U16, Str -> Response
    json = |status, text| {
        status: status,
        headers: [("content-type", "application/json")],
        body: Str.to_utf8(text),
    }

    problem : U16, Str -> Response
    problem = |status, title| {
        encoded = List.fold(title_bytes(title), [], escape_byte)
        body = List.concat(Str.to_utf8("{\"title\":\""), encoded)
        suffix = Str.concat("\",\"status\":", Str.concat(status.to_str(), "}"))
        {
            status: status,
            headers: [("content-type", "application/problem+json")],
            body: List.concat(body, Str.to_utf8(suffix)),
        }
    }

    ## Bound decoded problem titles, including the three-byte ellipsis.
    title_bytes : Str -> List(U8)
    title_bytes = |title| {
        bytes = Str.to_utf8(title)
        if List.len(bytes) <= 200 {
            bytes
        } else {
            prefix = valid_utf8_prefix(List.take_first(bytes, 197))
            List.concat(prefix, Str.to_utf8("…"))
        }
    }

    ## The input is a prefix of valid UTF-8. At most three trailing bytes
    ## belong to an incomplete code point.
    valid_utf8_prefix : List(U8) -> List(U8)
    valid_utf8_prefix = |bytes| match Str.from_utf8(bytes) {
        Ok(_) => bytes
        Err(_) => valid_utf8_prefix(List.drop_last(bytes, 1))
    }

    escape_byte : List(U8), U8 -> List(U8)
    escape_byte = |out, byte| {
        if byte == 34 or byte == 92 {
            List.append(List.append(out, 92), byte)
        } else if byte < 32 {
            high = U8.div_trunc_by(byte, 16)
            low = U8.rem_by(byte, 16)
            List.concat(out, [92, 117, 48, 48, hex(high), hex(low)])
        } else {
            List.append(out, byte)
        }
    }

    hex : U8 -> U8
    hex = |n| if n < 10 48 + n else 87 + n
}
