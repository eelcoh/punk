package main

// Notes: a JSON API with its notes in Postgres. Each note has an owner, the user who wrote
// it. A user is who a JSON Web Token says (its `sub`), signed with the server's key.
//
//   - GET /notes: all notes, as a JSON array, newest first.
//   - POST /notes with {"title": "...", "body": "..."}: a new note, 201 with the note.
//   - GET /notes/<id>: one note, 404 if there is none.
//   - DELETE /notes/<id>: removes it, 204.
//
// POST and DELETE need the header `Authorization: Bearer <token>`, a valid token; without one
// they are a 401. A user removes only their own notes: someone else's is a 404, as if it
// weren't there.

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// Settings is what the app needs from the server's settings.
type Settings struct {
	JWTKey []byte
	Policy Policy
}

// ReadSettings reads the settings from the environment, or says what is wrong with them.
func ReadSettings(getenv func(string) (string, bool)) (Settings, []string) {
	var problems []string
	key, hasKey := getenv("JWT_KEY")
	issuer, hasIssuer := getenv("JWT_ISSUER")
	audience, hasAudience := getenv("JWT_AUDIENCE")
	if !hasKey {
		problems = append(problems, "JWT_KEY is missing")
	} else if len(key) < 32 {
		problems = append(problems, "JWT_KEY should be a key of at least 32 bytes")
	}
	if !hasIssuer {
		problems = append(problems, "JWT_ISSUER is missing")
	}
	if !hasAudience {
		problems = append(problems, "JWT_AUDIENCE is missing")
	}
	if problems != nil {
		return Settings{}, problems
	}
	return Settings{
		JWTKey: []byte(key),
		Policy: Policy{Issuer: issuer, Audience: audience, TokenType: "JWT"},
	}, nil
}

// App is the notes API: its settings, the database, and the clock.
type App struct {
	Settings Settings
	Pool     *pgxpool.Pool
	Now      func() time.Time
}

// User is a user of the API: who their token says they are.
type User struct {
	ID string
}

// Routes is the API's routes.
func (a *App) Routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /notes", a.list)
	mux.HandleFunc("POST /notes", a.withUser(a.create))
	mux.HandleFunc("POST /notes/", a.withUser(a.create))
	mux.HandleFunc("GET /notes/{id}", a.show)
	mux.HandleFunc("DELETE /notes/{id}", a.withUser(a.remove))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		problemJSON(w, http.StatusNotFound, "not found")
	})
	return mux
}

var uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// noteID is the note id in the path, or "" when it isn't a UUID.
func noteID(r *http.Request) string {
	id := r.PathValue("id")
	if !uuidPattern.MatchString(id) {
		return ""
	}
	return strings.ToLower(id)
}

// withUser lets a request through with the user of its token, and is a 401 without a valid one.
func (a *App) withUser(next func(http.ResponseWriter, *http.Request, User)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token, ok := Bearer(r.Header.Get("Authorization"))
		if !ok {
			token = ""
		}
		identity, err := Verify(a.Settings.JWTKey, a.Settings.Policy, a.Now().Unix(), token)
		if err != nil {
			// The client doesn't learn what was wrong with the token: that is for the log.
			slog.Info("refused a token: " + err.Error())
			problemJSON(w, http.StatusUnauthorized, "this needs a valid token")
			return
		}
		next(w, r, User{ID: identity.Subject})
	}
}

// Bearer is the token of `Authorization: Bearer <token>`, and false for another header.
func Bearer(header string) (string, bool) {
	token, ok := strings.CutPrefix(header, "Bearer ")
	if !ok {
		return "", false
	}
	return token, true
}

func (a *App) list(w http.ResponseWriter, r *http.Request) {
	notes, err := AllNotes(r.Context(), a.Pool)
	if err != nil {
		storageFailed(w, err)
		return
	}
	out := make([]NoteJSON, len(notes))
	for i, n := range notes {
		out[i] = EncodeNote(n)
	}
	writeJSON(w, http.StatusOK, out)
}

// NewNote is JSON in: what a client sends for a new note.
type NewNote struct {
	Title string `json:"title"`
	Body  string `json:"body"`
}

// DecodeNewNote reads a new note from a request body; the error says what was wrong.
func DecodeNewNote(body []byte) (NewNote, error) {
	var fields struct {
		Title *string `json:"title"`
		Body  *string `json:"body"`
	}
	if err := json.Unmarshal(body, &fields); err != nil {
		return NewNote{}, fmt.Errorf("the body is not a JSON object with strings `title` and `body`: %w", err)
	}
	if fields.Title == nil {
		return NewNote{}, errors.New("the field `title` is missing")
	}
	if fields.Body == nil {
		return NewNote{}, errors.New("the field `body` is missing")
	}
	return NewNote{Title: *fields.Title, Body: *fields.Body}, nil
}

func (a *App) create(w http.ResponseWriter, r *http.Request, user User) {
	body, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		problemJSON(w, http.StatusBadRequest, "the body could not be read")
		return
	}
	input, err := DecodeNewNote(body)
	if err != nil {
		problemJSON(w, http.StatusBadRequest, err.Error())
		return
	}
	note := Note{
		ID:      newUUID(),
		Title:   input.Title,
		Body:    input.Body,
		Created: a.Now().UTC().Truncate(time.Microsecond),
		Owner:   user.ID,
	}
	if err := InsertNote(r.Context(), a.Pool, note); err != nil {
		storageFailed(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, EncodeNote(note))
}

func (a *App) show(w http.ResponseWriter, r *http.Request) {
	id := noteID(r)
	if id == "" {
		problemJSON(w, http.StatusNotFound, "not found")
		return
	}
	note, err := FindNote(r.Context(), a.Pool, id)
	if err != nil {
		storageFailed(w, err)
		return
	}
	if note == nil {
		problemJSON(w, http.StatusNotFound, "no note "+id)
		return
	}
	writeJSON(w, http.StatusOK, EncodeNote(*note))
}

func (a *App) remove(w http.ResponseWriter, r *http.Request, user User) {
	id := noteID(r)
	if id == "" {
		problemJSON(w, http.StatusNotFound, "not found")
		return
	}
	count, err := RemoveNote(r.Context(), a.Pool, user.ID, id)
	if err != nil {
		storageFailed(w, err)
		return
	}
	if count == 0 {
		problemJSON(w, http.StatusNotFound, "no note "+id)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// NoteJSON is JSON out: what a client gets.
type NoteJSON struct {
	ID      string `json:"id"`
	Title   string `json:"title"`
	Body    string `json:"body"`
	Created string `json:"created"`
	Owner   string `json:"owner"`
}

// EncodeNote is a note as a client gets it.
func EncodeNote(n Note) NoteJSON {
	return NoteJSON{
		ID:      n.ID,
		Title:   n.Title,
		Body:    n.Body,
		Created: n.Created.UTC().Format("2006-01-02T15:04:05.000Z"),
		Owner:   n.Owner,
	}
}

func storageFailed(w http.ResponseWriter, err error) {
	slog.Error("storage failed: " + err.Error())
	problemJSON(w, http.StatusServiceUnavailable, "storage unavailable")
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("content-type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func problemJSON(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"error": message})
}

// newUUID is a random UUID (version 4).
func newUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
