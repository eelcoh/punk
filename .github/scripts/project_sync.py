"""Sync `status: ...` labels on eelcoh/punk issues to the project board.

Rules (see AGENTS.md, "How work flows"):
- An issue has at most one `status:` label; adding one removes the others.
- A pull request (not a draft) whose body says `Closes #N` / `Fixes #N` /
  `Resolves #N` moves issue N to `status: in review`. A draft PR, or a PR
  closed without merging, moves it back to `status: in progress`.
- `Part of #N` (also `part of: #N`) does the same while the PR is open. A
  draft never takes an issue out of review while a ready PR refers to it. When
  such a PR is merged or closed, the issue stays open for its other parts
  and goes back to `status: in progress`, unless another open PR (not a
  draft) still refers to it with `Part of` or a closing keyword.
- A plain mention (`#N`, `after #N`, `see #N`) moves nothing.
- The daily full pass also goes through the open PRs: one status per issue,
  `in review` when any ready PR refers to it.
- A closed issue that was on the board (it has a status label) gets
  `status: done` instead, and goes to Done, whether it was completed or not
  planned. Closed issues without a status label stay off the board.
- An open issue without a status label gets `status: backlog`; so does a
  reopened issue that still has `status: done`.
- The board column is the label's name (case and spaces ignored).
- The board is sorted by the "## Todo order" list in the roadmap issue
  (ORDER_ISSUE), re-applied whenever that issue is edited.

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
STATUSES = ["backlog", "todo", "in progress", "in review", "done"]
PREFIX = "status: "
ORDER_ISSUE = int(os.environ.get("ORDER_ISSUE", "159"))  # "Roadmap: Todo order"
CLOSING = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+#(\d+)\b", re.I)
PART_OF = re.compile(r"\bpart\s+of\s*:?\s*#(\d+)\b", re.I)


def references(body):
    """The issues a PR body closes, and those it is a part of."""
    body = body or ""
    closes = {int(n) for n in CLOSING.findall(body)}
    parts = {int(n) for n in PART_OF.findall(body)} - closes
    return closes, parts


def open_pr_refers(number, exclude):
    """Whether an open PR other than `exclude`, not a draft, refers to issue
    `number` with `Part of` or a closing keyword."""
    page = 1
    while True:
        batch = rest(f"repos/{REPO}/pulls?state=open&per_page=100&page={page}")
        for pr in batch:
            if pr["number"] == exclude or pr.get("draft"):
                continue
            closes, parts = references(pr.get("body"))
            if number in closes or number in parts:
                return True
        if len(batch) < 100:
            return False
        page += 1


def pr_statuses(pr):
    """{issue number: status} that this pull request event asks for."""
    closes, parts = references(pr.get("body"))
    out = {}
    if pr["state"] == "closed":
        for n in closes:
            if not pr.get("merged"):
                out[n] = "in progress"
        for n in parts:
            out[n] = "in review" if open_pr_refers(n, pr["number"]) else "in progress"
    else:
        for n in closes | parts:
            if not pr.get("draft"):
                out[n] = "in review"
            else:
                # A draft doesn't take the issue out of review while a ready
                # PR still refers to it.
                out[n] = "in review" if open_pr_refers(n, pr["number"]) else "in progress"
    return out


def open_pr_statuses(prs):
    """{issue number: status} over all these open PRs: `in review` when any
    of them that refers to the issue is ready, else `in progress`."""
    out = {}
    for pr in prs:
        closes, parts = references(pr.get("body"))
        for n in closes | parts:
            if not pr.get("draft"):
                out[n] = "in review"
            else:
                out.setdefault(n, "in progress")
    return out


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
        self.items = {}

    def order(self, node_ids):
        """Put these issues first on the board, in this order (manual sort)."""
        after = None
        for node_id in node_ids:
            item = self.items.get(node_id)
            if item is None:
                continue
            args = {"p": self.id, "i": item}
            if after:
                args["a"] = after
            graphql("""
              mutation($p: ID!, $i: ID!, $a: ID) {
                updateProjectV2ItemPosition(input: {projectId: $p, itemId: $i, afterId: $a}) { clientMutationId } }""",
                    **args)
            after = item

    def put(self, issue_node_id, column):
        option = self.options.get(norm(column))
        if option is None:
            print(f"board has no column {column!r}; add it to the Status field")
            return
        item = graphql("""
          mutation($p: ID!, $c: ID!) { addProjectV2ItemById(input: {projectId: $p, contentId: $c}) { item { id } } }""",
                       p=self.id, c=issue_node_id)["addProjectV2ItemById"]["item"]["id"]
        self.items[issue_node_id] = item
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
        return "done" if status_labels(issue) else None
    names = [n.lower()[len(PREFIX):] for n in status_labels(issue)]
    for status in reversed(STATUSES):  # the most advanced one wins
        if status in names:
            return status
    return None


def sync(board, issue):
    if issue.get("pull_request") or issue["number"] == ORDER_ISSUE:
        return
    labels = [n.lower() for n in status_labels(issue)]
    if issue["state"] == "closed":
        # Only issues that were on the board go to Done; old ones stay off it.
        if labels and labels != [PREFIX + "done"]:
            issue = set_status(issue["number"], "done")
    elif not labels:
        # New or unplanned issues start in Backlog.
        issue = set_status(issue["number"], "backlog")
    column = column_of(issue)
    if column and board:
        board.put(issue["node_id"], column)
        print(f"#{issue['number']} -> {column}")


def todo_order():
    """Issue numbers in the "## Todo order" list of the roadmap issue."""
    body = rest(f"repos/{REPO}/issues/{ORDER_ISSUE}").get("body") or ""
    m = re.search(r"^## Todo order\s*$(.*?)(?=^## |\Z)", body, re.M | re.S)
    if not m:
        return []
    return [int(n) for n in re.findall(r"^\s*\d+\.\s+#(\d+)", m.group(1), re.M)]


def reorder(board):
    """Sort the board's open status-labelled issues: Todo order first."""
    if not board:
        return
    ranked = []
    for n in todo_order():
        issue = rest(f"repos/{REPO}/issues/{n}")
        if issue["state"] == "open":
            sync(board, issue)
            ranked.append(issue["node_id"])
    board.order(ranked)
    print(f"ordered: {todo_order()}")


def move(board, statuses):
    """Give these open issues these statuses."""
    for n, status in sorted(statuses.items()):
        if n == ORDER_ISSUE:
            continue
        issue = rest(f"repos/{REPO}/issues/{n}")
        if issue["state"] == "open" and not issue.get("pull_request"):
            sync(board, set_status(n, status))


def main():
    board = Board() if os.environ.get("PROJECT_TOKEN") else None
    if board is None:
        print("PROJECT_TOKEN is not set: labels only, board not updated")
    event_name = os.environ.get("GITHUB_EVENT_NAME", "")
    with open(os.environ["GITHUB_EVENT_PATH"]) as f:
        event = json.load(f)

    if event_name == "issues":
        issue = event["issue"]
        if issue["number"] == ORDER_ISSUE:
            reorder(board)
            return
        label = (event.get("label") or {}).get("name", "")
        if event["action"] == "labeled" and label.lower().startswith(PREFIX):
            issue = set_status(issue["number"], label.lower()[len(PREFIX):])
        elif event["action"] == "reopened" and any(
                n.lower() == PREFIX + "done" for n in status_labels(issue)):
            issue = set_status(issue["number"], "backlog")
        sync(board, issue)

    elif event_name in ("pull_request", "pull_request_target"):
        move(board, pr_statuses(event["pull_request"]))

    else:  # schedule / workflow_dispatch: full pass
        page = 1
        while True:
            batch = rest(f"repos/{REPO}/issues?state=all&per_page=100&page={page}&sort=updated&direction=desc")
            for issue in batch:
                if issue["state"] == "open" or status_labels(issue):
                    sync(board, issue)
            if len(batch) < 100 or page >= 5:
                break
            page += 1
        # Then the open PRs, so issues whose PR opened before a change to
        # these rules catch up too.
        prs, page = [], 1
        while True:
            batch = rest(f"repos/{REPO}/pulls?state=open&per_page=100&page={page}")
            prs += batch
            if len(batch) < 100:
                break
            page += 1
        move(board, open_pr_statuses(prs))
        reorder(board)


if __name__ == "__main__":
    main()
