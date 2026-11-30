"""Hidden acceptance tests of task t3-titles."""

from client import Client, check, is_error, test


def titles(c: Client) -> list:
    return [n["title"] for n in c.send("GET", "/notes").json]


@test("functional")
def a_title_is_trimmed(c: Client, seed):
    note = c.create("  \t Trimmed \n ", "spaces around")
    check(note.get("title") == "Trimmed", f"POST: {note}")
    check(c.send("GET", f"/notes/{note['id']}").json.get("title") == "Trimmed", "stored trimmed")


@test("functional")
def a_title_has_1_to_100_characters(c: Client, seed):
    for title in ["", "   ", "\t\n", "x" * 101, " " + "y" * 101 + " "]:
        res = c.send("POST", "/notes", {"title": title, "body": "x"}, user="ada")
        check(is_error(res, 400), f"title {title!r}: {res}")
    exactly = c.create("z" * 100, "the longest title")
    check(exactly["title"] == "z" * 100, "100 characters are fine")
    one = c.create("q", "the shortest title")
    check(one["title"] == "q", "1 character is fine")
    padded = c.create("  " + "w" * 100 + "  ", "100 characters after trimming")
    check(padded["title"] == "w" * 100, "100 characters after trimming are fine")
    stored = titles(c)
    check("x" * 101 not in stored and "" not in stored, "nothing too long or empty was stored")


@test("functional")
def a_user_has_each_title_once(c: Client, seed):
    c.create("Groceries", "first")
    for title in ["Groceries", "  Groceries ", "\tGroceries"]:
        res = c.send("POST", "/notes", {"title": title, "body": "again"}, user="ada")
        check(is_error(res, 409), f"{title!r}: {res}")
    check(titles(c).count("Groceries") == 1, "the second one wasn't stored")
    other_case = c.create("groceries", "lower case is another title")
    check(other_case["title"] == "groceries", "case counts")


@test("functional")
def different_users_may_share_a_title(c: Client, seed):
    c.create("Weekend", "Ada's", user="ada")
    bob = c.create("Weekend", "Bob's", user="bob")
    check(bob["title"] == "Weekend" and bob["owner"] == "bob", f"{bob}")


@test("functional")
def a_deleted_title_can_be_used_again(c: Client, seed):
    note = c.create("Once", "first")
    check(c.send("DELETE", f"/notes/{note['id']}", user="ada").status == 204, "delete")
    again = c.create("Once", "again")
    check(again["title"] == "Once", f"{again}")


@test("functional")
def the_rules_dont_need_a_token_check_first(c: Client, seed):
    # A request without a valid token is still a 401, whatever its title.
    res = c.send("POST", "/notes", {"title": "", "body": "x"})
    check(res.status == 401, f"no token, empty title: {res}")


@test("migration")
def notes_from_before_keep_their_titles(c: Client, seed):
    for key, title in [("ada_dup_1", "Dup"), ("ada_dup_2", "Dup"),
                       ("ada_padded", "  padded  "), ("ada_long", "L" * 120)]:
        res = c.send("GET", f"/notes/{seed[key]['id']}")
        check(res.status == 200 and res.json.get("title") == title, f"{key}: {res}")


@test("migration")
def old_titles_count_for_the_new_rule(c: Client, seed):
    res = c.send("POST", "/notes", {"title": "Seed one", "body": "again"}, user="ada")
    check(is_error(res, 409), f"Ada already has 'Seed one': {res}")
    res = c.send("POST", "/notes", {"title": "Seed one", "body": "Bob's"}, user="bob")
    check(res.status == 201, f"Bob doesn't: {res}")
