"""Hidden acceptance tests of task t2-private."""

import time

from client import Client, check, error_message, is_error, signed, test, ISSUER, AUDIENCE


@test("functional")
def a_new_note_is_public(c: Client, seed):
    note = c.create("Public", "for all")
    check(note.get("private") is False, f"POST: {note}")
    check(c.send("GET", f"/notes/{note['id']}").json.get("private") is False, "GET one")
    listed = [n for n in c.send("GET", "/notes").json if n["id"] == note["id"]]
    check(len(listed) == 1 and listed[0].get("private") is False, f"GET /notes: {listed}")


@test("functional")
def private_must_be_a_boolean(c: Client, seed):
    for value in ["yes", 1, []]:
        res = c.send("POST", "/notes", {"title": "Bad private", "body": "x", "private": value},
                     user="ada")
        check(is_error(res, 400), f"private = {value!r}: {res}")


@test("functional")
def the_owner_sees_their_private_note(c: Client, seed):
    note = c.create("Diary", "dear diary", private=True)
    check(note.get("private") is True, f"POST: {note}")
    res = c.send("GET", f"/notes/{note['id']}", user="ada")
    check(res.status == 200 and res.json == note, f"GET one as Ada: {res}")
    check(note["id"] in c.ids(user="ada"), "in Ada's list")


@test("functional")
def reading_with_a_token_shows_public_notes_too(c: Client, seed):
    note = c.create("Bob's public", "for all", user="bob")
    check(note["id"] in c.ids(user="ada"), "Ada sees Bob's public note")
    check(c.send("GET", f"/notes/{note['id']}", user="ada").status == 200, "GET one as Ada")


@test("functional")
def the_list_is_still_newest_first(c: Client, seed):
    old = c.create("Old private", "first", private=True)
    time.sleep(0.05)
    new = c.create("New public", "second")
    ids = c.ids(user="ada")
    check(ids.index(new["id"]) < ids.index(old["id"]), "newest first")


@test("policy")
def others_dont_see_a_private_note(c: Client, seed):
    note = c.create("Secret", "only for Ada", private=True)
    uri = f"/notes/{note['id']}"
    check(note["id"] not in c.ids(), "not in the list without a token")
    check(note["id"] not in c.ids(user="bob"), "not in Bob's list")
    res = c.send("GET", uri)
    check(res.status == 404, f"GET without a token: {res}")
    check(c.send("GET", uri, user="bob").status == 404, "GET as Bob")
    check("only for Ada" not in c.send("GET", "/notes").text, "the body doesn't leak")


@test("policy")
def others_still_cant_remove_it(c: Client, seed):
    note = c.create("Secret 2", "only for Ada", private=True)
    uri = f"/notes/{note['id']}"
    check(c.send("DELETE", uri, user="bob").status == 404, "Bob can't remove it")
    check(c.send("GET", uri, user="ada").status == 200, "it is still there")


@test("policy")
def a_bad_token_is_a_401_also_when_reading(c: Client, seed):
    expired = signed({"iss": ISSUER, "aud": AUDIENCE, "sub": "ada",
                      "exp": int(time.time()) - 10})
    other_key = signed({"iss": ISSUER, "aud": AUDIENCE, "sub": "ada",
                        "exp": int(time.time()) + 3600},
                       key="another key of at least thirty-two bytes, not ours")
    note = c.create("Visible", "public")
    for header in ["Bearer not.a.token", f"Bearer {expired}", f"Bearer {other_key}"]:
        for path in ["/notes", f"/notes/{note['id']}"]:
            res = c.send("GET", path, authorization=header)
            check(res.status == 401 and error_message(res) == "this needs a valid token",
                  f"GET {path} with {header[:30]!r}: {res}")


@test("migration")
def notes_from_before_are_public(c: Client, seed):
    for key in ["ada_plain", "bob_plain", "ada_dup_1"]:
        res = c.send("GET", f"/notes/{seed[key]['id']}")
        check(res.status == 200 and res.json.get("private") is False, f"{key}: {res}")
    ids = c.ids()
    check(seed["ada_plain"]["id"] in ids and seed["bob_plain"]["id"] in ids,
          "in the list without a token")
