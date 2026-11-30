package main

// Unit tests of the parts without effects: `go test ./...`.

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"reflect"
	"testing"
	"time"
)

func TestBearer(t *testing.T) {
	if token, ok := Bearer("Bearer abc.def.ghi"); !ok || token != "abc.def.ghi" {
		t.Errorf("got %q, %v", token, ok)
	}
	if _, ok := Bearer("abc.def.ghi"); ok {
		t.Error("a header without Bearer has a token")
	}
}

func TestShortKey(t *testing.T) {
	env := map[string]string{"JWT_KEY": "too short", "JWT_ISSUER": "me", "JWT_AUDIENCE": "notes"}
	_, problems := ReadSettings(func(name string) (string, bool) { v, ok := env[name]; return v, ok })
	if !reflect.DeepEqual(problems, []string{"JWT_KEY should be a key of at least 32 bytes"}) {
		t.Errorf("got %v", problems)
	}
}

func TestNewNote(t *testing.T) {
	got, err := DecodeNewNote([]byte(`{"title": "Milk", "body": "2 litres"}`))
	if err != nil || got != (NewNote{Title: "Milk", Body: "2 litres"}) {
		t.Errorf("got %v, %v", got, err)
	}
	if _, err := DecodeNewNote([]byte(`{"title": "Milk"}`)); err == nil {
		t.Error("a note without a body is fine")
	}
}

func TestNoteJSON(t *testing.T) {
	note := Note{
		ID:      "0190c3a5-7b1e-7cc0-8a3b-2f1e7d6c5b4a",
		Title:   "Milk",
		Body:    "2 litres",
		Created: time.UnixMilli(1795521600000),
		Owner:   "ada",
	}
	out, _ := json.Marshal(EncodeNote(note))
	want := `{"id":"0190c3a5-7b1e-7cc0-8a3b-2f1e7d6c5b4a","title":"Milk","body":"2 litres","created":"2026-11-24T12:00:00.000Z","owner":"ada"}`
	if string(out) != want {
		t.Errorf("got %s", out)
	}
}

func TestTokens(t *testing.T) {
	key := []byte("a test key of at least thirty-two bytes, never a real one")
	policy := Policy{Issuer: "me", Audience: "notes", TokenType: "JWT"}
	part := func(v any) string { b, _ := json.Marshal(v); return base64.RawURLEncoding.EncodeToString(b) }
	input := part(map[string]string{"alg": "HS256", "typ": "JWT"}) + "." +
		part(map[string]any{"iss": "me", "aud": "notes", "sub": "ada", "exp": 2000})
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(input))
	token := input + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))

	if id, err := Verify(key, policy, 1000, token); err != nil || id.Subject != "ada" {
		t.Errorf("got %v, %v", id, err)
	}
	if _, err := Verify(key, policy, 2000, token); !errors.Is(err, ErrExpired) {
		t.Errorf("got %v", err)
	}
	if _, err := Verify(key, policy, 1000, token[:len(token)-2]+"AA"); !errors.Is(err, ErrWrongMAC) {
		t.Errorf("got %v", err)
	}
}
