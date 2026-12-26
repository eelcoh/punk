"""The weekly record of punk's type checker in shadow (ADR 0021 amendment, #432).

Every CI run of `main` uploads the shadow run's summary (test/infer-shadow.py
with INFER_SHADOW_RECORD) as the artifact `infer-shadow`. Once a week this
script reads the summaries of the week's runs of `main` and appends one line
to an issue, so that "agreed with Roc on every run of `main` for four weeks"
can be read back.

    python3 .github/scripts/infer_shadow_record.py line RUNS.json RECORDS_DIR END_DATE
        prints the week's line: RUNS.json is the list of the week's runs
        ({"id", "conclusion", "head_sha"}), RECORDS_DIR holds <run id>.json
        for each run that uploaded a summary.
    python3 .github/scripts/infer_shadow_record.py body OLD_BODY_FILE LINE
        prints the issue body with LINE appended to its table.
    python3 .github/scripts/infer_shadow_record.py self-test
"""

import json
import os
import sys
import tempfile

HEADER = """## Type checker shadow record

One line per week: the CI runs of `main` in that week, and what punk's own
type checker (in shadow, `test/infer-shadow.py`) said on each. "Agreed" means
the run's shadow check passed: no type error in a program Roc accepts outside
`test/infer/known.txt`, every must-fail program caught, and every variant of
`test/conformance.py` (new import aliases, main module split) with a type
error exactly when its original has one. "Skipped" counts runs where the
`compiler` job did not run (skipped by the path filter or cancelled before
reaching the shadow check). "No summary" counts runs where `compiler` ran and
stopped before writing a summary. The next step out of the shadow (ADR 0021
amendment) needs four weeks in a row where every run agreed. Rows from earlier
table formats (before the `infer-shadow` artifact existed) are omitted.

| Week ending | Runs of `main` | Agreed | Disagreed | Skipped | No summary | Names typed | Known differences | Must-fail programs | Conformance variants agreeing |
|---|---|---|---|---|---|---|---|---|---|
"""

FOOTER_MARK = "\n— Agent: infer-shadow-record workflow"


def row_cells(row):
    return [c.strip() for c in row.strip().strip("|").split("|")]


HEADER_COLUMNS = len(row_cells(next(r for r in HEADER.splitlines() if r.startswith("| Week ending"))))


def is_skipped(run):
    """True when the compiler job did not run (path-filter skip or cancel)."""
    compiler = run.get("compiler_conclusion")
    if compiler in ("skipped", "cancelled"):
        return True
    return compiler is None and run.get("conclusion") == "cancelled"


def week_line(runs, records, end_date):
    """The table row for one week: `records` maps a run id to its summary."""
    agreed = disagreed = skipped = missing = 0
    shares = []
    known = set()
    must_fail = set()
    variants = set()
    for run in runs:
        summary = records.get(run["id"])
        if summary is None:
            if is_skipped(run):
                skipped += 1
            else:
                missing += 1
            continue
        if summary["failures"]:
            disagreed += 1
        else:
            agreed += 1
        if summary["names"]:
            shares.append(100 * summary["typed"] / summary["names"])
        known.add(len(summary["known"]))
        must_fail.add(summary["must_fail"])
        # Summaries from before #456 have no variants.
        if "variants" in summary:
            variants.add(f"{summary['variants_agreed']} of {summary['variants']}")

    def span(values, fmt):
        if not values:
            return "-"
        lo, hi = min(values), max(values)
        return fmt(lo) if lo == hi else f"{fmt(lo)} to {fmt(hi)}"

    return "| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
        end_date,
        len(runs),
        agreed,
        disagreed,
        skipped,
        missing,
        span(shares, lambda x: f"{x:.1f}%"),
        span(known, str),
        span(must_fail, str),
        ", ".join(sorted(variants)) or "-",
    )


def append_line(old_body, line):
    """The issue body with `line` as the table's last row."""
    if not old_body or "| Week ending |" not in old_body:
        rows = []
    else:
        table = old_body.split(FOOTER_MARK)[0]
        rows = [
            r
            for r in table.splitlines()
            if r.startswith("| ") and not r.startswith("| Week ending") and len(row_cells(r)) == HEADER_COLUMNS
        ]
    rows.append(line)
    return HEADER + "\n".join(rows) + "\n" + FOOTER_MARK + "\n"


def self_test():
    summary = {"commit": "a", "files": 91, "names": 100, "typed": 80, "known": ["x"], "must_fail": 12, "failures": []}
    bad = dict(summary, typed=81, failures=["f.punk:1:1: oops"])
    runs = [
        {"id": 1, "conclusion": "success", "compiler_conclusion": "success"},
        {"id": 2, "conclusion": "failure", "compiler_conclusion": "failure"},
        {"id": 3, "conclusion": "failure", "compiler_conclusion": "failure"},
        {"id": 4, "conclusion": "success", "compiler_conclusion": "skipped"},
        {"id": 5, "conclusion": "cancelled", "compiler_conclusion": "cancelled"},
        {"id": 6, "conclusion": "cancelled", "compiler_conclusion": None},
        {"id": 7, "conclusion": "success", "compiler_conclusion": "success"},
    ]
    line = week_line(runs, {1: summary, 2: bad}, "2026-12-28")
    assert line == "| 2026-12-28 | 7 | 1 | 1 | 3 | 2 | 80.0% to 81.0% | 1 | 12 | - |", line
    # Legacy run object without compiler_conclusion still counts as no summary.
    legacy_line = week_line([{"id": 1}, {"id": 2}, {"id": 3}], {1: summary, 2: bad}, "2026-12-28")
    assert legacy_line == "| 2026-12-28 | 3 | 1 | 1 | 0 | 1 | 80.0% to 81.0% | 1 | 12 | - |", legacy_line
    split = dict(summary, variants=51, variants_agreed=51)
    split_bad = dict(summary, variants=51, variants_agreed=50, failures=["split x"])
    line2 = week_line([{"id": 1}, {"id": 2}], {1: split, 2: split_bad}, "2027-01-11")
    assert line2 == "| 2027-01-11 | 2 | 1 | 1 | 0 | 0 | 80.0% | 1 | 12 | 50 of 51, 51 of 51 |", line2
    assert week_line([], {}, "2027-01-04") == "| 2027-01-04 | 0 | 0 | 0 | 0 | 0 | - | - | - | - |"
    first = append_line("", line)
    assert first.count("| 2026-12-28 |") == 1 and first.startswith(HEADER), first
    second = append_line(first, "| 2027-01-04 | 0 | 0 | 0 | 0 | 0 | - | - | - | - |")
    assert second.index("| 2026-12-28 |") < second.index("| 2027-01-04 |"), second
    assert second.count(FOOTER_MARK) == 1, second
    old_8col = (
        "## Type checker shadow record\n\n"
        "| Week ending | Runs of `main` | Agreed | Disagreed | No summary | Names typed | Known differences | Must-fail programs |\n"
        "|---|---|---|---|---|---|---|---|\n"
        "| 2026-12-25 | 108 | 0 | 0 | 108 | - | - | - |\n"
        + FOOTER_MARK
        + "\n"
    )
    migrated = append_line(old_8col, line)
    assert migrated.count("| Week ending |") == 1, migrated
    assert "| 2026-12-25 |" not in migrated, migrated
    data_rows = [
        r for r in migrated.split(FOOTER_MARK)[0].splitlines() if r.startswith("| ") and not r.startswith("| Week ending")
    ]
    assert len(data_rows) == 1 and all(len(row_cells(r)) == 10 for r in data_rows), migrated
    # Reading the records back from a directory, as the workflow does.
    with tempfile.TemporaryDirectory() as d:
        with open(os.path.join(d, "1.json"), "w") as f:
            json.dump(summary, f)
        assert read_records(d) == {1: summary}
    print("infer_shadow_record.py: self-test passed")


def read_records(directory):
    records = {}
    for name in os.listdir(directory):
        if name.endswith(".json"):
            with open(os.path.join(directory, name)) as f:
                records[int(name[: -len(".json")])] = json.load(f)
    return records


def main(args):
    if args[:1] == ["self-test"]:
        self_test()
    elif args[:1] == ["line"] and len(args) == 4:
        with open(args[1]) as f:
            runs = json.load(f)
        print(week_line(runs, read_records(args[2]), args[3]))
    elif args[:1] == ["body"] and len(args) == 3:
        with open(args[1]) as f:
            old = f.read()
        sys.stdout.write(append_line(old, args[2]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
