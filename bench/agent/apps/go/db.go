package main

// The notes in Postgres: the migrations, and the queries of the app.

import (
	"context"
	"embed"
	"errors"
	"io/fs"
	"sort"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Note is a note, as stored.
type Note struct {
	ID      string
	Title   string
	Body    string
	Created time.Time
	Owner   string
}

//go:embed migrations/*.sql
var migrations embed.FS

// Migrate applies the migrations in migrations/ that weren't applied yet, in the order of
// their names (001_notes.sql, 002_...), each in a transaction. It returns the names it applied.
func Migrate(ctx context.Context, pool *pgxpool.Pool) ([]string, error) {
	_, err := pool.Exec(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations
		(name text PRIMARY KEY, applied timestamptz NOT NULL DEFAULT now())`)
	if err != nil {
		return nil, err
	}
	names, err := fs.Glob(migrations, "migrations/*.sql")
	if err != nil {
		return nil, err
	}
	sort.Strings(names)
	var applied []string
	for _, path := range names {
		name := path[len("migrations/"):]
		var done bool
		err := pool.QueryRow(ctx, "SELECT EXISTS (SELECT 1 FROM schema_migrations WHERE name = $1)", name).Scan(&done)
		if err != nil {
			return nil, err
		}
		if done {
			continue
		}
		sql, err := migrations.ReadFile(path)
		if err != nil {
			return nil, err
		}
		err = pgx.BeginFunc(ctx, pool, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, string(sql)); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, "INSERT INTO schema_migrations (name) VALUES ($1)", name)
			return err
		})
		if err != nil {
			return nil, err
		}
		applied = append(applied, name)
	}
	return applied, nil
}

const noteColumns = "id::text, title, body, created, owner"

func scanNote(row pgx.Row) (Note, error) {
	var n Note
	err := row.Scan(&n.ID, &n.Title, &n.Body, &n.Created, &n.Owner)
	return n, err
}

// AllNotes is every note, newest first.
func AllNotes(ctx context.Context, pool *pgxpool.Pool) ([]Note, error) {
	rows, err := pool.Query(ctx, "SELECT "+noteColumns+" FROM notes ORDER BY created DESC")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	notes := []Note{}
	for rows.Next() {
		n, err := scanNote(rows)
		if err != nil {
			return nil, err
		}
		notes = append(notes, n)
	}
	return notes, rows.Err()
}

// FindNote is the note id, or nil when there is none.
func FindNote(ctx context.Context, pool *pgxpool.Pool, id string) (*Note, error) {
	n, err := scanNote(pool.QueryRow(ctx, "SELECT "+noteColumns+" FROM notes WHERE id = $1", id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &n, nil
}

// InsertNote stores a new note.
func InsertNote(ctx context.Context, pool *pgxpool.Pool, n Note) error {
	_, err := pool.Exec(ctx,
		"INSERT INTO notes (id, title, body, created, owner) VALUES ($1, $2, $3, $4, $5)",
		n.ID, n.Title, n.Body, n.Created, n.Owner)
	return err
}

// RemoveNote removes the note id of owner, and says how many notes it removed (0 or 1).
func RemoveNote(ctx context.Context, pool *pgxpool.Pool, owner, id string) (int64, error) {
	tag, err := pool.Exec(ctx, "DELETE FROM notes WHERE id = $1 AND owner = $2", id, owner)
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}
