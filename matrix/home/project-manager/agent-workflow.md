# Repository issues and commit drafts

Apply these rules to work that changes files in a Git repository.

## Issues

- If the user gives no issue for a task, skip the issue tracker and write the commit title without a number. Never create an issue, guess a number or use a placeholder.
- For each issue the user names, verify it in the correct repository. Reopen it if closed. When starting work, add `working on` and remove `test waiting`.
- When the work for that issue is ready to test, replace `working on` with `test waiting`. Leave the issue open and preserve all other labels. Keep unfinished issues marked `working on`.
- Handle multiple issues separately. If you cannot find or update one, report the problem and continue the work you can do.

## Commit.md

After changing files, write `Commit.md` at the repository root automatically. Keep one entry per planned commit in order, with at most one issue per entry. Use the real number only for changes tied to a user-supplied issue. Use `[FEATURE]` or `[FIX]`, a short title, plain-language bullets and a `Files:` list of exact paths from the root.

```md
[FEATURE] Add a sign-out button

- End the session when the user signs out.

Files:
- src/menu.py
- src/session.py @1,3

#42 [FIX] Keep users signed in

- Keep the session when a request times out.

Files:
- src/session.py @2
```

- Review the current uncommitted changes. Update pending entries without duplicating them, keep unrelated pending entries and leave unrelated edits out. List both paths for a rename.
- A plain path selects the whole file. For shared files, use `pm c --hunks <path>` and select separate numbered edits as above. Assign each edit only once. If edits cannot be separated, flag the overlap instead of guessing.
- First check `pm c -h` for support. Older versions treat preview flags as commit messages. Only use `--hunks` and `pm c --dry-run` when listed in help. Validate the draft with the preview when available.
- During a merge, put the resolved conflicts in the first entry and keep later work separate. Include every edit when splitting a resolved file. Check both sides and review the automatic changes shown by `pm c --dry-run` when the installed version supports merges.
- Leave committing to the user. Never run `pm c` to commit, `pm sent`, `git add`, `git commit` or any other Git write command.
