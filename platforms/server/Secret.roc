import SecretSetting

## A secret: a password, a key, a token. The app gets one from its settings
## (`Config.secret "API_KEY"`) and can only hand it to the platform or compare
## a value with it: there is no way back to text, so a secret can't end up
## in a log, a response or an error message (rule R2). `Str.inspect` and
## `dbg` show `<secret>`.
##
## (In this file the arguments are in Roc's order: punk passes the secret
## last.)
Secret :: { source : SecretSetting }.{
    ## A secret made in the program. For tests: a real secret comes from the
    ## settings, not from the source code.
    from_text : Str -> Secret
    from_text = |text| { source: SecretSetting.unnamed(text) }

    ## The platform's configuration decoder supplies the opaque setting reference.
    from_setting : SecretSetting -> Secret
    from_setting = |reference| { source: reference }

    ## The opaque reference a hosted capability can use to look up this setting.
    setting : Secret -> SecretSetting
    setting = |secret| secret.source

    ## The text is the secret, in punk `Secret.matches token apiKey`. Every
    ## byte is compared, also after the first difference, so the time it
    ## takes tells nothing about where they differ (only whether the lengths
    ## differ).
    matches : Secret, Str -> Bool
    matches = |secret, text| {
        a = Str.to_utf8(SecretSetting.value(secret.source))
        b = Str.to_utf8(text)
        if List.len(a) != List.len(b) {
            False
        } else {
            difference(a, b, 0, 0) == 0
        }
    }

    difference : List(U8), List(U8), U64, U8 -> U8
    difference = |a, b, i, found| match (List.get(a, i), List.get(b, i)) {
        (Ok(x), Ok(y)) => difference(a, b, i + 1, U8.bitwise_or(found, U8.bitwise_xor(x, y)))
        _ => found
    }

    ## Whether `mac` is the HMAC-SHA256 of `input` with this secret as the
    ## key (the bytes of its text), in punk
    ## `Secret.verifyHmacSha256! input mac key`. This is the check of an
    ## HS256 JSON Web Token: `input` is its `header.payload` and `mac` its
    ## decoded signature (see the jwt package's `Jwt.prepare` and
    ## `Jwt.finish`). The host computes it with RustCrypto's `hmac` and
    ## `sha2` and compares in constant time; the key never leaves it. A key
    ## shorter than 32 bytes never verifies anything (RFC 7518 asks for at
    ## least the size of the hash): read it with `Config.signingKey`, which
    ## refuses such a key when the server starts.
    verify_hmac_sha256! : Secret, List(U8), List(U8) => Bool
    verify_hmac_sha256! = |secret, input, mac| verify_hmac_sha256_host!(SecretSetting.value(secret.source), input, mac) == 1

    ## What the host gives: 1 when the MAC fits, 0 otherwise. Roc's order:
    ## the key, the input, the MAC.
    verify_hmac_sha256_host! : Str, List(U8), List(U8) => U8

    ## The HMAC-SHA256 of `input` with this secret as the key, in punk
    ## `Secret.signHmacSha256! input key`: the signature of an HS256 JSON Web
    ## Token, whose `input` is `header.payload` (see the jwt package's
    ## `Jwt.unsigned`, `Jwt.toSign` and `Jwt.signed`). The host computes it
    ## with the same code as `Sim.signedToken!`; the key never leaves it. A
    ## key shorter than 32 bytes gives an empty list, which `Jwt.signed`
    ## refuses: read the key with `Config.signingKey`, which refuses such a
    ## key when the server starts.
    sign_hmac_sha256! : Secret, List(U8) => List(U8)
    sign_hmac_sha256! = |secret, input| sign_hmac_sha256_host!(SecretSetting.value(secret.source), input)

    ## What the host gives: the 32-byte MAC, or an empty list for a short
    ## key. Roc's order: the key, the input.
    sign_hmac_sha256_host! : Str, List(U8) => List(U8)

    ## What `Str.inspect` and `dbg` show.
    to_inspect : Secret -> Str
    to_inspect = |_| "<secret>"
}
