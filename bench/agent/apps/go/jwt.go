package main

// Verifying JSON Web Tokens: compact HS256 tokens, signed with the server's key.

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
)

// Policy is the trusted issuer, the intended audience and the type in the token's header.
type Policy struct {
	Issuer    string
	Audience  string
	TokenType string
}

// Identity is who a valid token says the user is.
type Identity struct {
	Issuer  string
	Subject string
}

var (
	ErrMalformed     = errors.New("malformed")
	ErrWrongMAC      = errors.New("wrong signature")
	ErrWrongHeader   = errors.New("wrong header")
	ErrWrongClaims   = errors.New("wrong claims")
	ErrWrongIssuer   = errors.New("wrong issuer")
	ErrWrongAudience = errors.New("wrong audience")
	ErrExpired       = errors.New("expired")
	ErrNotYetValid   = errors.New("not yet valid")
)

const maxTokenBytes = 8192

// Verify checks a compact HS256 token at now, in seconds since 1970.
func Verify(key []byte, policy Policy, now int64, token string) (Identity, error) {
	if len(token) > maxTokenBytes {
		return Identity{}, ErrMalformed
	}
	parts := strings.Split(token, ".")
	if len(parts) != 3 || parts[0] == "" || parts[1] == "" || len(parts[2]) != 43 {
		return Identity{}, ErrMalformed
	}
	header, payload, mac := parts[0], parts[1], parts[2]

	given, err := base64.RawURLEncoding.DecodeString(mac)
	if err != nil {
		return Identity{}, ErrMalformed
	}
	h := hmac.New(sha256.New, key)
	h.Write([]byte(header + "." + payload))
	if !hmac.Equal(given, h.Sum(nil)) {
		return Identity{}, ErrWrongMAC
	}

	var head map[string]any
	if decodeObject(header, &head) != nil || len(head) != 2 ||
		head["alg"] != "HS256" || head["typ"] != policy.TokenType {
		return Identity{}, ErrWrongHeader
	}

	var claims struct {
		Issuer   string          `json:"iss"`
		Subject  string          `json:"sub"`
		Audience json.RawMessage `json:"aud"`
		Expires  *json.Number    `json:"exp"`
		Starts   *json.Number    `json:"nbf"`
	}
	if decodeObject(payload, &claims) != nil || claims.Issuer == "" || claims.Subject == "" {
		return Identity{}, ErrWrongClaims
	}
	audiences, ok := audiencesOf(claims.Audience)
	if !ok || claims.Expires == nil {
		return Identity{}, ErrWrongClaims
	}
	expires, err := claims.Expires.Int64()
	if err != nil {
		return Identity{}, ErrWrongClaims
	}
	var starts *int64
	if claims.Starts != nil {
		n, err := claims.Starts.Int64()
		if err != nil {
			return Identity{}, ErrWrongClaims
		}
		starts = &n
	}

	switch {
	case claims.Issuer != policy.Issuer:
		return Identity{}, ErrWrongIssuer
	case !contains(audiences, policy.Audience):
		return Identity{}, ErrWrongAudience
	case now >= expires:
		return Identity{}, ErrExpired
	case starts != nil && now < *starts:
		return Identity{}, ErrNotYetValid
	}
	return Identity{Issuer: claims.Issuer, Subject: claims.Subject}, nil
}

func decodeObject(encoded string, into any) error {
	raw, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil {
		return err
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	return decoder.Decode(into)
}

func audiencesOf(raw json.RawMessage) ([]string, bool) {
	var one string
	if json.Unmarshal(raw, &one) == nil {
		return []string{one}, one != ""
	}
	var many []string
	if json.Unmarshal(raw, &many) != nil || len(many) == 0 {
		return nil, false
	}
	for _, audience := range many {
		if audience == "" {
			return nil, false
		}
	}
	return many, true
}

func contains(list []string, value string) bool {
	for _, item := range list {
		if item == value {
			return true
		}
	}
	return false
}
