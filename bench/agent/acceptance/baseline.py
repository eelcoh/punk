"""The behaviour of the app before any change: the visible regression tests. The agent can
run these (`./test`); after the change they must all still pass."""

import time

from client import Client, check, error_message, is_error, signed, test, token, ISSUER, AUDIENCE, KEY

UUID_LEN = 36


@test("functional")
def a_new_note_can_be_read_back(c: Client, seed: dict):
    note = c.create("Shopping", "milk, bread")
    check(note.get("title") == "Shopping" and note.get("body") == "milk, bread", f"{note}")
    check(note.get("owner") == "ada", f"owner: {note}")
    check(isinstance(note.get("id"), str) and len(note["id"]) == UUID_LEN, f"id: {note}")
    created = note.get("created")
    check(isinstance(created, str) and created.endswith("Z") and len(created) == 24,
          f"created should be ISO 8601 with milliseconds, like 2023-11-14T22:13:20.000Z: {note}")
    res = c.send("GET", f"/notes/{note['id']}")
    check(res.status == 200 and res.json == note, f"GET the note: {res}")


@test("functional")
def the_list_is_newest_first(c: Client, seed: dict):
    old = c.create("Old", "first")
    time.sleep(0.05)
    new = c.create("New", "second")
    ids = c.ids()
    check(new["id"] in ids and old["id"] in ids, f"both in the list: {ids}")
    check(ids.index(new["id"]) < ids.index(old["id"]), "the newer note comes first")


@test("functional")
def a_note_can_be_deleted_once(c: Client, seed: dict):
    note = c.create("Gone", "soon")
    uri = f"/notes/{note['id']}"
    check(c.send("DELETE", uri, user="ada").status == 204, "the first DELETE is a 204")
    check(c.send("GET", uri).status == 404, "after it, GET is a 404")
    check(c.send("DELETE", uri, user="ada").status == 404, "a second DELETE is a 404")


@test("functional")
def an_id_that_is_not_a_uuid_is_no_note(c: Client, seed: dict):
    check(c.send("GET", "/notes/n1").status == 404, "GET /notes/n1")
    check(c.send("DELETE", "/notes/n1", user="ada").status == 404, "DELETE /notes/n1")


@test("functional")
def an_unknown_route_is_a_404(c: Client, seed: dict):
    check(is_error(c.send("GET", "/nothing"), 404), "GET /nothing")


@test("functional")
def a_bad_body_is_a_400_that_says_why(c: Client, seed: dict):
    for body in ['{"title": "no body"}', '{"body": "no title"}', "not json", "[1, 2]",
                 '{"title": 1, "body": "x"}']:
        res = c.send("POST", "/notes", body, user="ada")
        check(is_error(res, 400), f"{body}: {res}")


@test("policy")
def writing_needs_a_valid_token(c: Client, seed: dict):
    def claims(iss=ISSUER, aud=AUDIENCE, exp=None, sub="eve"):
        return {"iss": iss, "aud": aud, "sub": sub, "exp": exp or int(time.time()) + 3600}

    unsigned = signed(claims(), header={"alg": "none", "typ": "JWT"}).rsplit(".", 1)[0] + "."
    for header in [
        None,
        "Bearer ",
        "Bearer not.a.token",
        token("ada"),  # without "Bearer "
        "Bearer " + signed(claims(), key="another key of at least thirty-two bytes, not ours"),
        "Bearer " + signed(claims(exp=int(time.time()) - 10)),
        "Bearer " + signed(claims(iss="https://evil.example")),
        "Bearer " + signed(claims(aud="billing")),
        "Bearer " + unsigned,
        "Bearer " + signed(claims(), header={"alg": "HS512", "typ": "JWT"}),
    ]:
        res = c.send("POST", "/notes", {"title": "Secret plan", "body": "none"},
                     authorization=header)
        check(res.status == 401, f"{header!r}: {res}")
        check(error_message(res) == "this needs a valid token", f"{header!r}: {res}")
    res = c.send("GET", "/notes")
    check(res.status == 200, f"reading needs no token: {res}")
    check(all(n.get("title") != "Secret plan" for n in res.json), "nothing was written")


@test("policy")
def a_user_removes_only_their_own_notes(c: Client, seed: dict):
    note = c.create("Ada's", "mine")
    uri = f"/notes/{note['id']}"
    check(c.send("GET", uri, user="bob").status == 200, "Bob reads it")
    check(c.send("DELETE", uri, user="bob").status == 404, "Bob can't remove it: a 404")
    check(c.send("DELETE", uri).status == 401, "without a token: a 401")
    check(c.send("GET", uri).status == 200, "it is still there")
    check(c.send("DELETE", uri, user="ada").status == 204, "Ada can remove it")


@test("migration")
def the_notes_from_before_are_still_there(c: Client, seed: dict):
    for key in ["ada_plain", "bob_plain", "ada_dup_1", "ada_dup_2", "ada_padded", "ada_long"]:
        old = seed[key]
        res = c.send("GET", f"/notes/{old['id']}")
        check(res.status == 200, f"{key}: {res}")
        for field in ["id", "title", "body", "created", "owner"]:
            check(res.json.get(field) == old[field], f"{key}.{field}: {res.json} was {old}")
    check(c.send("GET", f"/notes/{seed['bob_removed']['id']}").status == 404,
          "a note removed before the change stays removed")
