# Package API

## Jwt

### Error

```elm
type Error
    = MalformedToken
    | InvalidMac
    | InvalidHeader
    | InvalidClaims
    | WrongIssuer
    | WrongAudience
    | Expired
    | NotYetValid
```

### Identity

```elm
type alias Identity = { issuer : Str, subject : Str }
```

### MacInput

```elm
type alias MacInput = { signingInput : List U8, mac : List U8 }
```

### Policy

```elm
type alias Policy = { issuer : Str, audience : Str, tokenType : Str }
```

The trusted issuer, intended audience and protected header type.

### UncheckedToken

```elm
type UncheckedToken
```

A token with its MAC input attached. The claims are still unverified.

### VerifyMac

```elm
type alias VerifyMac = List U8 -> List U8 -> Bool
```

Check an HS256 MAC. Receives the original signing bytes and the
decoded 32-byte MAC, in that order. Bind this function to the key of the
configured issuer using a cryptographic library's constant-time verifier.

### finish

```elm
finish : Policy -> Int -> Bool -> UncheckedToken -> Result Identity Error
```

Complete verification with the verifier's verdict for this token's
MAC input. A failed MAC check stops verification before any claims are read.

### macInput

```elm
macInput : UncheckedToken -> MacInput
```

### prepare

```elm
prepare : Str -> Result UncheckedToken Error
```

Read the compact form and decode the MAC for a verifier at the app boundary.

### verify

```elm
verify : VerifyMac -> Policy -> Int -> Str -> Result Identity Error
```

Verify a compact HS256 JWT at the given Unix time in seconds.
The payload is read only after successful MAC and protected header checks.
