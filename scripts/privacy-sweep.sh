#!/bin/bash
# privacy-sweep.sh — find household data before it reaches a public commit.
#
# The repository is public and the appliance serves a real household. This sweep flags,
# in the lines a commit would ADD:
#   mac       MAC addresses
#   lan-ip    private IPv4 addresses other than the documents' placeholder 192.168.0.53
#   name      host and device names from the private list (private/privacy-names.txt,
#             one name per line, # comments; matched case-insensitively as whole words)
#   password  the admin password from .env.production (never printed)
#   mention   a bare @word in a Markdown file or a commit message (GitHub notifies that
#             account); code tokens in backticks are fine
#
# Usage:
#   scripts/privacy-sweep.sh                 the staged diff (what `git commit` would record)
#   scripts/privacy-sweep.sh --staged        the same
#   scripts/privacy-sweep.sh --range A..B    the lines added between two commits
#   scripts/privacy-sweep.sh --files F...    whole files (every line counts as added)
#   scripts/privacy-sweep.sh --all           every tracked file, whole
#   scripts/privacy-sweep.sh --message FILE  a commit message (also checks mentions)
#   scripts/privacy-sweep.sh --scan ...      also hand the files to a scanner of your own: the
#                                            executable named by PRIVACY_SWEEP_SCANNER (default
#                                            private/privacy-scan.sh, not tracked). It gets the
#                                            files' absolute paths; a non-zero exit is a finding
#
# Known false positives are listed in scripts/privacy-sweep.allow (tracked): a finding is
# dropped when its file matches the entry's path glob and its line matches the entry's
# regex. Never add a real address or name there.
#
# Exit: 0 nothing found, 1 findings (listed), 2 usage error.
set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "privacy-sweep: not in a git repository" >&2; exit 2; }
cd "$ROOT" || exit 2
ALLOW=scripts/privacy-sweep.allow
NAMES=private/privacy-names.txt
PLACEHOLDER='192.168.0.53'
MAC_RE='(^|[^0-9A-Fa-f:])([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}([^0-9A-Fa-f:]|$)'
LAN_RE='(^|[^0-9.])(10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|192\.168\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3})([^0-9]|$)'
MENTION_RE='(^|[^`[:alnum:]_./-])@[A-Za-z][A-Za-z0-9-]*'

MODE=staged; EXTRA_SCAN=0; RANGE=""; MSGFILE=""; declare -a FILES=()
while (( $# )); do
    case $1 in
        --staged) MODE=staged ;;
        --range)  MODE=range; RANGE=${2:?--range needs A..B}; shift ;;
        --files)  MODE=files; shift; FILES=("$@"); break ;;
        --all)    MODE=files; mapfile -t FILES < <(git ls-files) ;;
        --message) MODE=message; MSGFILE=${2:?--message needs a file}; shift ;;
        --scan)   EXTRA_SCAN=1 ;;
        -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "privacy-sweep: unknown option $1" >&2; exit 2 ;;
    esac
    shift
done

# ---------------------------------------------------------------- the lines to check
# Emits "file<TAB>line<TAB>text" for every added line.
added_lines() {
    case $MODE in
        staged|range)
            local -a args=(--cached); [[ $MODE == range ]] && args=("$RANGE")
            git diff "${args[@]}" --no-color --no-ext-diff -U0 --diff-filter=ACMR -- . ':(exclude)*.tga' \
            | awk '/^\+\+\+ / { f = substr($0, 7); next }
                   /^@@/ { split($3, a, ","); n = substr(a[1], 2) + 0; next }
                   /^\+/ { printf "%s\t%d\t%s\n", f, n, substr($0, 2); n++ }' ;;
        files)
            local f
            for f in "${FILES[@]}"; do
                [[ -f $f ]] || continue
                grep -Iq . "$f" 2>/dev/null || continue          # skip binary files
                awk -v f="$f" '{ printf "%s\t%d\t%s\n", f, NR, $0 }' "$f"
            done ;;
        message)
            awk -v f="(commit message)" '!/^#/ { printf "%s\t%d\t%s\n", f, NR, $0 }' "$MSGFILE" ;;
    esac
}

# ---------------------------------------------------------------- private patterns
NAMES_FILE=/dev/null; [[ -r $NAMES ]] && NAMES_FILE=$NAMES
ALLOW_FILE=/dev/null; [[ -r $ALLOW ]] && ALLOW_FILE=$ALLOW
PW=""
if [[ -r .env.production ]]; then
    PW=$(grep -m1 -E '^PIHOLE_PASSWORD=' .env.production | sed -E "s/^PIHOLE_PASSWORD=//; s/^['\"]//; s/['\"]$//")
fi

# ---------------------------------------------------------------- scan
# One awk pass over every added line. The password reaches awk through the environment,
# never the command line, and is compared with index(), never printed.
SCAN=$(mktemp); trap 'rm -f "$SCAN"' EXIT
added_lines > "$SCAN"
REPORT=$(KE_SWEEP_PW=$PW awk -F'\t' -v ph="$PLACEHOLDER" -v macre="$MAC_RE" -v lanre="$LAN_RE" \
    -v menre="$MENTION_RE" '
    function rx_escape(t) { gsub(/[][\\.^$*+?(){}|\/]/, "\\\\&", t); return t }
    function glob_rx(g) { g = rx_escape(g); gsub(/\\\*/, ".*", g); gsub(/\\\?/, ".", g); return "^" g "$" }
    function allowed(f, t,    i) { for (i = 1; i <= na; i++) if (f ~ ag[i] && t ~ ar[i]) return 1; return 0 }
    function flag(kind, f, n, t) { nf++; printf "FLAG %-8s %s:%s: %s\n", kind, f, n, substr(t, 1, 160) }
    FILENAME == ARGV[1] {                               # names: one per line, # comments
        sub(/[[:space:]]+$/, ""); if ($0 ~ /^[[:space:]]*(#|$)/) next
        nn++; nm[nn] = "(^|[^[:alnum:]_])" rx_escape(tolower($0)) "([^[:alnum:]_]|$)"; next }
    FILENAME == ARGV[2] {                               # allow-list: <glob> <regex>
        if ($0 ~ /^[[:space:]]*(#|$)/) next
        line = $0; g = line; sub(/[[:space:]].*/, "", g); r = line; sub(/^[^[:space:]]+[[:space:]]+/, "", r)
        na++; ag[na] = glob_rx(g); ar[na] = r; next }
    BEGIN { pw = ENVIRON["KE_SWEEP_PW"]; if (length(pw) < 6) pw = "" }
    {
        f = $1; n = $2; t = $0; sub(/^[^\t]*\t[^\t]*\t/, "", t)
        if (f ~ /^private\// || f == "scripts/privacy-sweep.allow") next
        if (t ~ macre && !allowed(f, t)) flag("mac", f, n, t)
        u = t; gsub(/[0-9]+(\.[0-9]+)(\.[0-9]+)(\.[0-9]+)\/[0-9][0-9]?/, "", u)     # CIDR ranges are not hosts
        hit = 0
        while (match(u, lanre)) {
            ip = substr(u, RSTART, RLENGTH); gsub(/^[^0-9]+|[^0-9]+$/, "", ip)
            if (ip != ph) hit = 1
            u = substr(u, RSTART + RLENGTH)
        }
        if (hit && !allowed(f, t)) flag("lan-ip", f, n, t)
        lt = tolower(t)
        for (i = 1; i <= nn; i++) if (lt ~ nm[i]) { if (!allowed(f, t)) flag("name", f, n, t); break }
        if (pw != "" && index(t, pw)) flag("password", f, n, "(the admin password; line not shown)")
        if ((f ~ /\.md$/ || f == "(commit message)") && t ~ menre && !allowed(f, t)) flag("mention", f, n, t)
    }
    END { exit nf > 0 }' "$NAMES_FILE" "$ALLOW_FILE" "$SCAN")
RC=$?
unset PW
[[ -n $REPORT ]] && printf '%s\n' "$REPORT"
N=0; (( RC )) && N=$(grep -c '^FLAG ' <<<"$REPORT")

[[ $NAMES_FILE != /dev/null ]] || echo "note: no $NAMES, so host and device names were not checked"

if (( EXTRA_SCAN )); then
    SCANNER=${PRIVACY_SWEEP_SCANNER:-private/privacy-scan.sh}
    if [[ -x $SCANNER && $MODE == files ]]; then
        abs=()                                   # regular files only: --all also lists submodules
        for f in "${FILES[@]}"; do [[ $f == /* ]] || f=$ROOT/$f; [[ -f $f ]] && abs+=("$f"); done
        (( ${#abs[@]} == 0 )) || "$SCANNER" "${abs[@]}" || N=$((N + 1))
    elif [[ -x $SCANNER ]]; then
        echo "note: --scan reads whole files: use it with --files or --all"
    else
        echo "note: no executable $SCANNER, so the extra scan was skipped"
    fi
fi

if (( N )); then
    echo "privacy-sweep: $N finding(s). Fix them, or add a precise entry to $ALLOW for a public placeholder."
    exit 1
fi
echo "privacy-sweep: clean ($MODE)"
