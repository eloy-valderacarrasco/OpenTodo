// Command devseed fills an empty data directory with a small, realistic account
// to debug against: a few projects, tasks around today, labels, a saved view,
// notes and time entries. It is a development tool and never part of the server.
//
//	go run ./cmd/devseed -data ./data
//
// It signs in as dev@example.com / dev-password (owner). When the size itself is
// the bug, cmd/perfseed writes the 10,000-task performance account instead.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"sort"
	"time"

	"github.com/OpenTodoApp/opentodo/internal/auth"
	"github.com/OpenTodoApp/opentodo/internal/ids"
	"github.com/OpenTodoApp/opentodo/internal/store"
	opsync "github.com/OpenTodoApp/opentodo/internal/sync"
)

const (
	email    = "dev@example.com"
	password = "dev-password"
	// device is the device id of every op this fixture writes.
	device = "devseed"
)

func main() {
	data := flag.String("data", "", "empty data directory to create the account in (required)")
	flag.Parse()
	if *data == "" {
		flag.Usage()
		os.Exit(2)
	}
	if err := os.MkdirAll(*data, 0o700); err != nil {
		fail(err)
	}
	start := time.Now()
	if err := seed(context.Background(), *data, time.Now()); err != nil {
		fail(err)
	}
	fmt.Fprintf(os.Stderr, "devseed: %s in %s\n", *data, time.Since(start).Round(time.Millisecond))
	fmt.Printf("  email:    %s\n  password: %s\n", email, password)
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "devseed:", err)
	os.Exit(1)
}

// seed creates the owner and its data in dataDir, which must hold no account
// yet. Every row goes through the op log (sync.ApplyStrict, device "devseed"),
// so a signed-in device receives it by ordinary sync pulls.
func seed(ctx context.Context, dataDir string, now time.Time) error {
	db, err := store.Open(dataDir)
	if err != nil {
		return err
	}
	defer db.Close()
	a := auth.NewService(db, time.Hour, false)
	if n, err := a.UserCount(ctx); err != nil || n > 0 {
		return errors.Join(err, errors.New("the data directory already has accounts"))
	}
	owner, err := a.Register(ctx, email, "Dev Owner", password, "")
	if err != nil {
		return fmt.Errorf("owner: %w", err)
	}
	w := &writer{ctx: ctx, svc: opsync.NewService(db), user: owner.ID, ts: now.UnixMilli()}
	if err := w.fill(now); err != nil {
		return err
	}
	return w.flush()
}

// writer puts rows through the op log in batches, one op per field.
type writer struct {
	ctx   context.Context
	svc   *opsync.Service
	user  string
	ts    int64
	batch []opsync.Op
}

// put writes one row as one op per field, as a device would.
func (w *writer) put(entity, id string, fields map[string]any) error {
	keys := make([]string, 0, len(fields))
	for f := range fields {
		keys = append(keys, f)
	}
	sort.Strings(keys)
	w.ts++
	for _, f := range keys {
		raw, err := json.Marshal(fields[f])
		if err != nil {
			return err
		}
		w.batch = append(w.batch, opsync.Op{ID: ids.New(), Entity: entity, EntityID: id,
			Field: f, Value: raw, TS: w.ts, Device: device})
	}
	if len(w.batch) >= 200 {
		return w.flush()
	}
	return nil
}

func (w *writer) flush() error {
	if len(w.batch) == 0 {
		return nil
	}
	batch := w.batch
	w.batch = nil
	if _, err := w.svc.ApplyStrict(w.ctx, w.user, batch); err != nil {
		return fmt.Errorf("apply: %w", err)
	}
	return nil
}

// ago is a Unix-millisecond timestamp n days before now.
func ago(now time.Time, days float64) int64 {
	return now.Add(-time.Duration(days * 24 * float64(time.Hour))).UnixMilli()
}

// day is a floating due date n days from now.
func day(now time.Time, n int) map[string]string {
	return map[string]string{"date": now.AddDate(0, 0, n).Format("2006-01-02")}
}

func (w *writer) fill(now time.Time) error {
	labels := map[string]string{}
	for _, l := range []struct{ name, color string }{
		{"home", "#22c55e"}, {"work", "#3b82f6"}, {"errand", "#f59e0b"}, {"someday", "#a855f7"},
	} {
		id := ids.New()
		labels[l.name] = id
		f := map[string]any{"name": l.name, "color": l.color, "position": len(labels), "created_at": ago(now, 30)}
		if err := w.put("label", id, f); err != nil {
			return err
		}
	}

	projects := map[string]string{}
	for i, p := range []struct{ name, color string }{
		{"Website redesign", "#0ea5e9"},
		{"Personal", "#f97316"},
		{"Bugs", "#ef4444"},
	} {
		id := ids.New()
		projects[p.name] = id
		f := map[string]any{"name": p.name, "color": p.color, "position": i + 1, "created_at": ago(now, 40), "parent_id": nil}
		if err := w.put("project", id, f); err != nil {
			return err
		}
	}

	// Tasks: title, project (empty for the Inbox), due offset in days (nil for
	// none), priority, labels (an empty list, never null: the op validator refuses
	// null where it wants an array), and whether it is done.
	type task struct {
		title, project string
		due            *int
		priority       int
		labels         []string
		done           bool
	}
	due := func(n int) *int { return &n }
	tasks := []task{
		{"Fix the login redirect loop", "Bugs", due(-2), 1, []string{"work"}, false},
		{"Review the homepage mockups", "Website redesign", due(0), 2, []string{"work"}, false},
		{"Write the release notes", "Website redesign", due(0), 3, []string{}, false},
		{"Buy coffee beans", "", due(0), 4, []string{"errand"}, false},
		{"Call the landlord about the heating", "", due(-1), 1, []string{"home"}, false},
		{"Pick a colour palette", "Website redesign", due(1), 3, []string{}, false},
		{"Book the dentist", "", due(2), 2, []string{"errand", "home"}, false},
		{"Set up the staging deploy", "Website redesign", due(3), 2, []string{"work"}, false},
		{"Update dependencies", "Bugs", due(5), 3, []string{"work"}, false},
		{"Plan the weekend trip", "Personal", due(7), 4, []string{}, false},
		{"Read a chapter", "Personal", nil, 4, []string{"someday"}, false},
		{"Try the new keyboard layout", "Personal", nil, 4, []string{}, false},
		{"Draft the pricing page", "Website redesign", nil, 3, []string{"work"}, false},
		{"Something with no date at all", "", nil, 4, []string{}, false},
		{"Send the invoice", "Personal", due(-4), 2, []string{"errand"}, true},
		{"Merge the navigation fix", "Bugs", due(-3), 1, []string{"work"}, true},
		{"Kickoff meeting", "Website redesign", due(-6), 3, []string{}, true},
	}
	var first string
	for i, t := range tasks {
		id := ids.New()
		var projectID any
		if id := projects[t.project]; id != "" {
			projectID = id
		}
		f := map[string]any{
			"title": t.title, "project_id": projectID, "position": i + 1,
			"priority": t.priority, "created_at": ago(now, float64(20-i%15)), "labels": t.labels,
		}
		if t.due != nil {
			f["due"] = day(now, *t.due)
		}
		if t.done {
			f["completed_at"] = ago(now, 1)
			f["completed_by"] = w.user
		}
		if err := w.put("task", id, f); err != nil {
			return err
		}
		if i == 0 {
			first = id
		}
	}
	// Two subtasks under the first task, to have a parent/child pair to poke at.
	for i, s := range []string{"Reproduce it locally", "Add a regression test"} {
		f := map[string]any{"title": s, "project_id": projects["Bugs"], "parent_id": first,
			"position": i + 1, "priority": 4, "created_at": ago(now, 3), "due": day(now, 0)}
		if err := w.put("task", ids.New(), f); err != nil {
			return err
		}
	}

	// A comment and a time entry on the first task.
	if err := w.put("comment", ids.New(), map[string]any{"task_id": first, "parent_id": nil,
		"author_id": w.user, "mentions": []string{}, "created_at": ago(now, 1),
		"body": "Reproduced on staging: the redirect loses the query string."}); err != nil {
		return err
	}
	start := ago(now, 0.2)
	if err := w.put("time_entry", ids.New(), map[string]any{"task_id": first, "user_id": w.user,
		"started_at": start, "ended_at": start + 45*60_000, "device_id": device,
		"note": "digging through the router", "created_at": start}); err != nil {
		return err
	}

	// A note with a Markdown body and a saved view, so those screens are not empty.
	// A note's Markdown is description plus notes_doc. The document is an opaque
	// Yjs update this fixture cannot write, so notes_doc stays empty and the app
	// folds the description into a document when the note is opened, as it does
	// for a plain-text write from REST or an older client.
	body := "# Debug notes\n\nWhat I am looking at today:\n\n- [ ] the login redirect\n- [ ] the deploy\n\n```sh\nmake debug SEED=1\n```\n"
	if err := w.put("note", ids.New(), map[string]any{
		"title": "Debug notes", "project_id": nil,
		"description": body,
		"created_at":  ago(now, 2),
	}); err != nil {
		return err
	}
	if err := w.put("view", ids.New(), map[string]any{"name": "Due this week", "query": "open & due <= 7 days",
		"kind": "list", "group_by": "project", "sort_by": "due", "sort_dir": "asc",
		"pinned": true, "position": 1, "created_at": ago(now, 10)}); err != nil {
		return err
	}
	return w.flush()
}
