---
name: pr
description: Runs tests, build, code review and creates pull requests with issue tracking.
user-invocable: true
---

# Create Pull Request

รัน tests, build, code review และสร้าง PR พร้อม update issue ทุกขั้นตอน

## Usage

```
/pr                # ticket resolved from the branch name
/pr RUAYS-1234     # or pass the ticket explicitly (Jira key or #123)
```

## Flow

```
make test → make build → Code Review → Create PR
    ↓           ↓            ↓
  (fail)     (fail)       (fail)
    ↓           ↓            ↓
   Fix        Fix       Agent Fix
    ↓           ↓            ↓
  Retry      Retry       Re-review
```

## Instructions

### Language Setting

> **Language:** follow the project's CLAUDE.md (fallback `DEVKM_LANG`, then `en`) — see `references/bash-helpers.md` → Language Detection. If Thai, translate output per `references/language-guide.md`.

### Issue Comment Pattern

ทุก step จะ comment ไปที่ issue ตาม pattern นี้ (ดู templates เต็มที่ [issue-comments.md](issue-comments.md)):

```bash
export TZ='Asia/Bangkok'
ISSUE="<confirmed ticket from Step 0, e.g. 123>"   # literal — do not re-resolve
gh issue comment $ISSUE --body "[template from issue-comments.md]"
```

### Step 0: Read Current Focus

```bash
export TZ='Asia/Bangkok'
echo "=== Current Focus ==="
if ISSUE=$(~/.claude/skills/dev-km/scripts/current-ticket.sh "$ARGUMENTS"); then
  echo "ticket: $ISSUE | branch: $(git branch --show-current)"
  case "$ISSUE" in
    \#*) gh issue view "${ISSUE#\#}" --json title,state ;;
    *)   ~/.claude/skills/dev-km/scripts/jira-client.sh get "$ISSUE" ;;   # summary/status
  esac
else
  echo "STOP: ask the user which ticket (exit 1 = none found, 2 = argument ambiguous)"
fi
git status -sb
```

- **exit ≠ 0 → หยุดแล้วถาม user** ว่า ticket อะไร — (หรือให้รัน `/pr RUAYS-1234`) — ห้ามเดา, ห้ามใช้ค่าจาก `docs/current.md`, ห้ามทำต่อด้วย ticket ว่าง
- TASK = title/summary จาก tracker (output ด้านบน)
- **Bash variables ไม่ persist ข้าม tool call** — หลัง Step 0 ให้เขียน ticket ที่ยืนยันแล้วแบบ literal (เช่น `RUAYS-1741` หรือ `123` สำหรับ GitHub) ลงในทุก snippet ถัดไป — ห้าม resolve ซ้ำ และห้ามพึ่ง `$ISSUE` จาก step ก่อน

เก็บค่า ISSUE และ TASK ไว้ใช้ตลอด flow

### Step 1: Run Tests

1. Comment issue: "Running Tests"
2. รัน `make test`
3. **ถ้า fail:** Comment "Tests Failed" พร้อม error → แจ้ง user หยุด → รัน `/pr` อีกครั้ง
4. **ถ้า pass:** Comment "Tests Passed" → ไป Step 2

```bash
echo "=== Running Tests ==="
make test 2>&1
TEST_EXIT_CODE=$?
echo "Exit code: $TEST_EXIT_CODE"
```

### Step 2: Run Build

1. รัน `make build`
2. **ถ้า fail:** Comment "Build Failed" พร้อม error → แจ้ง user หยุด → รัน `/pr` อีกครั้ง
3. **ถ้า pass:** Comment "Build Passed" → ไป Step 3

```bash
echo "=== Building ==="
make build 2>&1
BUILD_EXIT_CODE=$?
echo "Exit code: $BUILD_EXIT_CODE"
```

### Step 3: Code Review (Subagent)

1. Comment issue: "Code Review Started"
2. ใช้ Agent tool กับ subagent_type="general-purpose" เพื่อ review:

```
Prompt:
"Review the code changes in this branch compared to main.

Check for:
1. **Code Quality**: Best practices, clean code, naming conventions
2. **Bugs**: Potential bugs, logic errors, edge cases
3. **Security**: SQL injection, XSS, command injection, secrets exposure
4. **Performance**: N+1 queries, memory leaks, inefficient algorithms
5. **Tests**: Test coverage, missing tests, test quality

For each finding, provide:
- Severity: CRITICAL / WARNING / INFO
- File and line number
- Description of the issue
- Suggested fix

Output format:
## Review Summary

### Critical Issues (must fix)
- [ ] Issue description

### Warnings (should fix)
- [ ] Issue description

### Info (nice to have)
- [ ] Issue description

### Overall Assessment
Pass / Fail with reason"
```

3. **ถ้ามี CRITICAL:** Comment "Code Review Failed" → Agent auto-fix → re-review (loop)
4. **ถ้า pass:** Comment "Code Review Passed" → ไป Step 4

**Agent auto-fix prompt:**

```
"Fix the following critical issues from code review:

[list of critical issues]

For each issue:
1. Locate the file and line
2. Apply the suggested fix
3. Verify the fix is correct
4. Report what was changed"
```

### Step 4: Push Code

```bash
git push -u origin $(git branch --show-current)
```

### Step 5: Create Pull Request

```bash
export TZ='Asia/Bangkok'
ISSUE="<confirmed ticket from Step 0, e.g. 123>"   # literal — do not re-resolve
TASK="<title from tracker — Step 0>"

# Determine PR type from task or branch
TYPE="feat"
if echo "$TASK" | grep -qi "fix\|bug"; then
  TYPE="fix"
elif echo "$TASK" | grep -qi "refactor"; then
  TYPE="refactor"
elif echo "$TASK" | grep -qi "doc"; then
  TYPE="docs"
fi

# Detect base branch (prefer develop, fallback to default)
if git branch -r | grep -q "origin/develop"; then
  BASE_BRANCH="develop"
else
  BASE_BRANCH=$(git remote show origin | grep 'HEAD branch' | cut -d: -f2 | xargs)
fi

# PR body: if the repo has a PR template, the body MUST follow it (see below).
# Write the body to a file and pass --body-file (never --body with user text).
BODY_FILE=$(mktemp)
# ... write $BODY_FILE ...

gh pr create \
  --base "$BASE_BRANCH" \
  --title "$TYPE: $TASK" \
  --body-file "$BODY_FILE"
rm -f "$BODY_FILE"
```

#### PR body: follow the repo's template

Some repos enforce the description with a required check (`pr-description / check`, from the
`ruaysud/.github` reusable workflow): missing or empty sections make the PR red. `--body`/`--body-file`
skip GitHub's template, so the skill must fill it itself.

1. Look for a template, first match wins:
   `.github/pull_request_template.md`, `.github/PULL_REQUEST_TEMPLATE.md`, `pull_request_template.md`, `docs/pull_request_template.md`
2. **Template found:** keep every `## ` heading exactly as written (same text, same order) and write real content
   under each one, from the diff, the ticket and the test/review results of Steps 1–3. Drop the `<!-- -->` hints.
   Tick checklist items only when they are true. For kol templates that means:
   - `## Ticket`: the ticket from Step 0 (e.g. `RUAYS-1234`); if there is none, `NO-TICKET: <reason>`
   - `## สรุป`: what changed and why (reason for any new or upgraded dependency)
   - `## ผลกระทบ / ความเสี่ยง`: affected pages/services/APIs, breaking changes, deploy order, money/auth/schema/contract
   - `## วิธีทดสอบ`: tests run (with results) and steps QA can repeat on dev
   - `## Rollback`: concrete steps (revert + redeploy, flag off, migration down)
   Every required section needs at least ~10 characters of real text; "-", "N/A" or a bare "ไม่มี" fails the check.
3. **No template:** use this default:

```markdown
## Summary

<what and why>

## Changes Made

<files / areas changed>

## Testing

| Test | Status |
|------|--------|
| Unit Tests | Passed |
| Build | Passed |
| Code Review | Passed |

## Related Issues

<ticket reference>
```

4. After creating, check the PR's checks: if `pr-description / check` failed, fix with
   `gh pr edit <n> --body-file <file>` (the check re-runs on edit, no push needed).

Comment issue: "Pull Request Created" พร้อม PR URL (see [issue-comments.md](issue-comments.md))

### Step 6: Enable Auto-Merge (feature → develop เท่านั้น)

ตั้ง auto-merge ให้ PR ที่เพิ่งสร้าง **เฉพาะเมื่อ base = `develop`** — PR จะ merge เองเมื่อผ่าน review/check ตาม branch protection

กติกา (ห้ามข้าม):
- **base = `main` → ข้าม** (release PR develop→main ห้าม squash เพราะทำ release-please พัง และบาง repo เช่น kol-game merge main = deploy prod)
- **repo ปิด "Allow auto-merge" → ข้ามและแจ้ง user** — ห้ามไปเปิด repo setting เอง
- ถ้า `gh pr merge --auto` error → แจ้ง user พร้อม error ห้าม merge ตรงๆ แทน

```bash
PR_URL=$(gh pr view --json url -q .url)
REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner)

if [ "$BASE_BRANCH" != "develop" ]; then
  echo "ℹ️ base=$BASE_BRANCH — ไม่ตั้ง auto-merge (ตั้งเฉพาะ PR เข้า develop)"
elif [ "$(gh api repos/$REPO -q .allow_auto_merge)" != "true" ]; then
  echo "⚠️ $REPO ปิด Allow auto-merge — ไม่ได้ตั้ง auto-merge (ต้องให้ admin เปิดใน Settings ถ้าต้องการ)"
else
  gh pr merge "$PR_URL" --auto --squash && echo "✅ ตั้ง auto-merge (squash) แล้ว: $PR_URL"
fi
```

> ⚠️ auto-merge รอแค่เงื่อนไขของ branch protection — ถ้า `develop` ของ repo นั้นไม่ได้บังคับ review/status check PR จะ merge ทันที ให้แจ้ง user ในสรุปว่าตั้ง auto-merge แล้ว

For post-PR-creation steps (auto-polling, confirmation, flow diagram), see [pr-post-create.md](pr-post-create.md).

## Related Commands

| Command | Purpose |
|---------|---------|
| `/focus` | ตั้ง focus และสร้าง issue |
| `/td` | สร้าง retrospective |
| `/pr` | รัน tests, build, review และสร้าง PR (คุณอยู่ที่นี่) |
| `/pr-review` | ตอบ PR feedback |
| `/commit` | Atomic commits |
