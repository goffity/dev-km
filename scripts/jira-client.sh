#!/bin/bash
# Jira API Client for Claude KM Skill
# Supports Atlassian Cloud (*.atlassian.net)

set -e

# =============================================================================
# Dependency Checks
# =============================================================================

check_dependencies() {
    local missing=()
    command -v jq >/dev/null 2>&1 || missing+=("jq")
    command -v curl >/dev/null 2>&1 || missing+=("curl")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Error: Missing required dependencies: ${missing[*]}" >&2
        echo "Please install them and try again." >&2
        return 1
    fi
}

# Run dependency check early (except for help)
if [[ "${1:-}" != "help" ]] && [[ "${1:-}" != "--help" ]] && [[ "${1:-}" != "-h" ]] && [[ -n "${1:-}" ]]; then
    check_dependencies || exit 1
fi

# =============================================================================
# Input Validation
# =============================================================================

# Validate issue key format (PROJECT-123)
validate_issue_key() {
    local key="$1"
    if [[ ! "$key" =~ ^[A-Z][A-Z0-9]+-[0-9]+$ ]]; then
        echo "Error: Invalid issue key format: $key" >&2
        echo "Expected format: PROJECT-123 (e.g., PROJ-42)" >&2
        return 1
    fi
}

# Validate due date format (YYYY-MM-DD)
validate_due_date() {
    local date="$1"
    if [[ -n "$date" ]] && [[ ! "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        echo "Error: Invalid date format. Expected YYYY-MM-DD" >&2
        return 1
    fi
}

# ตั๋วใหม่ทุกใบต้องมี label, story point และ priority — ผู้สร้าง (คนหรือ Claude) ต้องประเมินเองก่อนสร้าง
# Epic บังคับแค่ label: หน้าสร้าง Epic ของ RUAYS ไม่มีช่อง priority / story point (ส่งไปจะได้ 400)
# usage: validate_ticket_meta <labels> <points> <priority> <issue_type>
validate_ticket_meta() {
    local labels="$1" points="$2" priority="$3" issue_type="$4"
    local type_lc
    type_lc=$(printf '%s' "$issue_type" | tr '[:upper:]' '[:lower:]')
    local missing=()
    [[ -z "${labels//[[:space:],]/}" ]] && missing+=("--labels")
    [[ -z "$points" && "$type_lc" != "epic" ]] && missing+=("--points")
    [[ -z "$priority" && "$type_lc" != "epic" ]] && missing+=("--priority")
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Error: ตั๋วใหม่ต้องระบุ ${missing[*]}" >&2
        echo "  --labels    ชื่อ repo/service + หมวดงาน ตัวเล็กทั้งหมด เช่น kol-wallet,deposit" >&2
        echo "  --points    story point ที่ประเมินแล้ว: 1, 2, 3, 5, 8" >&2
        echo "  --priority  Highest | High | Medium | Low | Lowest" >&2
        return 1
    fi
    if [[ -n "$points" ]]; then
        case "$points" in
            1|2|3|5|8) ;;
            *)
                echo "Error: --points must be one of 1, 2, 3, 5, 8 (got: $points)" >&2
                return 1 ;;
        esac
    fi
    case "$priority" in
        ""|Highest|High|Medium|Low|Lowest) ;;
        *)
            echo "Error: --priority must be one of Highest, High, Medium, Low, Lowest (got: $priority)" >&2
            return 1 ;;
    esac
}

# Validate transition ID (numeric)
validate_transition_id() {
    local id="$1"
    if [[ ! "$id" =~ ^[0-9]+$ ]]; then
        echo "Error: Invalid transition ID: $id" >&2
        echo "Transition ID must be numeric" >&2
        return 1
    fi
}

# อ่านข้อความจาก argument: "@path" = อ่านจากไฟล์, "@-" = อ่านจาก stdin, อื่นๆ = ใช้ค่าตรงๆ
# กัน quoting นรกเวลาส่ง description/comment ยาวๆ ที่มี backtick, $ หรือ newline
read_text_arg() {
    local val="$1"
    case "$val" in
        @-)
            cat
            ;;
        @*)
            local file="${val#@}"
            if [[ ! -f "$file" ]]; then
                echo "Error: File not found: $file" >&2
                return 1
            fi
            cat "$file"
            ;;
        *)
            printf '%s' "$val"
            ;;
    esac
}

# =============================================================================
# Configuration
# =============================================================================

# Config file location (project-level or user-level)
JIRA_CONFIG_FILE="${JIRA_CONFIG_FILE:-.jira-config}"
JIRA_USER_CONFIG="$HOME/.config/claude-km/jira.conf"

# Load config from file if exists
# Priority: .jira-config > .env > ~/.config/claude-km/jira.conf > env vars
load_config() {
    # Try project-level config first
    if [[ -f "$JIRA_CONFIG_FILE" ]]; then
        source "$JIRA_CONFIG_FILE"
    # Then try .env file (only load JIRA_* variables)
    elif [[ -f ".env" ]]; then
        while IFS='=' read -r key value; do
            # Only export JIRA_* variables, skip comments and empty lines
            if [[ "$key" =~ ^JIRA_ ]]; then
                # Remove surrounding quotes from value
                value="${value%\"}"
                value="${value#\"}"
                value="${value%\'}"
                value="${value#\'}"
                export "$key=$value"
            fi
        done < .env
    # Then try user-level config
    elif [[ -f "$JIRA_USER_CONFIG" ]]; then
        source "$JIRA_USER_CONFIG"
    fi
}

# Required environment variables (can be set in config file):
# JIRA_DOMAIN - e.g., "mycompany.atlassian.net"
# JIRA_EMAIL - e.g., "user@example.com"
# JIRA_API_TOKEN - API token from https://id.atlassian.com/manage-profile/security/api-tokens
# JIRA_PROJECT - default project key, e.g., "PROJ"
# JIRA_STORY_POINTS_FIELD - story points custom field (default: "customfield_10016")

load_config

# Default story points field (configurable via .jira-config)
JIRA_STORY_POINTS_FIELD="${JIRA_STORY_POINTS_FIELD:-customfield_10016}"

# Validate required config
validate_config() {
    local missing=()
    [[ -z "$JIRA_DOMAIN" ]] && missing+=("JIRA_DOMAIN")
    [[ -z "$JIRA_EMAIL" ]] && missing+=("JIRA_EMAIL")
    [[ -z "$JIRA_API_TOKEN" ]] && missing+=("JIRA_API_TOKEN")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Error: Missing required configuration: ${missing[*]}" >&2
        echo "" >&2
        echo "Set these in one of:" >&2
        echo "  1. Environment variables" >&2
        echo "  2. Project config: $JIRA_CONFIG_FILE" >&2
        echo "  3. Project .env file" >&2
        echo "  4. User config: $JIRA_USER_CONFIG" >&2
        echo "" >&2
        echo "Run: jira-client.sh init" >&2
        return 1
    fi

    # Sanitize JIRA_DOMAIN: strip protocol and trailing slash
    JIRA_DOMAIN="${JIRA_DOMAIN#https://}"
    JIRA_DOMAIN="${JIRA_DOMAIN#http://}"
    JIRA_DOMAIN="${JIRA_DOMAIN%/}"

    # Validate domain format
    if [[ ! "$JIRA_DOMAIN" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
        echo "Error: Invalid JIRA_DOMAIN format: $JIRA_DOMAIN" >&2
        echo "Expected: company.atlassian.net (without https://)" >&2
        return 1
    fi
}

# Auto-assign based on summary prefix mapping
auto_assign() {
    local summary="$1"
    local issue_key="$2"

    # Extract prefix from [prefix] pattern in summary
    local prefix
    prefix=$(echo "$summary" | grep -oE '^\[[^]]+\]' | tr -d '[]' | tr '-' '_' | tr '[:upper:]' '[:lower:]')

    if [[ -z "$prefix" ]]; then
        return 0
    fi

    # Lookup in mapping (JIRA_ASSIGN_MAP_<prefix>)
    local var_name="JIRA_ASSIGN_MAP_${prefix}"
    local account_id="${!var_name}"

    if [[ -n "$account_id" ]]; then
        local payload
        payload=$(jq -n --arg id "$account_id" '{accountId: $id}')
        local result
        result=$(jira_api PUT "/issue/${issue_key}/assignee" "$payload")
        if [[ -z "$result" ]]; then
            echo "Auto-assigned $issue_key (prefix: $prefix)" >&2
        else
            echo "Warning: Auto-assign failed for $issue_key" >&2
        fi
    else
        echo "Note: No auto-assign mapping for prefix [$prefix]." >&2
        echo "  Add to config: JIRA_ASSIGN_MAP_${prefix}=\"<accountId>\"" >&2
        echo "  Or create a Jira Automation Rule (Project Settings > Automation)" >&2
    fi
}

# Base URL for API calls
get_base_url() {
    echo "https://${JIRA_DOMAIN}/rest/api/3"
}

# =============================================================================
# Markdown to ADF Converter
# =============================================================================

# Convert markdown text to Atlassian Document Format (ADF) JSON
#
# รองรับ:
#   heading      : "# " .. "###### "   (รับ wiki "h2. " แปลงให้อัตโนมัติ)
#   code block   : ``` หรือ ```lang     (รับ wiki {code} / {code:sql} / {noformat})
#   table        : | a | b |  + แถวคั่น |---|---|  (แถวแรก = header)
#   list         : "- " / "* " / "+ "  และ "1. " / "1) "  (ย่อหน้านำหน้าได้)
#   blockquote   : "> "
#   rule         : --- / *** / ___
#   inline       : `code`  [text](url)  **bold**  *italic*  ~~strike~~
#
# ข้อจำกัดที่รู้ตัว: nested list จะถูกยุบเป็น flat, ห้ามใช้ | ในเซลล์ตาราง
markdown_to_adf() {
    local markdown="$1"

    # ใช้ printf ไม่ใช่ echo — echo ของ sh/dash ตีความ backslash (\b -> backspace)
    # ทำให้ SQL/regex ที่มี backslash ใน description เพี้ยน
    printf '%s' "$markdown" | jq -Rs '
def trim: sub("^[ \t]+"; "") | sub("[ \t]+$"; "");

# ---- inline marks: `code`, [text](url), **bold**, ~~strike~~, *italic* ----
def inline_nodes:
    . as $t
    | if ($t | length) == 0 then []
      else
        ([ ( $t | match("`([^`]+)`")                    | {o:.offset, l:.length, p:0, kind:"code",   txt:.captures[0].string} ),
           ( $t | match("\\[([^\\]]+)\\]\\(([^)]+)\\)") | {o:.offset, l:.length, p:1, kind:"link",   txt:.captures[0].string, url:.captures[1].string} ),
           ( $t | match("\\*\\*([^*]+)\\*\\*")          | {o:.offset, l:.length, p:2, kind:"strong", txt:.captures[0].string} ),
           ( $t | match("~~([^~]+)~~")                  | {o:.offset, l:.length, p:3, kind:"strike", txt:.captures[0].string} ),
           ( $t | match("\\*([^*]+)\\*")                | {o:.offset, l:.length, p:4, kind:"em",     txt:.captures[0].string} )
         ] | sort_by([.o, .p])) as $ms
        | if ($ms | length) == 0 then [{type:"text", text:$t}]
          else $ms[0] as $m
          | (if $m.o > 0 then [{type:"text", text: $t[0:$m.o]}] else [] end)
            + [ if   $m.kind == "code"   then {type:"text", text:$m.txt, marks:[{type:"code"}]}
                elif $m.kind == "link"   then {type:"text", text:$m.txt, marks:[{type:"link", attrs:{href:$m.url}}]}
                elif $m.kind == "strong" then {type:"text", text:$m.txt, marks:[{type:"strong"}]}
                elif $m.kind == "strike" then {type:"text", text:$m.txt, marks:[{type:"strike"}]}
                else {type:"text", text:$m.txt, marks:[{type:"em"}]} end ]
            + ($t[($m.o + $m.l):] | inline_nodes)
          end
      end;

def join_hardbreak:
    [ .[] | inline_nodes ]
    | reduce .[] as $g ([]; if (. | length) == 0 then $g else . + [{type:"hardBreak"}] + $g end);

# ---- table helpers ----
def split_row: trim | sub("^\\|"; "") | sub("\\|$"; "") | split("|") | map(trim);
def is_sep_row: (map(test("^:?-{2,}:?$")) | all);
def cell_para: {type:"paragraph", content: (if (. | length) == 0 then [{type:"text", text:" "}] else inline_nodes end)};

# ---- normalize Jira wiki markup -> markdown (กันพิมพ์ผิด format) ----
def normalize:
    sub("\r$"; "")
    | sub("^h(?<n>[1-6])\\.[ \t]+"; ("#" * (.n | tonumber)) + " ")
    | sub("^\\{code:(?<l>[A-Za-z0-9_+#-]+)\\}[ \t]*$"; "```" + .l)
    | sub("^\\{code\\}[ \t]*$"; "```")
    | sub("^\\{noformat\\}[ \t]*$"; "```");

# ---- state flushers ----
def flush_list:
    if .list != null
    then .blocks += [{type: .list_type, content: .list}] | .list = null | .list_type = null
    else . end;

def flush_para:
    if (.para | length) > 0
    then .blocks += [{type:"paragraph", content: (.para | join_hardbreak)}] | .para = []
    else . end;

def flush_quote:
    if (.quote | length) > 0
    then .blocks += [{type:"blockquote", content: [{type:"paragraph", content: (.quote | join_hardbreak)}]}] | .quote = []
    else . end;

def flush_table:
    if (.table | length) > 0
    then ([ .table[] | select(is_sep_row | not) ]) as $rows
         | (if ($rows | length) == 0 then .
            else .blocks += [{
                    type: "table",
                    attrs: {isNumberColumnEnabled: false, layout: "default"},
                    content: ( [ {type:"tableRow", content: [ $rows[0][] | {type:"tableHeader", attrs:{}, content:[cell_para]} ]} ]
                             + [ $rows[1:][]     | {type:"tableRow", content: [ .[]        | {type:"tableCell",   attrs:{}, content:[cell_para]} ]} ] )
                 }]
            end)
         | .table = []
    else . end;

def flush_all: flush_list | flush_para | flush_quote | flush_table;

split("\n") | map(normalize) |

reduce .[] as $line (
    {blocks: [], list: null, list_type: null, para: [], quote: [], table: [], in_code: false, code_lines: [], code_lang: ""};

    if .in_code then
        if ($line | test("^```")) then
            .blocks += [{
                type: "codeBlock",
                attrs: (if .code_lang != "" then {language: .code_lang} else {} end),
                content: (if (.code_lines | length) == 0 then [] else [{type:"text", text: (.code_lines | join("\n"))}] end)
            }]
            | .in_code = false | .code_lines = [] | .code_lang = ""
        else
            .code_lines += [$line]
        end

    elif ($line | test("^```")) then
        flush_all | .in_code = true | .code_lang = ($line | sub("^```"; "") | trim)

    elif ($line | test("^[ \t]*\\|")) then
        flush_list | flush_para | flush_quote | .table += [($line | split_row)]

    elif ($line | test("^[ \t]*([-*_])\\1{2,}[ \t]*$")) then
        flush_all | .blocks += [{type: "rule"}]

    elif ($line | test("^#{1,6}[ \t]")) then
        flush_all
        | ($line | capture("^(?<h>#{1,6})[ \t]+(?<t>.+)$")) as $m
        | .blocks += [{type:"heading", attrs:{level: ($m.h | length)}, content: ($m.t | trim | inline_nodes)}]

    elif ($line | test("^[ \t]*>")) then
        flush_list | flush_para | flush_table | .quote += [($line | sub("^[ \t]*>[ ]?"; ""))]

    elif ($line | test("^[ \t]*[-*+][ \t]+")) then
        flush_para | flush_quote | flush_table
        | ($line | sub("^[ \t]*[-*+][ \t]+"; "")) as $t
        | (if .list_type == "bulletList" then . else flush_list | .list_type = "bulletList" | .list = [] end)
        | .list += [{type:"listItem", content: [{type:"paragraph", content: ($t | inline_nodes)}]}]

    elif ($line | test("^[ \t]*[0-9]+[.)][ \t]+")) then
        flush_para | flush_quote | flush_table
        | ($line | sub("^[ \t]*[0-9]+[.)][ \t]+"; "")) as $t
        | (if .list_type == "orderedList" then . else flush_list | .list_type = "orderedList" | .list = [] end)
        | .list += [{type:"listItem", content: [{type:"paragraph", content: ($t | inline_nodes)}]}]

    elif ($line | test("^[ \t]*$")) then
        flush_all

    else
        flush_list | flush_quote | flush_table | .para += [($line | trim)]
    end
)
| flush_all
| {
    type: "doc",
    version: 1,
    content: (if (.blocks | length) == 0 then [{type:"paragraph", content: []}] else .blocks end)
  }
'
}

# =============================================================================
# Issue Templates
# =============================================================================

# Generate Story/Epic template markdown
generate_story_template() {
    local overview="${1:-}"
    local requirements="${2:-}"
    local system_flow="${3:-}"
    local subtask_deps="${4:-}"
    local acceptance="${5:-}"
    local dod="${6:-}"
    local test_scenarios="${7:-}"

    cat << EOF
## Overview

${overview:-[อธิบายสั้นๆ ว่าทำอะไร]}

## Requirements

${requirements:-[รายละเอียดความต้องการ]}

## System Flow

\`\`\`
${system_flow:-[ASCII art หรือ flow diagram]}
\`\`\`

## Subtask Dependencies

\`\`\`
${subtask_deps:-[dependency tree แสดงลำดับการทำงาน]}
\`\`\`

## Acceptance Criteria

### Functional Requirements
${acceptance:-[Functional requirements]}

### Admin Requirements
- [ ] Admin UI updated
- [ ] Configuration options available

### Logging Requirements
- [ ] Events logged properly
- [ ] Error tracking configured

## Definition of Done (DoD)

- [ ] Code reviewed and approved
- [ ] Unit tests passing
- [ ] Integration tests passing
- [ ] Documentation updated
- [ ] Deployed to staging

## Test Scenarios

${test_scenarios:-[Test cases สำหรับ QA]}
EOF
}

# Generate Bug template markdown
# ต้นเหตุไม่อยู่ใน template โดยตั้งใจ — เก็บที่ kb inbox note (ใส่ใน ticket เฉพาะ --root-cause-in-ticket)
generate_bug_template() {
    cat << 'EOF_TEMPLATE'
## ปัญหา

[ผู้ใช้เห็นอะไร หน้าไหน agent/แบรนด์ไหน เมื่อไร พร้อม id หรือภาพหน้าจอ]

## ขั้นตอนทำซ้ำ

1. [ขั้นตอนที่ 1]
2. [ขั้นตอนที่ 2]

## ผลที่ได้

[สิ่งที่เกิดขึ้นจริง]

## ผลที่ควรเป็น

[สิ่งที่ควรเกิดขึ้น]

## ผลกระทบ

[กระทบเงิน/รายงาน/ผู้ใช้กี่ราย กี่แบรนด์ ช่วงเวลาไหน]

## ที่ต้องการ

[ขอบเขตที่ต้องแก้]

## Acceptance Criteria

- [ ] [เมื่อ ... แล้ว ... (QA ตรวจได้)]

## Out of scope

[สิ่งที่ไม่ทำในใบนี้ + link ใบที่เกี่ยวข้อง]

## ทดสอบ

[environment, ข้อมูลทดสอบ, rollback ถ้าแตะเงินหรือข้อมูล]
EOF_TEMPLATE
}

# Generate Subtask template markdown
generate_subtask_template() {
    local scope="${1:-}"
    local blocked_by="${2:-}"
    local blocks="${3:-}"
    local tasks="${4:-}"
    local acceptance="${5:-}"

    cat << EOF
## Scope

${scope:-[อธิบายว่า subtask นี้ทำอะไร]}

## Dependencies

**Blocked by:** ${blocked_by:-None}
**Blocks:** ${blocks:-None}

## Tasks

${tasks:-[รายละเอียดงาน พร้อม file locations และ code snippets]}

## Acceptance Criteria

${acceptance:-[Checklist สำหรับ verify]}
EOF
}

# =============================================================================
# API Helper Functions
# =============================================================================

# Make authenticated API request
jira_api() {
    local method="$1"
    local endpoint="$2"
    local data="$3"

    local url="$(get_base_url)${endpoint}"
    local auth=$(echo -n "${JIRA_EMAIL}:${JIRA_API_TOKEN}" | base64)

    local curl_args=(
        -s
        -X "$method"
        -H "Authorization: Basic $auth"
        -H "Content-Type: application/json"
        -H "Accept: application/json"
    )

    if [[ -n "$data" ]]; then
        curl_args+=(-d "$data")
    fi

    curl "${curl_args[@]}" "$url"
}

# =============================================================================
# Commands
# =============================================================================

# Initialize configuration
cmd_init() {
    local domain="" email="" token="" project=""
    local config_type="project"
    local config_file

    local token_stdin=false

    # Parse arguments for non-interactive mode
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --domain)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --domain requires a value" >&2; return 1; }
                domain="$2"; shift 2 ;;
            --email)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --email requires a value" >&2; return 1; }
                email="$2"; shift 2 ;;
            --token)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --token requires a value" >&2; return 1; }
                token="$2"; shift 2 ;;
            --token-stdin)
                token_stdin=true; shift ;;
            --project)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --project requires a value" >&2; return 1; }
                project="$2"; shift 2 ;;
            --location)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --location requires a value" >&2; return 1; }
                [[ "$2" != "project" && "$2" != "user" && "$2" != "env" ]] && { echo "Error: --location must be 'project', 'user', or 'env'" >&2; return 1; }
                config_type="$2"; shift 2 ;;
            user|project|env) config_type="$1"; shift ;;
            *)
                echo "Unknown option: $1" >&2
                echo "Usage: jira-client.sh init --domain X --email Y --token Z --project P [--location project|user]" >&2
                return 1
                ;;
        esac
    done

    # Read token from stdin if --token-stdin was specified
    if [[ "$token_stdin" == true ]]; then
        read -r token
        if [[ -z "$token" ]]; then
            echo "Error: No token received from stdin" >&2
            return 1
        fi
    fi

    # Fall back to JIRA_API_TOKEN environment variable if --token not provided
    if [[ -z "$token" ]] && [[ -n "${JIRA_API_TOKEN:-}" ]]; then
        token="$JIRA_API_TOKEN"
    fi

    if [[ "$config_type" == "user" ]]; then
        config_file="$JIRA_USER_CONFIG"
        mkdir -p "$(dirname "$config_file")"
    elif [[ "$config_type" == "env" ]]; then
        config_file=".env"
    else
        config_file="$JIRA_CONFIG_FILE"
    fi

    # If arguments not fully provided, fall back to interactive mode
    if [[ -z "$domain" ]] || [[ -z "$email" ]] || [[ -z "$token" ]] || [[ -z "$project" ]]; then
        # Check if running in interactive terminal
        if [[ ! -t 0 ]]; then
            echo "Error: Non-interactive mode detected but required arguments missing." >&2
            echo "" >&2
            echo "Usage: jira-client.sh init --domain X --email Y --token Z --project P [--location project|user]" >&2
            echo "" >&2
            echo "Arguments:" >&2
            echo "  --domain      Jira domain (e.g., mycompany.atlassian.net)" >&2
            echo "  --email       Your Atlassian account email" >&2
            echo "  --token       API token (visible in process list - use alternatives below)" >&2
            echo "  --token-stdin Read token from stdin (e.g., echo \$TOKEN | jira-client.sh init --token-stdin ...)" >&2
            echo "  --project     Default project key (e.g., PROJ)" >&2
            echo "  --location    Config location: 'project' (default), 'user', or 'env'" >&2
            echo "" >&2
            echo "Token can also be set via JIRA_API_TOKEN environment variable." >&2
            return 1
        fi

        echo "Jira Configuration Setup"
        echo "========================"
        echo ""

        [[ -z "$domain" ]] && read -p "Jira Domain (e.g., mycompany.atlassian.net): " domain
        [[ -z "$email" ]] && read -p "Email: " email
        [[ -z "$token" ]] && { read -sp "API Token: " token; echo ""; }
        [[ -z "$project" ]] && read -p "Default Project Key (e.g., PROJ): " project
    fi

    # Validate required fields
    if [[ -z "$domain" ]] || [[ -z "$email" ]] || [[ -z "$token" ]] || [[ -z "$project" ]]; then
        echo "Error: All fields are required (domain, email, token, project)" >&2
        return 1
    fi

    # Format validation
    if [[ ! "$domain" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
        echo "Error: Invalid domain format. Expected something like 'mycompany.atlassian.net'." >&2
        return 1
    fi

    if [[ ! "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
        echo "Error: Invalid email format. Expected something like 'user@example.com'." >&2
        return 1
    fi

    if [[ ! "$project" =~ ^[A-Z][A-Z0-9]*$ ]]; then
        echo "Error: Invalid project key format. Use uppercase letters and numbers (e.g., 'PROJ')." >&2
        return 1
    fi

    if [[ "$config_type" == "env" ]]; then
        # For .env: remove existing JIRA_* lines and append new ones
        if [[ -f "$config_file" ]]; then
            # Remove existing JIRA_* lines
            local tmp_file
            tmp_file=$(mktemp)
            grep -v '^JIRA_' "$config_file" > "$tmp_file" 2>/dev/null || true
            mv "$tmp_file" "$config_file"
        fi
        # Append JIRA config
        cat >> "$config_file" << EOF
JIRA_DOMAIN="$domain"
JIRA_EMAIL="$email"
JIRA_API_TOKEN="$token"
JIRA_PROJECT="$project"
EOF
    else
        cat > "$config_file" << EOF
# Jira Configuration
# Generated: $(date '+%Y-%m-%d %H:%M')

JIRA_DOMAIN="$domain"
JIRA_EMAIL="$email"
JIRA_API_TOKEN="$token"
JIRA_PROJECT="$project"
EOF
    fi

    chmod 600 "$config_file"

    echo "Configuration saved to: $config_file"

    # Add to .gitignore if project-level
    if [[ "$config_type" != "user" ]] && [[ -f ".gitignore" ]]; then
        if [[ "$config_type" == "env" ]]; then
            if ! grep -q "^\.env$" .gitignore 2>/dev/null; then
                echo ".env" >> .gitignore
                echo "Added .env to .gitignore"
            fi
        else
            if ! grep -q "^\.jira-config$" .gitignore 2>/dev/null; then
                echo ".jira-config" >> .gitignore
                echo "Added .jira-config to .gitignore"
            fi
        fi
    fi
}

# Test connection
cmd_test() {
    validate_config || return 1

    echo "Testing connection to ${JIRA_DOMAIN}..."
    local result=$(jira_api GET "/myself")

    if echo "$result" | jq -e '.accountId' > /dev/null 2>&1; then
        local name=$(echo "$result" | jq -r '.displayName')
        local email=$(echo "$result" | jq -r '.emailAddress')
        echo "Connected as: $name ($email)"
        return 0
    else
        echo "Connection failed:" >&2
        echo "$result" | jq -r '.errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

# List projects
cmd_projects() {
    validate_config || return 1

    local result=$(jira_api GET "/project")
    echo "$result" | jq -r '.[] | "\(.key)\t\(.name)"' | column -t -s $'\t'
}

# Create issue
cmd_create() {
    validate_config || return 1

    local project="" summary="" description="" issue_type="Task" assign_to="" labels="" story_points="" priority="" due_date=""

    # Parse positional and flag arguments
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --assign)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --assign requires a value (accountId or 'me')" >&2; return 1; }
                assign_to="$2"; shift 2 ;;
            --assign-self)
                assign_to="me"; shift ;;
            --label|--labels)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: $1 requires comma-separated labels" >&2; return 1; }
                labels="$2"; shift 2 ;;
            --points)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --points requires a numeric value" >&2; return 1; }
                story_points="$2"; shift 2 ;;
            --priority)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --priority requires a value (Highest|High|Medium|Low|Lowest)" >&2; return 1; }
                priority="$2"; shift 2 ;;
            --due)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --due requires a date (YYYY-MM-DD)" >&2; return 1; }
                due_date="$2"; shift 2 ;;
            *)
                positional+=("$1"); shift ;;
        esac
    done

    project="${positional[0]:-$JIRA_PROJECT}"
    summary="${positional[1]:-}"
    description="${positional[2]:-}"
    if [[ -n "$description" ]]; then
        description=$(read_text_arg "$description") || return 1
    fi
    issue_type="${positional[3]:-Task}"

    if [[ -z "$project" ]] || [[ -z "$summary" ]]; then
        echo "Usage: jira-client.sh create <project> <summary> [description] [issue_type] --labels L1,L2 --points N --priority P [--assign me|accountId] [--due YYYY-MM-DD]" >&2
        return 1
    fi

    validate_due_date "$due_date" || return 1

    validate_ticket_meta "$labels" "$story_points" "$priority" "$issue_type" || return 1

    # Build payload using jq for safe JSON escaping
    local payload
    if [[ -n "$description" ]]; then
        local adf_description
        adf_description=$(markdown_to_adf "$description")

        payload=$(jq -n \
            --arg project "$project" \
            --arg summary "$summary" \
            --argjson description "$adf_description" \
            --arg issue_type "$issue_type" \
            --arg labels "$labels" \
            --arg points "$story_points" \
            --arg sp_field "$JIRA_STORY_POINTS_FIELD" \
            --arg priority "$priority" \
            --arg due_date "$due_date" \
            '{
                fields: {
                    project: { key: $project },
                    summary: $summary,
                    description: $description,
                    issuetype: { name: $issue_type }
                }
            }
            | if $labels != "" then .fields.labels = ($labels | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) else . end
            | if $points != "" then .fields[$sp_field] = ($points | tonumber) else . end
            | if $priority != "" then .fields.priority = { name: $priority } else . end
            | if $due_date != "" then .fields.duedate = $due_date else . end')
    else
        payload=$(jq -n \
            --arg project "$project" \
            --arg summary "$summary" \
            --arg issue_type "$issue_type" \
            --arg labels "$labels" \
            --arg points "$story_points" \
            --arg sp_field "$JIRA_STORY_POINTS_FIELD" \
            --arg priority "$priority" \
            --arg due_date "$due_date" \
            '{
                fields: {
                    project: { key: $project },
                    summary: $summary,
                    issuetype: { name: $issue_type }
                }
            }
            | if $labels != "" then .fields.labels = ($labels | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) else . end
            | if $points != "" then .fields[$sp_field] = ($points | tonumber) else . end
            | if $priority != "" then .fields.priority = { name: $priority } else . end
            | if $due_date != "" then .fields.duedate = $due_date else . end')
    fi

    local result=$(jira_api POST "/issue" "$payload")

    if echo "$result" | jq -e '.key' > /dev/null 2>&1; then
        local key=$(echo "$result" | jq -r '.key')
        # Info messages to stderr, key to stdout for programmatic use
        echo "Created: $key" >&2
        echo "URL: https://${JIRA_DOMAIN}/browse/$key" >&2

        # Handle assignment: explicit flag > prefix mapping
        if [[ -n "$assign_to" ]]; then
            local aid="$assign_to"
            if [[ "$aid" == "me" ]]; then
                aid=$(jira_api GET "/myself" | jq -r '.accountId')
            fi
            local assign_payload
            assign_payload=$(jq -n --arg id "$aid" '{accountId: $id}')
            local assign_result
            assign_result=$(jira_api PUT "/issue/${key}/assignee" "$assign_payload")
            if [[ -z "$assign_result" ]]; then
                echo "Assigned: $key" >&2
            else
                echo "Warning: Assignment failed for $key" >&2
            fi
        else
            auto_assign "$summary" "$key"
        fi

        echo "$key"
    else
        echo "Failed to create issue:" >&2
        echo "$result" | jq -r '.errors // .errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

# Create subtask under a parent issue
cmd_create_subtask() {
    validate_config || return 1

    local parent_key="" summary="" description="" due_date="" assign_to="" labels="" story_points="" priority=""

    # Parse arguments
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --due)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --due requires a date (YYYY-MM-DD)" >&2; return 1; }
                due_date="$2"; shift 2 ;;
            --assign)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --assign requires a value (accountId or 'me')" >&2; return 1; }
                assign_to="$2"; shift 2 ;;
            --assign-self)
                assign_to="me"; shift ;;
            --label|--labels)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: $1 requires comma-separated labels" >&2; return 1; }
                labels="$2"; shift 2 ;;
            --points)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --points requires a numeric value" >&2; return 1; }
                story_points="$2"; shift 2 ;;
            --priority)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --priority requires a value (Highest|High|Medium|Low|Lowest)" >&2; return 1; }
                priority="$2"; shift 2 ;;
            *)
                positional+=("$1"); shift ;;
        esac
    done

    parent_key="${positional[0]:-}"
    summary="${positional[1]:-}"
    description="${positional[2]:-}"
    if [[ -n "$description" ]]; then
        description=$(read_text_arg "$description") || return 1
    fi

    if [[ -z "$parent_key" ]] || [[ -z "$summary" ]]; then
        echo "Usage: jira-client.sh create-subtask <parent-key> <summary> [description] --labels L1,L2 --points N --priority P [--due YYYY-MM-DD] [--assign me|accountId]" >&2
        return 1
    fi

    validate_issue_key "$parent_key" || return 1

    validate_ticket_meta "$labels" "$story_points" "$priority" "Subtask" || return 1

    validate_due_date "$due_date" || return 1

    # Extract project from parent key
    local project
    project=$(echo "$parent_key" | cut -d'-' -f1)

    # Build payload
    local payload
    if [[ -n "$description" ]]; then
        local adf_description
        adf_description=$(markdown_to_adf "$description")

        payload=$(jq -n \
            --arg project "$project" \
            --arg parent "$parent_key" \
            --arg summary "$summary" \
            --argjson description "$adf_description" \
            --arg due_date "$due_date" \
            --arg labels "$labels" \
            --arg points "$story_points" \
            --arg sp_field "$JIRA_STORY_POINTS_FIELD" \
            --arg priority "$priority" \
            '{
                fields: {
                    project: { key: $project },
                    parent: { key: $parent },
                    summary: $summary,
                    description: $description,
                    issuetype: { name: "Subtask" }
                }
            }
            | if $due_date != "" then .fields.duedate = $due_date else . end
            | if $labels != "" then .fields.labels = ($labels | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) else . end
            | if $points != "" then .fields[$sp_field] = ($points | tonumber) else . end
            | if $priority != "" then .fields.priority = { name: $priority } else . end')
    else
        payload=$(jq -n \
            --arg project "$project" \
            --arg parent "$parent_key" \
            --arg summary "$summary" \
            --arg due_date "$due_date" \
            --arg labels "$labels" \
            --arg points "$story_points" \
            --arg sp_field "$JIRA_STORY_POINTS_FIELD" \
            --arg priority "$priority" \
            '{
                fields: {
                    project: { key: $project },
                    parent: { key: $parent },
                    summary: $summary,
                    issuetype: { name: "Subtask" }
                }
            }
            | if $due_date != "" then .fields.duedate = $due_date else . end
            | if $labels != "" then .fields.labels = ($labels | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) else . end
            | if $points != "" then .fields[$sp_field] = ($points | tonumber) else . end
            | if $priority != "" then .fields.priority = { name: $priority } else . end')
    fi

    local result=$(jira_api POST "/issue" "$payload")

    if echo "$result" | jq -e '.key' > /dev/null 2>&1; then
        local key=$(echo "$result" | jq -r '.key')
        echo "Created subtask: $key (parent: $parent_key)" >&2
        echo "URL: https://${JIRA_DOMAIN}/browse/$key" >&2

        # Handle assignment
        if [[ -n "$assign_to" ]]; then
            local aid="$assign_to"
            if [[ "$aid" == "me" ]]; then
                aid=$(jira_api GET "/myself" | jq -r '.accountId')
            fi
            local assign_payload
            assign_payload=$(jq -n --arg id "$aid" '{accountId: $id}')
            local assign_result
            assign_result=$(jira_api PUT "/issue/${key}/assignee" "$assign_payload")
            if [[ -z "$assign_result" ]]; then
                echo "Assigned: $key" >&2
            fi
        else
            auto_assign "$summary" "$key"
        fi

        echo "$key"
    else
        echo "Failed to create subtask:" >&2
        echo "$result" | jq -r '.errors // .errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

# Create multiple subtasks from a JSON file
cmd_create_subtasks() {
    validate_config || return 1

    local parent_key="${1:-}"
    local file="${2:-}"

    if [[ -z "$parent_key" ]] || [[ -z "$file" ]]; then
        echo "Usage: jira-client.sh create-subtasks <parent-key> <file.json>" >&2
        echo "" >&2
        echo "File format (JSON array):" >&2
        echo '  [{"summary": "Task 1", "description": "Details", "labels": "kol-wallet,deposit", "points": 3, "priority": "High", "due": "2026-02-10"}]' >&2
        return 1
    fi

    validate_issue_key "$parent_key" || return 1

    if [[ ! -f "$file" ]]; then
        echo "Error: File not found: $file" >&2
        return 1
    fi

    local count=0
    local total
    total=$(jq '. | length' "$file")

    # ตรวจทุก item ก่อนสร้าง กันสร้างไปครึ่งเดียวแล้ว fail (รันซ้ำจะได้ตั๋วซ้ำ)
    local idx=0 bad=0 v_labels v_points v_priority
    while read -r item; do
        idx=$((idx + 1))
        v_labels=$(echo "$item" | jq -r 'if (.labels | type) == "array" then .labels | join(",") else .labels // "" end')
        v_points=$(echo "$item" | jq -r '.points // ""')
        v_priority=$(echo "$item" | jq -r '.priority // ""')
        if ! validate_ticket_meta "$v_labels" "$v_points" "$v_priority" "Subtask" 2>/dev/null; then
            echo "Error: item $idx ($(echo "$item" | jq -r '.summary // "?"')) needs labels, points (1,2,3,5,8) and priority (Highest|High|Medium|Low|Lowest)" >&2
            bad=1
        fi
    done < <(jq -c '.[]' "$file")
    if [[ $bad -ne 0 ]]; then
        echo "Nothing created — fix $file and run again" >&2
        return 1
    fi

    echo "Creating $total subtasks under $parent_key..." >&2

    jq -c '.[]' "$file" | while read -r item; do
        local summary due_date description assign item_labels item_points item_priority
        summary=$(echo "$item" | jq -r '.summary')
        item_labels=$(echo "$item" | jq -r 'if (.labels | type) == "array" then .labels | join(",") else .labels // "" end')
        item_points=$(echo "$item" | jq -r '.points // ""')
        item_priority=$(echo "$item" | jq -r '.priority // ""')
        description=$(echo "$item" | jq -r '.description // ""')
        due_date=$(echo "$item" | jq -r '.due // ""')
        assign=$(echo "$item" | jq -r '.assign // ""')

        local args=("$parent_key" "$summary")
        [[ -n "$description" ]] && args+=("$description")
        [[ -n "$due_date" ]] && args+=("--due" "$due_date")
        [[ -n "$assign" ]] && args+=("--assign" "$assign")
        [[ -n "$item_labels" ]] && args+=("--labels" "$item_labels")
        [[ -n "$item_points" ]] && args+=("--points" "$item_points")
        [[ -n "$item_priority" ]] && args+=("--priority" "$item_priority")

        cmd_create_subtask "${args[@]}"
        count=$((count + 1))
        echo "  [$count/$total] done" >&2
    done

    echo "Created $total subtasks under $parent_key" >&2
}

# Get issue details
cmd_get() {
    validate_config || return 1

    local issue_key="$1"

    if [[ -z "$issue_key" ]]; then
        echo "Usage: jira-client.sh get <issue_key>" >&2
        return 1
    fi

    validate_issue_key "$issue_key" || return 1

    local result=$(jira_api GET "/issue/$issue_key")

    if echo "$result" | jq -e '.key' > /dev/null 2>&1; then
        echo "$result" | jq '{
            key: .key,
            summary: .fields.summary,
            status: .fields.status.name,
            type: .fields.issuetype.name,
            priority: .fields.priority.name,
            assignee: (.fields.assignee.displayName // "Unassigned"),
            reporter: .fields.reporter.displayName,
            created: .fields.created,
            updated: .fields.updated,
            url: "https://'"${JIRA_DOMAIN}"'/browse/\(.key)"
        }'
    else
        echo "Issue not found: $issue_key" >&2
        return 1
    fi
}

# List issues (with JQL)
cmd_list() {
    validate_config || return 1

    local project="${1:-$JIRA_PROJECT}"
    local status="${2:-}"
    local max_results="${3:-20}"

    local jql="project = $project"
    if [[ -n "$status" ]]; then
        jql="$jql AND status = '$status'"
    fi
    jql="$jql ORDER BY updated DESC"

    local encoded_jql=$(echo "$jql" | jq -sRr @uri)
    local result=$(jira_api GET "/search/jql?jql=$encoded_jql&maxResults=$max_results&fields=key,summary,status,issuetype,priority,assignee")

    echo "$result" | jq -r '.issues[] | "\(.key)\t\(.fields.status.name)\t\(.fields.summary)"' | column -t -s $'\t'
}

# Search issues by text
cmd_search() {
    validate_config || return 1

    local query="$1"
    local project="${2:-$JIRA_PROJECT}"
    local max_results="${3:-20}"

    if [[ -z "$query" ]]; then
        echo "Usage: jira-client.sh search <query> [project] [max_results]" >&2
        return 1
    fi

    local jql="text ~ \"$query\""
    if [[ -n "$project" ]]; then
        jql="project = $project AND $jql"
    fi
    jql="$jql ORDER BY updated DESC"

    local encoded_jql=$(echo "$jql" | jq -sRr @uri)
    local result=$(jira_api GET "/search/jql?jql=$encoded_jql&maxResults=$max_results&fields=key,summary,status,issuetype")

    echo "$result" | jq -r '.issues[] | "\(.key)\t\(.fields.status.name)\t\(.fields.summary)"' | column -t -s $'\t'
}

# Get available transitions for an issue
cmd_transitions() {
    validate_config || return 1

    local issue_key="$1"

    if [[ -z "$issue_key" ]]; then
        echo "Usage: jira-client.sh transitions <issue_key>" >&2
        return 1
    fi

    validate_issue_key "$issue_key" || return 1

    local result=$(jira_api GET "/issue/$issue_key/transitions")
    echo "$result" | jq -r '.transitions[] | "\(.id)\t\(.name)"' | column -t -s $'\t'
}

# Transition issue to new status
cmd_transition() {
    validate_config || return 1

    local issue_key="$1"
    local transition_id="$2"

    if [[ -z "$issue_key" ]] || [[ -z "$transition_id" ]]; then
        echo "Usage: jira-client.sh transition <issue_key> <transition_id>" >&2
        echo "Use 'jira-client.sh transitions <issue_key>' to see available transitions" >&2
        return 1
    fi

    validate_issue_key "$issue_key" || return 1
    validate_transition_id "$transition_id" || return 1

    # Build payload using jq for safe JSON
    local payload=$(jq -n --arg id "$transition_id" '{transition: {id: $id}}')
    local result=$(jira_api POST "/issue/$issue_key/transitions" "$payload")

    # Jira API returns 204 No Content on success (empty response)
    if [[ -z "$result" ]]; then
        echo "Transitioned $issue_key successfully"
        # Show new status
        cmd_get "$issue_key" | jq -r '"New status: \(.status)"'
    else
        echo "Failed to transition:" >&2
        echo "$result" >&2
        return 1
    fi
}

# Add comment to issue
cmd_comment() {
    validate_config || return 1

    local issue_key="$1"
    local comment="$2"

    if [[ -z "$issue_key" ]] || [[ -z "$comment" ]]; then
        echo "Usage: jira-client.sh comment <issue_key> <comment>" >&2
        return 1
    fi

    validate_issue_key "$issue_key" || return 1

    comment=$(read_text_arg "$comment") || return 1

    # Convert markdown comment to ADF format
    local adf_body
    adf_body=$(markdown_to_adf "$comment")

    local payload=$(jq -n --argjson body "$adf_body" '{body: $body}')

    local result=$(jira_api POST "/issue/$issue_key/comment" "$payload")

    if echo "$result" | jq -e '.id' > /dev/null 2>&1; then
        echo "Comment added to $issue_key"
    else
        echo "Failed to add comment:" >&2
        echo "$result" >&2
        return 1
    fi
}

# Assign issue
# Replace an issue description (markdown -> ADF)
cmd_set_description() {
    validate_config || return 1

    local issue_key="$1"
    local text="$2"

    if [[ -z "$issue_key" ]] || [[ -z "$text" ]]; then
        echo "Usage: jira-client.sh set-description <issue_key> <markdown|@file|@->" >&2
        return 1
    fi

    validate_issue_key "$issue_key" || return 1

    local content
    content=$(read_text_arg "$text") || return 1

    local adf payload result
    adf=$(markdown_to_adf "$content")
    payload=$(jq -n --argjson d "$adf" '{fields: {description: $d}}')
    result=$(jira_api PUT "/issue/$issue_key" "$payload")

    if [[ -z "$result" ]]; then
        echo "Description updated: $issue_key"
        echo "URL: https://${JIRA_DOMAIN}/browse/${issue_key}"
    else
        echo "Failed to update description:" >&2
        echo "$result" | jq -r '.errors // .errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

cmd_assign() {
    validate_config || return 1

    local issue_key="$1"
    local account_id="$2"  # Use -1 for unassigned, or account ID

    if [[ -z "$issue_key" ]]; then
        echo "Usage: jira-client.sh assign <issue_key> [account_id|-1|me]" >&2
        return 1
    fi

    validate_issue_key "$issue_key" || return 1

    # Get current user's account ID if "me"
    if [[ "$account_id" == "me" ]]; then
        account_id=$(jira_api GET "/myself" | jq -r '.accountId')
    fi

    # Build payload using jq for safe JSON escaping
    local payload
    if [[ "$account_id" == "-1" ]] || [[ -z "$account_id" ]]; then
        payload='{"accountId": null}'
    else
        payload=$(jq -n --arg id "$account_id" '{accountId: $id}')
    fi

    local result=$(jira_api PUT "/issue/$issue_key/assignee" "$payload")

    # Jira API returns 204 No Content on success (empty response)
    if [[ -z "$result" ]]; then
        if [[ "$account_id" == "-1" ]] || [[ -z "$account_id" ]]; then
            echo "Unassigned $issue_key"
        else
            echo "Assigned $issue_key"
        fi
    else
        echo "Failed to assign:" >&2
        echo "$result" >&2
        return 1
    fi
}

# Add labels to issue
cmd_add_labels() {
    validate_config || return 1

    local issue_key="$1"
    shift
    local labels=("$@")

    if [[ -z "$issue_key" ]] || [[ ${#labels[@]} -eq 0 ]]; then
        echo "Usage: jira-client.sh add-labels <issue_key> <label1> [label2] ..." >&2
        return 1
    fi

    validate_issue_key "$issue_key" || return 1

    # Build labels array for API
    local labels_json
    labels_json=$(printf '%s\n' "${labels[@]}" | jq -R . | jq -s '.')

    local payload
    payload=$(jq -n --argjson labels "$labels_json" '{
        update: {
            labels: [{ add: $labels[] }]
        }
    }' | jq -c '{update: {labels: [.update.labels[].add | {add: .}]}}')

    local result
    result=$(jira_api PUT "/issue/$issue_key" "$payload")

    if [[ -z "$result" ]]; then
        echo "Labels added to $issue_key: ${labels[*]}"
    else
        echo "Failed to add labels:" >&2
        echo "$result" | jq -r '.errors // .errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

# Create issue link (dependency)
cmd_link() {
    validate_config || return 1

    local link_type="$1"
    local from_key="$2"
    local to_key="$3"

    if [[ -z "$link_type" ]] || [[ -z "$from_key" ]] || [[ -z "$to_key" ]]; then
        echo "Usage: jira-client.sh link <type> <from_key> <to_key>" >&2
        echo "" >&2
        echo "Link types:" >&2
        echo "  blocks     - from_key blocks to_key" >&2
        echo "  blocked-by - from_key is blocked by to_key" >&2
        echo "  relates    - from_key relates to to_key" >&2
        return 1
    fi

    validate_issue_key "$from_key" || return 1
    validate_issue_key "$to_key" || return 1

    # Map friendly names to Jira link type names
    #
    # ทิศทางของ API: Jira แสดงผลเป็น "inwardIssue <outward description> outwardIssue"
    # เช่น payload {inward: A, outward: B, type: Blocks} จะแสดงว่า "A blocks B"
    # (verify กับ instance จริง 2026-08-10 — เดิม map กลับหัวจนได้ link ตรงข้ามเจตนา)
    local jira_link_type
    local inward_key outward_key
    case "$link_type" in
        blocks)
            # from_key blocks to_key
            jira_link_type="Blocks"
            inward_key="$from_key"
            outward_key="$to_key"
            ;;
        blocked-by)
            # from_key is blocked by to_key  =>  to_key blocks from_key
            jira_link_type="Blocks"
            inward_key="$to_key"
            outward_key="$from_key"
            ;;
        relates|relates-to)
            jira_link_type="Relates"
            inward_key="$from_key"
            outward_key="$to_key"
            ;;
        *)
            # Assume it's a direct Jira link type name
            jira_link_type="$link_type"
            inward_key="$from_key"
            outward_key="$to_key"
            ;;
    esac

    local payload
    payload=$(jq -n \
        --arg type "$jira_link_type" \
        --arg inward "$inward_key" \
        --arg outward "$outward_key" \
        '{
            type: { name: $type },
            inwardIssue: { key: $inward },
            outwardIssue: { key: $outward }
        }')

    local result
    result=$(jira_api POST "/issueLink" "$payload")

    if [[ -z "$result" ]]; then
        echo "Link created: $from_key $link_type $to_key"
    else
        echo "Failed to create link:" >&2
        echo "$result" | jq -r '.errors // .errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

# Create Story with template
cmd_create_story() {
    validate_config || return 1

    local project="" summary="" labels_str="" due_date="" story_points="" priority=""

    # Parse arguments
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --label|--labels)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --labels requires a value" >&2; return 1; }
                labels_str="$2"; shift 2 ;;
            --points)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --points requires a numeric value" >&2; return 1; }
                story_points="$2"; shift 2 ;;
            --priority)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --priority requires a value (Highest|High|Medium|Low|Lowest)" >&2; return 1; }
                priority="$2"; shift 2 ;;
            --due)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --due requires a date (YYYY-MM-DD)" >&2; return 1; }
                due_date="$2"; shift 2 ;;
            *)
                positional+=("$1"); shift ;;
        esac
    done

    project="${positional[0]:-$JIRA_PROJECT}"
    summary="${positional[1]:-}"

    if [[ -z "$project" ]] || [[ -z "$summary" ]]; then
        echo "Usage: jira-client.sh create-story <project> <summary> --labels L1,L2 --points N --priority P [--due YYYY-MM-DD]" >&2
        return 1
    fi

    validate_ticket_meta "$labels_str" "$story_points" "$priority" "Story" || return 1
    validate_due_date "$due_date" || return 1

    # Generate template description
    local description
    description=$(generate_story_template)

    # Build payload
    local adf_description
    adf_description=$(markdown_to_adf "$description")

    local payload
    payload=$(jq -n \
        --arg project "$project" \
        --arg summary "$summary" \
        --argjson description "$adf_description" \
        --arg due_date "$due_date" \
        --arg points "$story_points" \
        --arg sp_field "$JIRA_STORY_POINTS_FIELD" \
        --arg priority "$priority" \
        --arg labels "$labels_str" \
        '{
            fields: {
                project: { key: $project },
                summary: $summary,
                description: $description,
                issuetype: { name: "Story" }
            }
        }
        | if $due_date != "" then .fields.duedate = $due_date else . end
        | if $points != "" then .fields[$sp_field] = ($points | tonumber) else . end
        | if $priority != "" then .fields.priority = { name: $priority } else . end
        | .fields.labels = ($labels | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")))')

    local result
    result=$(jira_api POST "/issue" "$payload")

    if echo "$result" | jq -e '.key' > /dev/null 2>&1; then
        local key
        key=$(echo "$result" | jq -r '.key')
        echo "Created Story: $key" >&2
        echo "URL: https://${JIRA_DOMAIN}/browse/$key" >&2

        echo "$key"
    else
        echo "Failed to create story:" >&2
        echo "$result" | jq -r '.errors // .errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

# Create Bug with template + kb 00-inbox note
# ต้นเหตุ (--root-cause) ไปที่ kb note เสมอ · ใส่ใน ticket เฉพาะเมื่อระบุ --root-cause-in-ticket
cmd_create_bug() {
    validate_config || return 1

    local labels="" assign_to="" story_points="" priority="" root_cause="" root_cause_in_ticket=false
    local kb_system="" kb_dir="${KB_DIR:-}" no_kb=false

    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --label|--labels)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: $1 requires comma-separated labels" >&2; return 1; }
                labels="$2"; shift 2 ;;
            --assign)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --assign requires a value (accountId or 'me')" >&2; return 1; }
                assign_to="$2"; shift 2 ;;
            --points)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --points requires a numeric value" >&2; return 1; }
                story_points="$2"; shift 2 ;;
            --priority)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --priority requires a value (Highest|High|Medium|Low|Lowest)" >&2; return 1; }
                priority="$2"; shift 2 ;;
            --root-cause)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --root-cause requires text or @file" >&2; return 1; }
                root_cause=$(read_text_arg "$2") || return 1; shift 2 ;;
            --root-cause-in-ticket)
                root_cause_in_ticket=true; shift ;;
            --system)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --system requires a value" >&2; return 1; }
                kb_system="$2"; shift 2 ;;
            --kb-dir)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --kb-dir requires a path" >&2; return 1; }
                kb_dir="$2"; shift 2 ;;
            --no-kb)
                no_kb=true; shift ;;
            *)
                positional+=("$1"); shift ;;
        esac
    done

    local project="${positional[0]:-$JIRA_PROJECT}"
    local summary="${positional[1]:-}"
    local description="${positional[2]:-}"

    if [[ -z "$project" ]] || [[ -z "$summary" ]]; then
        echo "Usage: jira-client.sh create-bug <project> <summary> [description|@file] --labels L1,L2 --points N --priority P [--assign me|accountId] [--root-cause text|@file] [--root-cause-in-ticket] [--system name] [--kb-dir path] [--no-kb]" >&2
        return 1
    fi
    if [[ "$root_cause_in_ticket" == true && -z "$root_cause" ]]; then
        echo "Error: --root-cause-in-ticket requires --root-cause" >&2
        return 1
    fi
    validate_ticket_meta "$labels" "$story_points" "$priority" "Bug" || return 1

    if [[ -n "$description" ]]; then
        description=$(read_text_arg "$description") || return 1
    else
        description=$(generate_bug_template)
    fi

    local ticket_body="$description"
    if [[ "$root_cause_in_ticket" == true ]]; then
        ticket_body="${ticket_body}"$'\n\n'"## ต้นเหตุ"$'\n\n'"${root_cause}"
    fi

    # ส่งผ่านไฟล์ชั่วคราว กัน description ที่ขึ้นต้นด้วย @ ถูกตีความเป็น path
    local body_file
    body_file=$(mktemp) || return 1
    printf '%s\n' "$ticket_body" > "$body_file"

    local create_args=("$project" "$summary" "@$body_file" "Bug")
    [[ -n "$labels" ]] && create_args+=(--labels "$labels")
    [[ -n "$assign_to" ]] && create_args+=(--assign "$assign_to")
    [[ -n "$story_points" ]] && create_args+=(--points "$story_points")
    [[ -n "$priority" ]] && create_args+=(--priority "$priority")

    # script รันด้วย set -e — จับ exit code เองให้ลบไฟล์ชั่วคราวได้แม้ create ล้มเหลว
    local key rc=0
    key=$(cmd_create "${create_args[@]}") || rc=$?
    rm -f "$body_file"
    [[ $rc -ne 0 || -z "$key" ]] && return 1

    if [[ "$no_kb" != true ]]; then
        write_bug_kb_note "$key" "$summary" "$description" "$root_cause" "$labels" "$kb_system" "$kb_dir" \
            || echo "Warning: ticket created but kb note failed for $key" >&2
    fi

    echo "$key"
}

# เขียน kb/00-inbox/YYYY-MM-DD <KEY> <system> - <title>.md ตาม VAULT-CONVENTIONS
write_bug_kb_note() {
    local key="$1" summary="$2" description="$3" root_cause="$4" labels="$5" system="$6" kb_dir="$7"

    if [[ -z "$kb_dir" ]]; then
        kb_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/kb"
    fi
    if [[ ! -d "$kb_dir/00-inbox" ]]; then
        echo "Error: kb inbox not found: $kb_dir/00-inbox (ใช้ --kb-dir / KB_DIR หรือ --no-kb ถ้า project ไม่มี kb)" >&2
        return 1
    fi

    # ชื่อเรื่อง = summary ที่ตัด [repo] prefix ออก · system = --system หรือ repo จาก prefix (ตัด kol- ออก)
    local title="$summary" prefix=""
    if [[ "$summary" =~ ^\[([^]]+)\][[:space:]]*(.*)$ ]]; then
        prefix="${BASH_REMATCH[1]}"
        title="${BASH_REMATCH[2]}"
    fi
    if [[ -z "$system" ]]; then
        system="${prefix#kol-}"
    fi

    # อักขระที่ใช้เป็นชื่อไฟล์/ใน Obsidian wikilink ไม่ได้ → '-' (กัน path traversal ผ่าน / ด้วย)
    system=$(printf '%s' "$system" | tr '/\\[]#^|:?*"<>' '-' | sed 's/\.\.*/./g')
    title=$(printf '%s' "$title" | tr '/\\[]#^|:?*"<>' '-')
    [[ -z "$system" ]] && system="general"
    [[ -z "${title// /}" ]] && title="untitled"

    local today
    today=$(TZ='Asia/Bangkok' date '+%Y-%m-%d')
    local note="$kb_dir/00-inbox/${today} ${key} ${system} - ${title}.md"
    if [[ -e "$note" ]]; then
        echo "Error: kb note already exists: $note" >&2
        return 1
    fi

    local tags="inbox, bug"
    if [[ -n "$labels" ]]; then
        local label
        IFS=',' read -ra label_arr <<< "$labels"
        for label in "${label_arr[@]}"; do
            label="${label// /}"
            [[ -n "$label" && "$label" != "bug" ]] && tags="$tags, $label"
        done
    fi

    local cause_section
    if [[ -n "$root_cause" ]]; then
        cause_section="$root_cause"
    else
        cause_section="ยังไม่ทราบ — เติมเมื่อพบ (ระบุว่าส่วนไหนยืนยันแล้ว ส่วนไหนสันนิษฐาน)"
    fi

    # heading ของ ticket ลดลง 1 ระดับ ให้อยู่ใต้ "## รายละเอียดตอนเปิด ticket"
    local nested_description
    nested_description=$(printf '%s\n' "$description" | sed -E 's/^(#{1,5}) /#\1 /')

    cat > "$note" << EOF_NOTE || return 1
---
tags: [${tags}]
type: idea
jira: ${key}
date: ${today}
status: backlog
---

# ${key} — ${title}

> ticket: [${key}](https://${JIRA_DOMAIN}/browse/${key}) (Bug) — เปิด ${today}
> ticket ไม่ใส่ต้นเหตุโดยค่าเริ่มต้น ต้นเหตุจดไว้ที่ note นี้

## ต้นเหตุ

${cause_section}

## รายละเอียดตอนเปิด ticket

${nested_description}
EOF_NOTE

    echo "KB note: $note" >&2
    commit_kb_note "$kb_dir" "$note" "$key"
}

# commit (+push) เฉพาะ note ที่เพิ่งสร้าง กัน note ค้างแบบ untracked ใน kb
# ปิดได้ด้วย KB_NOTE_COMMIT=0 (ไม่ commit) หรือ KB_NOTE_PUSH=0 (commit แต่ไม่ push)
# ล้มเหลวแค่เตือน ไม่ทำให้คำสั่งสร้าง ticket fail
commit_kb_note() {
    local kb_dir="$1" note="$2" key="$3"
    [[ "${KB_NOTE_COMMIT:-1}" == "0" ]] && return 0
    if ! git -C "$kb_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        return 0
    fi
    local rel="00-inbox/$(basename "$note")"
    # pathspec commit: commit เฉพาะไฟล์นี้ แม้มีไฟล์อื่น staged ค้างอยู่
    if ! git -C "$kb_dir" add -- "$rel" \
        || ! git -C "$kb_dir" commit -q -m "docs: ${key} - inbox note" -- "$rel"; then
        echo "Warning: kb note not committed — commit it yourself: $note" >&2
        return 0
    fi
    echo "KB note committed: $(git -C "$kb_dir" rev-parse --short HEAD)" >&2
    [[ "${KB_NOTE_PUSH:-1}" == "0" ]] && return 0
    if git -C "$kb_dir" push -q >/dev/null 2>&1; then
        echo "KB note pushed" >&2
    else
        echo "Warning: kb note committed locally but push failed (pull --rebase แล้ว push เอง)" >&2
    fi
    return 0
}

# Create Epic with template
cmd_create_epic() {
    validate_config || return 1

    local project="" summary="" labels_str="" due_date="" story_points="" priority=""

    # Parse arguments
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --label|--labels)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --labels requires a value" >&2; return 1; }
                labels_str="$2"; shift 2 ;;
            --points)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --points requires a numeric value" >&2; return 1; }
                story_points="$2"; shift 2 ;;
            --priority)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --priority requires a value (Highest|High|Medium|Low|Lowest)" >&2; return 1; }
                priority="$2"; shift 2 ;;
            --due)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --due requires a date (YYYY-MM-DD)" >&2; return 1; }
                due_date="$2"; shift 2 ;;
            *)
                positional+=("$1"); shift ;;
        esac
    done

    project="${positional[0]:-$JIRA_PROJECT}"
    summary="${positional[1]:-}"

    if [[ -z "$project" ]] || [[ -z "$summary" ]]; then
        echo "Usage: jira-client.sh create-epic <project> <summary> --labels L1,L2 [--due YYYY-MM-DD]" >&2
        return 1
    fi

    validate_ticket_meta "$labels_str" "$story_points" "$priority" "Epic" || return 1
    validate_due_date "$due_date" || return 1

    # Generate template description
    local description
    description=$(generate_story_template)

    # Build payload
    local adf_description
    adf_description=$(markdown_to_adf "$description")

    local payload
    payload=$(jq -n \
        --arg project "$project" \
        --arg summary "$summary" \
        --argjson description "$adf_description" \
        --arg due_date "$due_date" \
        --arg points "$story_points" \
        --arg sp_field "$JIRA_STORY_POINTS_FIELD" \
        --arg priority "$priority" \
        --arg labels "$labels_str" \
        '{
            fields: {
                project: { key: $project },
                summary: $summary,
                description: $description,
                issuetype: { name: "Epic" }
            }
        }
        | if $due_date != "" then .fields.duedate = $due_date else . end
        | if $points != "" then .fields[$sp_field] = ($points | tonumber) else . end
        | if $priority != "" then .fields.priority = { name: $priority } else . end
        | .fields.labels = ($labels | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")))')

    local result
    result=$(jira_api POST "/issue" "$payload")

    if echo "$result" | jq -e '.key' > /dev/null 2>&1; then
        local key
        key=$(echo "$result" | jq -r '.key')
        echo "Created Epic: $key" >&2
        echo "URL: https://${JIRA_DOMAIN}/browse/$key" >&2

        echo "$key"
    else
        echo "Failed to create epic:" >&2
        echo "$result" | jq -r '.errors // .errorMessages[]?' 2>/dev/null || echo "$result" >&2
        return 1
    fi
}

# Create subtask with template (enhanced version)
cmd_create_subtask_templated() {
    validate_config || return 1

    local parent_key="" summary="" labels_str="" due_date="" blocked_by="" blocks="" story_points="" priority=""

    # Parse arguments
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --label|--labels)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --labels requires a value" >&2; return 1; }
                labels_str="$2"; shift 2 ;;
            --points)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --points requires a numeric value" >&2; return 1; }
                story_points="$2"; shift 2 ;;
            --priority)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --priority requires a value (Highest|High|Medium|Low|Lowest)" >&2; return 1; }
                priority="$2"; shift 2 ;;
            --due)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --due requires a date (YYYY-MM-DD)" >&2; return 1; }
                due_date="$2"; shift 2 ;;
            --blocked-by)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --blocked-by requires issue keys" >&2; return 1; }
                blocked_by="$2"; shift 2 ;;
            --blocks)
                [[ -z "${2:-}" || "$2" == --* ]] && { echo "Error: --blocks requires issue keys" >&2; return 1; }
                blocks="$2"; shift 2 ;;
            *)
                positional+=("$1"); shift ;;
        esac
    done

    parent_key="${positional[0]:-}"
    summary="${positional[1]:-}"

    if [[ -z "$parent_key" ]] || [[ -z "$summary" ]]; then
        echo "Usage: jira-client.sh create-subtask-templated <parent-key> <summary> [options]" >&2
        echo "" >&2
        echo "Options:" >&2
        echo "  --labels L1,L2            Labels (required)" >&2
        echo "  --points N                Story points (required: 1,2,3,5,8)" >&2
        echo "  --priority P              Highest|High|Medium|Low|Lowest (required)" >&2
        echo "  --due YYYY-MM-DD          Set due date" >&2
        echo "  --blocked-by KEY1,KEY2    Create 'blocked by' links" >&2
        echo "  --blocks KEY1,KEY2        Create 'blocks' links" >&2
        return 1
    fi

    validate_issue_key "$parent_key" || return 1
    validate_ticket_meta "$labels_str" "$story_points" "$priority" "Subtask" || return 1
    validate_due_date "$due_date" || return 1

    # Generate template description
    local description
    description=$(generate_subtask_template "" "$blocked_by" "$blocks")

    # Create subtask using array for proper argument handling
    local create_args=("$parent_key" "$summary" "$description" --labels "$labels_str" --points "$story_points" --priority "$priority")
    if [[ -n "$due_date" ]]; then
        create_args+=(--due "$due_date")
    fi

    local key
    key=$(cmd_create_subtask "${create_args[@]}")

    if [[ -z "$key" ]]; then
        return 1
    fi

    # Create dependency links
    if [[ -n "$blocked_by" ]]; then
        IFS=',' read -ra blocked_arr <<< "$blocked_by"
        for blocker in "${blocked_arr[@]}"; do
            cmd_link "blocked-by" "$key" "$blocker"
        done
    fi

    if [[ -n "$blocks" ]]; then
        IFS=',' read -ra blocks_arr <<< "$blocks"
        for blocked in "${blocks_arr[@]}"; do
            cmd_link "blocks" "$key" "$blocked"
        done
    fi

    echo "$key"
}

# Get my assigned issues
cmd_my_issues() {
    validate_config || return 1

    local status="${1:-}"
    local max_results="${2:-20}"

    local jql="assignee = currentUser()"
    if [[ -n "$status" ]]; then
        jql="$jql AND status = '$status'"
    fi
    jql="$jql ORDER BY updated DESC"

    local encoded_jql=$(echo "$jql" | jq -sRr @uri)
    local result=$(jira_api GET "/search/jql?jql=$encoded_jql&maxResults=$max_results&fields=key,summary,status,issuetype,project")

    echo "$result" | jq -r '.issues[] | "\(.key)\t\(.fields.status.name)\t\(.fields.summary)"' | column -t -s $'\t'
}

# List assignable users for a project
cmd_users() {
    validate_config || return 1

    local project="${1:-$JIRA_PROJECT}"

    if [[ -z "$project" ]]; then
        echo "Usage: jira-client.sh users [project]" >&2
        return 1
    fi

    local result
    result=$(jira_api GET "/user/assignable/search?project=$project&maxResults=50")

    if echo "$result" | jq -e '.[0].accountId' > /dev/null 2>&1; then
        printf "%-40s %-25s %s\n" "ACCOUNT_ID" "DISPLAY_NAME" "EMAIL"
        printf "%-40s %-25s %s\n" "----------" "------------" "-----"
        echo "$result" | jq -r '.[] | "\(.accountId)\t\(.displayName)\t\(.emailAddress // "N/A")"' | \
            while IFS=$'\t' read -r id name email; do
                printf "%-40s %-25s %s\n" "$id" "$name" "$email"
            done
    else
        echo "No assignable users found for project $project" >&2
        return 1
    fi
}

# Show status/config info
cmd_status() {
    echo "=== Jira Client Configuration ==="
    echo ""

    if [[ -f "$JIRA_CONFIG_FILE" ]]; then
        echo "Project config: $JIRA_CONFIG_FILE (found)"
    else
        echo "Project config: $JIRA_CONFIG_FILE (not found)"
    fi

    if [[ -f "$JIRA_USER_CONFIG" ]]; then
        echo "User config: $JIRA_USER_CONFIG (found)"
    else
        echo "User config: $JIRA_USER_CONFIG (not found)"
    fi

    echo ""
    echo "Current settings:"
    echo "  Domain: ${JIRA_DOMAIN:-<not set>}"
    echo "  Email: ${JIRA_EMAIL:-<not set>}"
    # Never expose token value - only show if set or not
    if [[ -n "$JIRA_API_TOKEN" ]]; then
        echo "  Token: <set>"
    else
        echo "  Token: <not set>"
    fi
    echo "  Project: ${JIRA_PROJECT:-<not set>}"
}

# =============================================================================
# Main
# =============================================================================

show_help() {
    cat << 'EOF'
Jira API Client for Claude KM Skill

Usage: jira-client.sh <command> [arguments]

Configuration Commands:
  init [options]         Initialize configuration
                        Options: --domain, --email, --token, --token-stdin, --project
                        --location: project (default), user, or env (.env file)
  test                  Test connection
  status                Show configuration status

Issue Commands:
  Every create command requires --labels, --points (1,2,3,5,8) and --priority
  (Highest|High|Medium|Low|Lowest). Estimate them before creating the ticket.
  Epic needs --labels only (the RUAYS Epic create screen has no priority / story point).

  create <project> <summary> [description] [type] --labels L1,L2 --points N --priority P [--assign me|accountId] [--due YYYY-MM-DD]
                        Create new issue (auto-assigns via prefix mapping)
  create-story <project> <summary> --labels L1,L2 --points N --priority P [--due YYYY-MM-DD]
                        Create Story with standard template
  create-epic <project> <summary> --labels L1,L2 [--due YYYY-MM-DD]
                        Create Epic with standard template
  create-bug <project> <summary> [description|@file] --labels L1,L2 --points N --priority P [--assign me|accountId]
             [--root-cause text|@file] [--root-cause-in-ticket] [--system name] [--kb-dir path] [--no-kb]
                        Create Bug with template + kb 00-inbox note (root cause → kb only by default)
  create-subtask <parent-key> <summary> [description] --labels L1,L2 --points N --priority P [--due YYYY-MM-DD] [--assign me|accountId]
                        Create subtask under parent issue
  create-subtask-templated <parent-key> <summary> [options]
                        Create subtask with template and dependency links
                        Options: --labels, --points, --priority (required), --due, --blocked-by, --blocks
  create-subtasks <parent-key> <file.json>
                        Batch create subtasks from JSON file (each item needs labels, points, priority)
  get <issue_key>       Get issue details
  list [project] [status] [max]
                        List issues in project
  search <query> [project] [max]
                        Search issues by text
  my-issues [status] [max]
                        List my assigned issues

Status Commands:
  transitions <issue_key>
                        List available transitions
  transition <issue_key> <transition_id>
                        Transition issue to new status

Link & Label Commands:
  add-labels <issue_key> <label1> [label2] ...
                        Add labels to an issue
  link <type> <from_key> <to_key>
                        Create issue link (blocks, blocked-by, relates)

Other Commands:
  comment <issue_key> <comment|@file|@->
                        Add comment to issue
  set-description <issue_key> <markdown|@file|@->
                        Replace an issue description
  assign <issue_key> [account_id|me|-1]
                        Assign issue (me=self, -1=unassign)
  users [project]       List assignable users with accountId
  projects              List available projects

Text input (description / comment):
  ส่งเป็น "@path/to/file.md" เพื่ออ่านจากไฟล์ หรือ "@-" เพื่ออ่านจาก stdin
  แนะนำให้ใช้ @file เสมอเมื่อข้อความยาว/มี backtick/$ — กันปัญหา quoting

Markdown ที่รองรับ (แปลงเป็น ADF ให้อัตโนมัติ):
  # heading (ถึง ######) . ```code``` หรือ ```sql . ตาราง | a | b | พร้อมแถวคั่น |---|
  - bullet / 1. ordered . > blockquote . --- rule
  `inline code` . [text](url) . **bold** . *italic* . ~~strike~~
  wiki markup (h2. / {code} / {code:sql} / {noformat}) จะถูกแปลงให้อัตโนมัติ
  ข้อจำกัด: nested list จะถูกยุบเป็น flat, ห้ามใช้อักขระ | ภายในเซลล์ตาราง

Issue Templates:
  Story/Epic template sections:
    - Overview, Requirements, System Flow
    - Subtask Dependencies, Acceptance Criteria
    - Definition of Done (DoD), Test Scenarios

  Bug template sections:
    - ปัญหา, ขั้นตอนทำซ้ำ, ผลที่ได้, ผลที่ควรเป็น, ผลกระทบ
    - ที่ต้องการ, Acceptance Criteria, Out of scope, ทดสอบ
    - ต้นเหตุ: kb/00-inbox note เสมอ · ticket เฉพาะ --root-cause-in-ticket
    - kb note ถูก commit + push เฉพาะไฟล์นั้นอัตโนมัติ (KB_NOTE_COMMIT=0 / KB_NOTE_PUSH=0 เพื่อปิด)

  Subtask template sections:
    - Scope, Dependencies (Blocked by / Blocks)
    - Tasks (with file locations, code snippets)
    - Acceptance Criteria

Examples:
  jira-client.sh init
  jira-client.sh init --domain myco.atlassian.net --email me@co.com --token XXXX --project PROJ
  jira-client.sh init --domain myco.atlassian.net --email me@co.com --project PROJ --token-stdin <<< "$TOKEN"
  JIRA_API_TOKEN=XXX jira-client.sh init --domain myco.atlassian.net --email me@co.com --project PROJ
  jira-client.sh init --domain myco.atlassian.net --email me@co.com --token X --project P --location env
  jira-client.sh create-bug PROJ "[kol-wallet] Fix duplicate deposit" @/tmp/bug.md --labels kol-wallet,deposit,bug --points 3 --priority High
  jira-client.sh create PROJ "[kol-api] Add endpoint" "Details" Task --labels kol-backend,report --points 2 --priority Medium --assign me
  jira-client.sh create-story PROJ "New feature" --labels kol-player,player --points 5 --priority Medium --due 2026-02-14
  jira-client.sh create-epic PROJ "Big initiative" --labels kol-backend
  jira-client.sh create-subtask PROJ-123 "[kol-api] Implement handler" "## Details" --labels kol-backend --points 2 --priority Medium --due 2026-02-10
  jira-client.sh create-subtask-templated PROJ-123 "Phase 1: Data Models" --labels kol-backend --points 3 --priority High --blocked-by PROJ-120
  jira-client.sh create-subtasks PROJ-123 subtasks.json
  jira-client.sh add-labels PROJ-123 Backend Player
  jira-client.sh link blocks PROJ-124 PROJ-125
  jira-client.sh users PROJ
  jira-client.sh list PROJ "In Progress"
  jira-client.sh transition PROJ-123 31
  jira-client.sh my-issues "To Do"

Environment Variables:
  JIRA_DOMAIN           Jira domain (e.g., company.atlassian.net)
  JIRA_EMAIL            Your Atlassian account email
  JIRA_API_TOKEN        API token from Atlassian
  JIRA_PROJECT          Default project key
  JIRA_STORY_POINTS_FIELD  Story points custom field (default: customfield_10016)

Auto-assign Configuration:
  Add prefix mappings to .jira-config:
    JIRA_ASSIGN_MAP_api="accountId-of-backend-dev"
    JIRA_ASSIGN_MAP_frontend="accountId-of-frontend-dev"
  Issues with [api] or [frontend] prefix will be auto-assigned.
  Use 'jira-client.sh users' to find accountIds.

Token Methods (most secure first):
  1. Interactive mode: prompted securely (hidden input)
  2. --token-stdin: pipe from secret manager (e.g., echo "$TOKEN" | jira-client.sh init --token-stdin ...)
  3. JIRA_API_TOKEN env var: set before running init (not logged in history)
  4. --token flag: visible in process list and shell history (least secure)
EOF
}

# Main command dispatcher
main() {
    local command="${1:-}"

    # Show help when no command or explicit help flag
    if [[ -z "$command" || "$command" == "help" || "$command" == "--help" || "$command" == "-h" ]]; then
        show_help
        return 0
    fi

    # Shift past command name (safe here because we know $1 exists)
    shift

    case "$command" in
        init)        cmd_init "$@" ;;
        test)        cmd_test "$@" ;;
        status)      cmd_status "$@" ;;
        projects)    cmd_projects "$@" ;;
        create)      cmd_create "$@" ;;
        create-story)    cmd_create_story "$@" ;;
        create-epic)     cmd_create_epic "$@" ;;
        create-subtask)  cmd_create_subtask "$@" ;;
        create-subtask-templated) cmd_create_subtask_templated "$@" ;;
        create-bug)      cmd_create_bug "$@" ;;
        create-subtasks) cmd_create_subtasks "$@" ;;
        get)         cmd_get "$@" ;;
        list)        cmd_list "$@" ;;
        search)      cmd_search "$@" ;;
        my-issues)   cmd_my_issues "$@" ;;
        transitions) cmd_transitions "$@" ;;
        transition)  cmd_transition "$@" ;;
        comment)     cmd_comment "$@" ;;
        set-description) cmd_set_description "$@" ;;
        assign)      cmd_assign "$@" ;;
        add-labels)  cmd_add_labels "$@" ;;
        link)        cmd_link "$@" ;;
        users)       cmd_users "$@" ;;
        *)
            echo "Unknown command: $command" >&2
            echo "Run 'jira-client.sh help' for usage" >&2
            return 1
            ;;
    esac
}

main "$@"
