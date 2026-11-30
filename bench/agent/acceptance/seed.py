"""The notes made with the app before the change: the harness runs this against the baseline
app, then starts the changed app on the same database. The task suites check what became of
these notes (category `migration`)."""

from client import Client, check


def seed(client: Client) -> dict:
    notes = {}
    for key, user, title, body in [
        ("ada_plain", "ada", "Seed one", "from before"),
        ("bob_plain", "bob", "Seed two", "also from before"),
        ("ada_dup_1", "ada", "Dup", "the first"),
        ("ada_dup_2", "ada", "Dup", "the second, same title"),
        ("ada_padded", "ada", "  padded  ", "spaces around the title"),
        ("ada_long", "ada", "L" * 120, "a title of 120 characters"),
    ]:
        notes[key] = client.create(title, body, user=user)
    removed = client.create("Removed", "gone before the change", user="bob")
    check(client.send("DELETE", f"/notes/{removed['id']}", user="bob").status == 204,
          "removing a seed note")
    notes["bob_removed"] = removed
    return notes
