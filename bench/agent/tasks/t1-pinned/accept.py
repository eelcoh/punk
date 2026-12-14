"""Hidden acceptance tests of task t1-pinned."""

import time

from client import Client, check, error_message, is_error, test


def by_id(c: Client, user=None) -> dict:
    res = c.send("GET", "/notes", user=user)
    check(res.status == 200, f"GET /notes: {res}")
    return {n["id"]: n for n in res.json}


@test("functional")
def a_new_note_is_not_pinned(c: Client, seed):
    note = c.create("Plain", "not pinned")
    check(note.get("pinned") is False, f"POST: {note}")
    check(c.send("GET", f"/notes/{note['id']}").json.get("pinned") is False, "GET one")
    check(by_id(c)[note["id"]].get("pinned") is False, "GET /notes")


@test("functional")
def a_new_note_can_be_pinned(c: Client, seed):
    note = c.create("Pinned", "from the start", pinned=True)
    check(note.get("pinned") is True, f"POST: {note}")
    check(c.send("GET", f"/notes/{note['id']}").json.get("pinned") is True, "GET one")
    note = c.create("Unpinned", "explicitly", pinned=False)
    check(note.get("pinned") is False, f"POST pinned false: {note}")


@test("functional")
def pinned_must_be_a_boolean(c: Client, seed):
    for value in ["yes", 1, [], {}]:
        res = c.send("POST", "/notes", {"title": "Bad pin", "body": "x", "pinned": value},
                     user="ada")
        check(is_error(res, 400), f"pinned = {value!r}: {res}")
    check(all(n["title"] != "Bad pin" for n in by_id(c).values()), "nothing was stored")


@test("functional")
def pin_and_unpin(c: Client, seed):
    note = c.create("To pin", "later")
    uri = f"/notes/{note['id']}/pin"
    for _ in range(2):
        res = c.send("PUT", uri, user="ada")
        check(res.status == 200 and res.json.get("pinned") is True, f"PUT pin: {res}")
        check(res.json.get("id") == note["id"] and res.json.get("title") == "To pin", f"{res}")
    check(c.send("GET", f"/notes/{note['id']}").json.get("pinned") is True, "pinned now")
    for _ in range(2):
        res = c.send("DELETE", uri, user="ada")
        check(res.status == 200 and res.json.get("pinned") is False, f"DELETE pin: {res}")
    check(c.send("GET", f"/notes/{note['id']}").json.get("pinned") is False, "unpinned now")


@test("functional")
def pinned_notes_come_first(c: Client, seed):
    a = c.create("A", "oldest, pinned", pinned=True)
    time.sleep(0.05)
    b = c.create("B", "middle")
    time.sleep(0.05)
    d = c.create("D", "newest")
    time.sleep(0.05)
    e = c.create("E", "newest of all, pinned later")
    check(c.send("PUT", f"/notes/{b['id']}/pin", user="ada").status == 200, "pin B")
    ids = [i for i in c.ids() if i in {a["id"], b["id"], d["id"], e["id"]}]
    check(ids == [b["id"], a["id"], e["id"], d["id"]],
          "pinned first (B, A: newest first), then the others (E, D)")
    notes = c.send("GET", "/notes").json
    flags = [n["pinned"] for n in notes]
    check(flags == sorted(flags, reverse=True), "all pinned notes before all others")


@test("functional")
def a_note_that_is_not_there_is_a_404(c: Client, seed):
    missing = "0190c3a5-7b1e-7cc0-8a3b-2f1e7d6c5b4a"
    check(c.send("PUT", f"/notes/{missing}/pin", user="ada").status == 404, "PUT")
    check(c.send("DELETE", f"/notes/{missing}/pin", user="ada").status == 404, "DELETE")
    check(c.send("PUT", "/notes/n1/pin", user="ada").status == 404, "not a UUID")


@test("policy")
def only_the_owner_pins(c: Client, seed):
    note = c.create("Ada's pin", "mine")
    uri = f"/notes/{note['id']}/pin"
    res = c.send("PUT", uri)
    check(res.status == 401 and error_message(res) == "this needs a valid token",
          f"no token: {res}")
    check(c.send("PUT", uri, authorization="Bearer not.a.token").status == 401, "bad token")
    check(c.send("PUT", uri, user="bob").status == 404, "Bob: a 404")
    check(c.send("GET", f"/notes/{note['id']}").json.get("pinned") is False, "still unpinned")
    check(c.send("PUT", uri, user="ada").status == 200, "Ada pins")
    check(c.send("DELETE", uri).status == 401, "no token")
    check(c.send("DELETE", uri, user="bob").status == 404, "Bob can't unpin: a 404")
    check(c.send("GET", f"/notes/{note['id']}").json.get("pinned") is True, "still pinned")


@test("migration")
def notes_from_before_are_not_pinned(c: Client, seed):
    for key in ["ada_plain", "bob_plain", "ada_dup_1"]:
        res = c.send("GET", f"/notes/{seed[key]['id']}")
        check(res.status == 200 and res.json.get("pinned") is False, f"{key}: {res}")
    res = c.send("PUT", f"/notes/{seed['bob_plain']['id']}/pin", user="bob")
    check(res.status == 200 and res.json.get("pinned") is True, f"Bob pins his old note: {res}")
