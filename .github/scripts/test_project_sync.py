"""Tests for project_sync.py: which issues a pull request moves, and where.

Run with `python3 -I -m unittest discover -s .github/scripts -p 'test_*.py'`.
The GitHub REST calls are stubbed; nothing goes over the network.
"""

import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import project_sync as ps  # noqa: E402


class References(unittest.TestCase):
    def test_part_of_forms(self):
        self.assertEqual(ps.references("Part of #12"), (set(), {12}))
        self.assertEqual(ps.references("part of: #12"), (set(), {12}))
        self.assertEqual(ps.references("PART OF  #12."), (set(), {12}))

    def test_closing_keywords(self):
        self.assertEqual(ps.references("Closes #12"), ({12}, set()))
        self.assertEqual(ps.references("fixes: #3, resolved #4"), ({3, 4}, set()))

    def test_plain_mentions_move_nothing(self):
        for body in ["#12", "after #12", "see #12", "follow-up of #12", "", None]:
            self.assertEqual(ps.references(body), (set(), set()), body)

    def test_several_issues_in_one_body(self):
        body = "Agent: Claude\n\nPart of #331. Closes #500.\nPart of #12, after #7 and see #159."
        self.assertEqual(ps.references(body), ({500}, {331, 12}))

    def test_closing_wins_over_part_of(self):
        self.assertEqual(ps.references("Part of #9\nCloses #9"), ({9}, set()))


class Github:
    """A stub for `rest`: issues, open pull requests, and the calls made."""

    def __init__(self, issues, open_prs=()):
        self.issues = issues
        self.open_prs = list(open_prs)
        self.statuses = {}
        self.listing = []

    def rest(self, path, method="GET", body=None):
        if path.startswith(f"repos/{ps.REPO}/pulls?state=open"):
            page = int(path.rsplit("page=", 1)[1])
            return self.open_prs[(page - 1) * 100:page * 100]
        if path.startswith(f"repos/{ps.REPO}/issues?state=all"):
            return self.listing
        if path.startswith(f"repos/{ps.REPO}/issues/"):
            return self.issues[int(path.rsplit("/", 1)[1])]
        raise AssertionError(f"unexpected call {method} {path}")

    def set_status(self, number, status):
        self.statuses[number] = status
        return self.issues[number]


def issue(number, state="open", labels=("status: in progress",)):
    return {"number": number, "state": state, "node_id": f"I_{number}",
            "labels": [{"name": n} for n in labels]}


def pr(number, body, state="open", draft=False, merged=False):
    return {"number": number, "body": body, "state": state, "draft": draft, "merged": merged}


class PullRequestEvents(unittest.TestCase):
    def setUp(self):
        self.saved = (ps.rest, ps.set_status, os.environ.get("GITHUB_EVENT_NAME"),
                      os.environ.get("GITHUB_EVENT_PATH"), os.environ.get("PROJECT_TOKEN"))
        os.environ.pop("PROJECT_TOKEN", None)

    def tearDown(self):
        ps.rest, ps.set_status = self.saved[0], self.saved[1]
        for key, value in zip(["GITHUB_EVENT_NAME", "GITHUB_EVENT_PATH", "PROJECT_TOKEN"], self.saved[2:]):
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def run_event(self, github, event_pr):
        ps.rest, ps.set_status = github.rest, github.set_status
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({"action": "edited", "pull_request": event_pr}, f)
        try:
            os.environ["GITHUB_EVENT_NAME"] = "pull_request"
            os.environ["GITHUB_EVENT_PATH"] = f.name
            ps.main()
        finally:
            os.unlink(f.name)
        return github.statuses

    def run_pass(self, github):
        ps.rest, ps.set_status = github.rest, github.set_status
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({}, f)
        try:
            os.environ["GITHUB_EVENT_NAME"] = "workflow_dispatch"
            os.environ["GITHUB_EVENT_PATH"] = f.name
            ps.main()
        finally:
            os.unlink(f.name)

    def test_open_part_of_pr_moves_to_in_review(self):
        github = Github({331: issue(331, labels=("status: todo",))})
        self.assertEqual(self.run_event(github, pr(492, "Part of #331")), {331: "in review"})

    def test_a_draft_does_not_undo_a_ready_pr(self):
        github = Github({331: issue(331, labels=("status: in review",))},
                        [pr(493, "Part of #331"), pr(494, "Part of #331", draft=True)])
        self.assertEqual(self.run_event(github, pr(494, "Part of #331", draft=True)),
                         {331: "in review"})

    def test_draft_part_of_pr_moves_to_in_progress(self):
        github = Github({331: issue(331, labels=("status: backlog",))})
        self.assertEqual(self.run_event(github, pr(492, "Part of #331", draft=True)),
                         {331: "in progress"})

    def test_merged_part_of_pr_goes_back_to_in_progress(self):
        github = Github({331: issue(331, labels=("status: in review",))})
        self.assertEqual(self.run_event(github, pr(492, "Part of #331", "closed", merged=True)),
                         {331: "in progress"})

    def test_closed_part_of_pr_stays_in_review_while_another_pr_refers(self):
        others = [pr(493, "Part of #331"), pr(494, "Closes #12")]
        github = Github({331: issue(331, labels=("status: in review",))}, others)
        self.assertEqual(self.run_event(github, pr(492, "Part of #331", "closed", merged=True)),
                         {331: "in review"})

    def test_a_closing_pr_also_keeps_it_in_review(self):
        github = Github({331: issue(331)}, [pr(493, "Closes #331")])
        self.assertEqual(self.run_event(github, pr(492, "Part of #331", "closed")),
                         {331: "in review"})

    def test_a_draft_or_a_mention_elsewhere_does_not_keep_it_in_review(self):
        others = [pr(493, "Part of #331", draft=True), pr(494, "after #331"), pr(492, "Part of #331")]
        github = Github({331: issue(331)}, others)
        self.assertEqual(self.run_event(github, pr(492, "Part of #331", "closed", merged=True)),
                         {331: "in progress"})

    def test_open_prs_are_read_page_by_page(self):
        others = [pr(1000 + i, "Part of #1") for i in range(100)] + [pr(2000, "Part of #331")]
        github = Github({331: issue(331)}, others)
        self.assertEqual(self.run_event(github, pr(492, "Part of #331", "closed", merged=True)),
                         {331: "in review"})

    def test_closing_keywords_keep_their_behaviour(self):
        github = Github({12: issue(12)})
        self.assertEqual(self.run_event(github, pr(5, "Closes #12")), {12: "in review"})
        github = Github({12: issue(12)})
        self.assertEqual(self.run_event(github, pr(5, "Closes #12", draft=True)), {12: "in progress"})
        github = Github({12: issue(12)})
        self.assertEqual(self.run_event(github, pr(5, "Closes #12", "closed")), {12: "in progress"})
        github = Github({12: issue(12)})
        self.assertEqual(self.run_event(github, pr(5, "Closes #12", "closed", merged=True)), {})

    def test_closed_issues_prs_and_the_roadmap_issue_are_left_alone(self):
        github = Github({
            12: issue(12, "closed", ("status: done",)),
            13: dict(issue(13), pull_request={"url": "pulls/13"}),
            ps.ORDER_ISSUE: issue(ps.ORDER_ISSUE, labels=()),
        })
        body = f"Part of #12, part of #13, part of #{ps.ORDER_ISSUE}"
        self.assertEqual(self.run_event(github, pr(5, body)), {})

    def test_a_full_pass_follows_the_open_prs(self):
        github = Github({331: issue(331, labels=("status: in progress",)), 12: issue(12)},
                        [pr(492, "Part of #331"), pr(493, "after #12", draft=True)])
        self.run_pass(github)
        self.assertEqual(github.statuses, {331: "in review"})

    def test_a_full_pass_takes_the_most_advanced_status_in_any_order(self):
        for order in ([0, 1], [1, 0]):
            prs = [pr(493, "Part of #331"), pr(494, "Part of #331", draft=True)]
            github = Github({331: issue(331), 12: issue(12, labels=("status: todo",))},
                            [prs[i] for i in order] + [pr(495, "Closes #12", draft=True)])
            self.run_pass(github)
            self.assertEqual(github.statuses, {331: "in review", 12: "in progress"}, order)

    def test_a_plain_mention_moves_nothing(self):
        github = Github({159: issue(159), 12: issue(12, labels=("status: backlog",))})
        self.assertEqual(self.run_event(github, pr(5, "after #12, see #159")), {})


if __name__ == "__main__":
    unittest.main()
