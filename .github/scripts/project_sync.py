"""Sync `status: ...` labels on eelcoh/punk issues to the project board.

Rules (see AGENTS.md, "How work flows"):
- An issue has at most one `status:` label; adding one removes the others.
- A pull request (not a draft) whose body says `Closes #N` / `Fixes #N` /
  `Resolves #N` moves issue N to `status: in review`. A draft PR, or a PR
  closed without merging, moves it back to `status: in progress`.
- A closed issue goes to Done on the board.
- The board column is the label's name (case and spaces ignored).

Reads the event from GITHUB_EVENT_PATH. Standard library only.
"""

import json
import os
import re
import sys
import urllib.error
import urllib.request

REPO = os.environ.get("GITHUB_REPOSITORY", "eelcoh/punk")
API = "https://api.github.com"
STATUSES = ["backlog", "todo", "in progress", "in review"]
PREFIX = "status: "
CLOSING = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+#(\d+)\b", re.I)


def call(url, token, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req) as resp:
            text = resp.read()
    except urllib.error.HTTPError as e:
        if e.code == 404 and method == "DELETE":
            return None
        sys.exit(f"{method} {url}: {e.code} {e.read().decode(errors='replace')}")
    return json.loads(text) if text else None


def rest(path, method="GET", body=None):
    return call(f"{API}/{path}", os.environ["GITHUB_TOKEN"], method, body)


def graphql(query, **variables):
    out = call(f"{API}/graphql", os.environ["PROJECT_TOKEN"], "POST",
               {"query": query, "variables": variables})
    if out.get("errors"):
        sys.exit(f"graphql: {out['errors']}")
    return out["data"]


def norm(name):
    return re.sub(r"\s+", "", name.lower())


class Board:
    def __init__(self):
        owner = os.environ.get("PROJECT_OWNER", "eelcoh")
        title = os.environ.get("PROJECT_TITLE", "punk roadmap")
        data = graphql("""
          query($owner: String!) { user(login: $owner) { projectsV2(first: 50) { nodes {
            id title
            field(name: "Status") { ... on ProjectV2SingleSelectField { id options { id name } } }
          } } } }""", owner=owner)
        found = [p for p in data["user"]["projectsV2"]["nodes"] if p["title"] == title]
        if not found:
            sys.exit(f"no project named {title!r} for {owner}")
        project = found[0]
        if not project.get("field"):
            sys.exit("the project has no single-select field named Status")
        self.id = project["id"]
        self.field = project["field"]["id"]
        self.options = {norm(o["name"]): o["id"] for o in project["field"]["options"]}

    def put(self, issue_node_id, column):
        option = self.options.get(norm(column))
        if option is None:
            print(f"board has no column {column!r}; add it to the Status field")
            return
        item = graphql("""
          mutation($p: ID!, $c: ID!) { addProjectV2ItemById(input: {projectId: $p, contentId: $c}) { item { id } } }""",
                       p=self.id, c=issue_node_id)["addProjectV2ItemById"]["item"]["id"]
        graphql("""
          mutation($p: ID!, $i: ID!, $f: ID!, $o: String!) {
            updateProjectV2ItemFieldValue(input: {projectId: $p, itemId: $i, fieldId: $f,
              value: {singleSelectOptionId: $o}}) { projectV2Item { id } } }""",
                p=self.id, i=item, f=self.field, o=option)


def status_labels(issue):
    return [l["name"] for l in issue["labels"] if l["name"].lower().startswith(PREFIX)]


def set_status(number, status):
    """Make `status` the only status label of issue `number`."""
    issue = rest(f"repos/{REPO}/issues/{number}")
    if issue.get("pull_request"):
        return issue
    for name in status_labels(issue):
        if name.lower() != PREFIX + status:
            rest(f"repos/{REPO}/issues/{number}/labels/{urllib.request.quote(name)}", "DELETE")
    if PREFIX + status not in [n.lower() for n in status_labels(issue)]:
        rest(f"repos/{REPO}/issues/{number}/labels", "POST", {"labels": [PREFIX + status]})
    return rest(f"repos/{REPO}/issues/{number}")


def column_of(issue):
    if issue["state"] == "closed":
        # Only issues that were on the board go to Done; old ones stay off it.
        if not status_labels(issue) or issue.get("state_reason") == "not_planned":
            return None
        return "done"
    names = [n.lower()[len(PREFIX):] for n in status_labels(issue)]
    for status in reversed(STATUSES):  # the most advanced one wins
        if status in names:
            return status
    return None


def sync(board, issue):
    if issue.get("pull_request"):
        return
    column = column_of(issue)
    if column and board:
        board.put(issue["node_id"], column)
        print(f"#{issue['number']} -> {column}")


def main():
    board = Board() if os.environ.get("PROJECT_TOKEN") else None
    if board is None:
        print("PROJECT_TOKEN is not set: labels only, board not updated")
    event_name = os.environ.get("GITHUB_EVENT_NAME", "")
    with open(os.environ["GITHUB_EVENT_PATH"]) as f:
        event = json.load(f)

    if event_name == "issues":
        issue = event["issue"]
        label = (event.get("label") or {}).get("name", "")
        if event["action"] == "labeled" and label.lower().startswith(PREFIX):
            issue = set_status(issue["number"], label.lower()[len(PREFIX):])
        sync(board, issue)

    elif event_name == "pull_request_target":
        pr = event["pull_request"]
        numbers = sorted({int(n) for n in CLOSING.findall(pr.get("body") or "")})
        if pr["state"] == "closed":
            status = None if pr.get("merged") else "in progress"
        else:
            status = "in progress" if pr.get("draft") else "in review"
        for n in numbers:
            if status:
                issue = rest(f"repos/{REPO}/issues/{n}")
                if issue["state"] == "open" and not issue.get("pull_request"):
                    sync(board, set_status(n, status))

    else:  # schedule / workflow_dispatch: full pass
        page = 1
        while True:
            batch = rest(f"repos/{REPO}/issues?state=all&per_page=100&page={page}&sort=updated&direction=desc")
            for issue in batch:
                sync(board, issue)
            if len(batch) < 100 or page >= 5:
                break
            page += 1


if __name__ == "__main__":
    main()
