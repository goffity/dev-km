# Changelog

All notable changes to **dev-km** are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- **Every new Jira ticket must have labels, story points and a priority** — all `jira-client.sh` create commands
  (`create`, `create-bug`, `create-story`, `create-epic`, `create-subtask`, `create-subtask-templated`,
  `create-subtasks`) now refuse to run without `--labels`, `--points` and `--priority`. Epics need labels only — the RUAYS
  Epic create screen has no priority or story point field. `--priority` takes `Highest|High|Medium|Low|Lowest` and is new on every create command; `create-story` and
  `create-subtask-templated` also gained `--points`. `create-subtasks` reads `labels`, `points` and
  `priority` from each JSON item and checks every item before creating any. `--points` accepts only 1, 2, 3, 5, 8. Story and Epic labels are now set in the create request instead of a second call.
  The `jira` and `focus` skills tell Claude to estimate the three values itself and report them with a short reason.

### Added
- **`jira-client.sh create-bug` commits and pushes the kb note it writes** — only that file (`git commit -- <note>`),
  so notes no longer pile up untracked in `kb/00-inbox`. `KB_NOTE_COMMIT=0` skips the commit, `KB_NOTE_PUSH=0` skips
  the push; a failed commit or push only warns.
- **`scripts/jira-client.sh` synced with the kol-architecture copy** (#31) — the two copies had diverged since Feb 2026.
  - New commands: `create-bug` (Bug template + `kb/00-inbox` note; `--no-kb` when the project has no kb) and
    `set-description`.
  - Search uses `/rest/api/3/search/jql` — the old `/search?jql` endpoint was removed by Atlassian (`list`, `search`,
    `my-issues` were broken).
  - `link` direction fixed; the markdown → ADF converter handles tables, nested marks, wiki `h2.` / `{code}`.
  - Help heredoc is quoted so backticks in it are no longer executed.
  - Kept from dev-km: `--due YYYY-MM-DD` on `create` and date validation (`validate_due_date`) for `create-subtask`,
    `create-story`, `create-epic`, `create-subtask-templated`, plus parent-key validation in `create-subtask-templated`.
- **`/multi-pane` ticket worktrees** — `mp-new.sh --ticket KEY-123 [--base <ref>] [--slug <words>]` starts a worker in
  that ticket's own worktree + branch via the new `mp-worktree.sh` (reuses an existing one, else creates
  `<repo>-wt-<number>` on `feat/KEY-123-<slug>` from `origin/develop`). Without `--ticket`, `mp-new.sh` warns when a
  worker opens in a shared checkout, which hands it whatever branch that checkout is on. SKILL.md: branch setup is the
  main session's job; every brief names the worktree + branch and the worker's first action is to verify it.
- **`scripts/current-ticket.sh`** — resolves the session's ticket (`RUAYS-1234` / `#123`) from an explicit argument,
  then the current branch name. Exit codes: `0` found · `1` nothing to go on · `2` argument given but ambiguous/unparseable
  (no branch fallback). Skills stop and ask the user on any non-zero exit (never guess).
  - **`DEVKM_TICKET_PREFIX`** (default `RUAYS`, case-insensitive ERE alternation, e.g. `RUAYS|OPS`) — only these Jira
    project keys are recognised, so `UTF-8`, `SHA-256`, dates etc. are never mistaken for tickets. Status words
    (`done`, `pending`, …) in the argument are ignored.
  - GitHub issue numbers resolve only from a bare `#n` / `n` argument or a `<type>/<n>-slug` branch.
  - `--hint` (used by `/commit`): the argument is free text — if it contains nothing ticket-like, resolve from the
    branch instead of exiting 2. Snippets always pass `"$ARGUMENTS"` quoted (`#` / `'` in user text).

### Changed
- **Retired `docs/current.md` as the source of truth** — it was one shared file that parallel sessions overwrote,
  so `/pr` and `/td` could comment on the wrong ticket. No skill under `skills/` or command
  in `assets/commands/` reads or writes it any more.
  - Ticket = argument → branch name (`current-ticket.sh`) → ask; `/pr`, `/td`, `/recap` accept the ticket as an argument (e.g. `/pr RUAYS-1234`).
  - TASK/STATE come from the tracker (`jira-client.sh get` / `gh issue view`); BRANCH from `git branch --show-current`.
  - Language is a project setting: project CLAUDE.md → `DEVKM_LANG` → `en` (see `references/bash-helpers.md` → Language Detection). **Behavior change:** `/focus` no longer asks for a language; projects whose CLAUDE.md has no language line fall back to `en` unless `DEVKM_LANG` is set.
  - `/recap` reworked: resolve ticket (or list candidate branches / kb `00-inbox` notes and ask) → tracker status → branch check → kb working note. The "move task to WIP.md + reset current.md" flow is removed.
  - Skills resolve the ticket once (Step 0) and write it literally into later snippets (Bash state does not persist between tool calls); kb paths built from a ticket are guarded (`RUAYS-[0-9]*` only) and use bounded globs (`*"$KEY"[!0-9]*.md`).
  - `/focus`, `/td`, `/jira` no longer write `docs/current.md`; `scripts/init.sh` no longer creates it. `docs/logs/activity.log` is unchanged.
- **`/pr-review` Triage Gate (Step 5.5)** — every review comment (human or AI) now gets a verdict
  (`ACCEPT` / `REJECT` / `DEFER` / `NEEDS-HUMAN`) backed by evidence (test/build output, `file:line`, KB/ADR path,
  DB constraint) before any code change. Risk zones (money flow, idempotency, concurrency, data layer, contracts,
  auth) require a test that fails on the current code before accepting. Replaces the keyword-grep-only KB check.
  - New **6.7 NEEDS-HUMAN** path: reply with what was checked / what is missing, leave the thread open.
  - **6.1** commits one fix per comment, stages only the files touched (no `git add .`), and adds a
    `Review-Source: <reviewer>#<comment_id>` trailer so review-driven changes can be traced if they cause a bug.
  - **6.6** expects unresolved threads == NEEDS-HUMAN count; Final Summary reports verdict + evidence per comment.
  - **Headless mode** (`claude --print`, pr-poll daemon): uncertain or risk-zone comments without a red test become NEEDS-HUMAN instead of being applied.
- **`copilot-reviews.md`** — dropped "fix all comments, then resolve all threads"; AI comments go through the triage
  gate. Removed `resolve_all_copilot_threads` (it would also close NEEDS-HUMAN threads) in favour of `resolve_handled_threads`.
- **pr-poll auto-respond prompt** marks the run `[HEADLESS]` and points at the headless triage rules.

## [0.25.0] - 2026-06-19

### Added
- **`/pr-audit` skill** (#19) — reviewer-side deep audit of an open PR by number/URL.
  - Resolves PR (supports `--repo owner/name` and cross-repo forks).
  - Clones the PR branch into an isolated **git worktree** (never touches the main working tree) and always runs **build + test** via the `build-validator` subagent.
  - Deep review via the `code-reviewer` subagent, plus **cross-layer wiring** checks (CI workflow → Dockerfile `ARG`/`ENV` → app runtime, migration → repository, proto → impl).
  - **KB-first policy**: searches `kb/` before flagging known patterns; stops to ask + records a new KB entry when none exists.
  - Compares against existing **Copilot / reviewer** comments, dedupes, and replies to disagreements with evidence.
  - Two modes — `--mode=review` (report in chat) and `--mode=comment` (post **inline conversation** bound to `commit_id`+`path`+`line` **and** a **summary review**).
  - `--lang=th|en` (default `th`) for posted comments.
  - Always cleans up the worktree and restores the original branch, even on failure.
  - Companion reference `skills/pr-audit/known-patterns.md` (e.g. Go **dup-import** is not a compile error — build first; cross-layer wiring checklist).
- **`/pr-review` Thai reply templates** (#17) — translations for the 6.1–6.5 reply bodies (`Fixed in …`, `Thanks for the suggestion!`, `Thank you!`, `Created #N to track …`) added to `references/language-guide.md`, with a pointer from the skill.

### Changed
- **Usage docs synced with all skills.** `SKILL.md` and `README.md` skill tables now list `/pr-audit` and distinguish `/pr-review` (own PR) from `/pr-audit` (others' PRs).
- **Directory-structure docs migrated** in `SKILL.md` and `README.md` from the legacy `docs/{learnings,knowledge-base,retrospective,…}` layout to the `kb/` Obsidian vault layout (`kb/02-patterns`, `kb/03-bugs`, `kb/04-decisions`, `kb/05-ai-reviewed/{learnings,retrospective,summaries}`). `docs/` now documents only repo-local artifacts (`auto-captured`, `shared-knowledge`, `logs`, `current.md`).
- `ROADMAP.md` records #17/#18/#19 under a completed **v1.3 – i18n, KB Vault & PR Audit** milestone.

### Verified
- **`/pr` language support** (#18) — confirmed already satisfied by the i18n infrastructure: `/pr` reads `LANGUAGE` from `docs/current.md` and `references/language-guide.md` covers all issue comments and the PR body template. No code change required.

## [0.24.4] - 2026-06-19

### Changed
- **Knowledge paths migrated `docs/` → `kb/` (Obsidian vault).** All skills and reference templates now read/write the vault layout:
  - `docs/knowledge-base/` → `kb/02-patterns/<domain>/`
  - `docs/learnings/` → `kb/05-ai-reviewed/learnings/`
  - `docs/retrospective/` → `kb/05-ai-reviewed/retrospective/`
  - `docs/summaries/` → `kb/05-ai-reviewed/summaries/`
- `/improve` and `references/improve-workflow.md` gained scan priorities for `kb/03-bugs/` (postmortem action items) and `kb/04-decisions/` (ADR action items).
- `/distill` pattern template gained YAML frontmatter (`tags`, `type`, `domain`, `services`, `date`, `status`) and `[[wiki-link]]` cross-references for the Obsidian graph.
- `/focus` gained a pre-feature checklist (grep anti-pattern registry, verify data flow in real code, read repo `CLAUDE.md`) and a `PLAN:` field in `docs/current.md`.

## [0.24.x] - 2026-06-19

### Added
- **i18n infrastructure** — `LANGUAGE` config in `docs/current.md`, `references/language-guide.md` translation reference, and Thai language support across docs/GitHub-artifact skills.
- Shared `references/bash-helpers.md` for common snippets (TZ, language detection, focus context).

### Fixed
- `/pr-review` thread resolution inlined into Steps 6.1–6.5 (reply + resolve as one atomic action) with a completion gate verifying zero unresolved threads (#15, #16).

### Changed
- Extracted large skill content into bundled resource files; replaced inline language preambles with compact references.

---

[Unreleased]: https://github.com/goffity/dev-km/compare/v0.25.0...HEAD
[0.25.0]: https://github.com/goffity/dev-km/compare/v0.24.4...v0.25.0
[0.24.4]: https://github.com/goffity/dev-km/releases/tag/v0.24.4
