#!/bin/bash
# PostToolUse — repetition detector.
#
# Reduces each Bash command to a "shape", counts how often that shape has run on this
# machine, and adds a note once when it crosses the threshold. Implements the
# script-first rule: if you have done it twice, script it.
#
# Two things are derived from a command, and the command itself is never stored:
#   - a FINGERPRINT: twelve hex digits of a hash of the simplified command (command
#     words, flag names, placeholders). It is what repeats are counted by.
#   - a LABEL, the only text written to disk: the command words and subcommands that
#     appear in hooks/shape-words.txt, with "_" for every other command word. A word
#     that is not in that file cannot be written, whatever the command looked like and
#     whatever the scanner below made of it. That check sits at the one place the label
#     is built (lab_emit), so a mistake in the scanner can change how commands are
#     grouped but not what is stored.
#
# Costs nothing in context until it fires, and normally fires twice per shape (again
# only if the log was trimmed in between).
#
# Tune with: COST_ROUTING_SHAPE_AT, COST_ROUTING_SHAPE_AGAIN, COST_ROUTING_SHAPE_LOG, COST_ROUTING_SHAPE_OFF
set -uo pipefail
umask 077

[ -n "${COST_ROUTING_SHAPE_OFF:-}" ] && exit 0

AT=${COST_ROUTING_SHAPE_AT:-3}
AGAIN=${COST_ROUTING_SHAPE_AGAIN:-10}
DATA=${COST_ROUTING_DATA:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cost-routing}
# A new file name: earlier versions wrote more than a label to shapes.tsv.
LOG=${COST_ROUTING_SHAPE_LOG:-$DATA/telemetry/shapes-v2.tsv}
MAXLINES=${COST_ROUTING_SHAPE_MAXLINES:-20000}

IN=$(cat)
TOOL=$(printf '%s' "$IN" | jq -r '.tool_name // empty' 2>/dev/null) || exit 0
[ "$TOOL" = "Bash" ] || exit 0
CMD=$(printf '%s' "$IN" | jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -z "$CMD" ] && exit 0
case "$AT" in ''|*[!0-9]*) AT=3 ;; esac
case "$AGAIN" in ''|*[!0-9]*) AGAIN=10 ;; esac
case "$MAXLINES" in ''|*[!0-9]*) MAXLINES=20000 ;; esac
[ "${#AT}" -gt 9 ] && AT=3; [ "${#AGAIN}" -gt 9 ] && AGAIN=10; [ "${#MAXLINES}" -gt 9 ] && MAXLINES=20000
AT=$((10#$AT)); AGAIN=$((10#$AGAIN)); MAXLINES=$((10#$MAXLINES))   # a leading 0 is not octal

# Blank lines and comment lines before the command are not the command.
NL='
'
while :; do
  FIRST=${CMD%%"$NL"*}
  [ "$FIRST" = "$CMD" ] && break
  case "$FIRST" in *[![:space:]]*) [[ "$FIRST" =~ ^[[:space:]]*# ]] || break ;; esac
  CMD=${CMD#*"$NL"}
done

# Already scripted, or one of ours: there is nothing left to suggest.
case "$CMD" in
  *.claude/scripts/*|*ctx-usage*) exit 0 ;;
esac

# The command is read by a small shell-aware scanner, not by pattern replacement:
#   - quoted text ('..', "..", with escapes), $(..), `..` and <(..) are skipped as
#     units, wherever they end ($'..' included), and a word that contains any of them
#     is a value
#   - an unclosed quote or substitution drops the rest of the command
#   - scanning stops at the first unquoted newline, at a comment, and at a
#     here-document or here-string marker
#   - a redirection and its target are dropped
# The simplified command, which is hashed for the fingerprint and never written, keeps:
#   - the command word of each command (its base name, if it looks like a name)
#   - NAME= for an assignment placed before the command word
#   - one subcommand, for well-known tools, if it is in shape-words.txt
#   - --long-flag names, and the first letter of a -short flag
# Every other word becomes the placeholder A.
WORDS="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/shape-words.txt"
# The whole command is capped, not each line; what is past the cap is not read.
# Bytes, not characters: the cap may cut a character in half, which must not matter.
PAIR=$(printf '%s' "$CMD" | LC_ALL=C head -c 4000 | LC_ALL=C awk -v words="$WORDS" '
  function flush() {
    if (!has) return
    if (skipnext) skipnext = 0
    else { nt++; tw[nt] = w; tp[nt] = plain; tk[nt] = "w" }
    has = 0; w = ""; plain = 1
  }
  function op(x) { flush(); nt++; tw[nt] = x; tk[nt] = "o" }
  # Each skipper returns the index of the closing character, or n + 1 if unclosed.
  function skip_sq(i,   k) { k = index(substr(s, i + 1), "\047"); return k ? i + k : n + 1 }
  function skip_ansi(i,   j, ch) {   # $\047..\047 : a backslash escapes the next character
    for (j = i + 1; j <= n; j++) { ch = substr(s, j, 1); if (ch == "\\") j++; else if (ch == "\047") return j }
    return n + 1
  }
  function skip_bt(i,   j, ch) {
    for (j = i + 1; j <= n; j++) { ch = substr(s, j, 1); if (ch == "\\") j++; else if (ch == "`") return j }
    return n + 1
  }
  function skip_dq(i,   j, ch) {
    for (j = i + 1; j <= n; j++) {
      ch = substr(s, j, 1)
      if (ch == "\\") j++
      else if (ch == "\"") return j
      else if (ch == "`") j = skip_bt(j)
      else if (ch == "$" && substr(s, j + 1, 1) == "(") j = skip_par(j + 1)
    }
    return n + 1
  }
  function skip_par(i,   j, ch) {   # i is at the opening parenthesis
    for (j = i + 1; j <= n; j++) {
      ch = substr(s, j, 1)
      if (ch == "\\") j++
      else if (ch == ")") return j
      else if (ch == "(") j = skip_par(j)
      else if (ch == "$" && substr(s, j + 1, 1) == "\047") j = skip_ansi(j + 1)
      else if (ch == "\047") j = skip_sq(j)
      else if (ch == "\"") j = skip_dq(j)
      else if (ch == "`") j = skip_bt(j)
    }
    return n + 1
  }
  function emit(x) { if (x == "A" && last == "A") return
                     out = out (out == "" ? "" : " ") x; last = x }
  # The only way text reaches the label. Anything not in the word file becomes "_".
  function lab_emit(x) {
    if (!(x in progs) && !(x in subs) && x !~ /^[;|&]+$/) x = "_"
    if (x == "_" && lablast == "_") return
    if (length(lab) + length(x) > 160) return
    lab = lab (lab == "" ? "" : " ") x; lablast = x
  }
  BEGIN {
    while ((getline line < words) > 0) {
      m = split(line, a, /[ \t]+/)
      if (a[1] == "p") for (i = 2; i <= m; i++) progs[a[i]] = 1
      if (a[1] == "s") for (i = 2; i <= m; i++) subs[a[i]] = 1
    }
    close(words)
    m = split("git gh npm npx yarn pnpm docker kubectl cargo go brew pip pip3 make terraform aws gcloud az claude bundle pod adb flutter dart swift mvn dotnet helm apt apt-get systemctl gradle gradlew", a, " ")
    for (i = 1; i <= m; i++) has_sub[a[i]] = 1
  }
  { s = s (NR > 1 ? "\n" : "") $0 }
  END {
    n = length(s); plain = 1
    for (i = 1; i <= n; i++) {
      c = substr(s, i, 1); d = substr(s, i + 1, 1)
      if (c == "\\") { if (d == "\n") { i++; continue }; has = 1; plain = 0; i++ }
      else if (c == "\047") { has = 1; plain = 0; i = skip_sq(i) }
      else if (c == "\"") { has = 1; plain = 0; i = skip_dq(i) }
      else if (c == "`") { has = 1; plain = 0; i = skip_bt(i) }
      else if (c == "$") { has = 1; plain = 0
                           if (d == "(") i = skip_par(i + 1); else if (d == "\047") i = skip_ansi(i + 1) }
      else if (c == " " || c == "\t") flush()
      else if (c == "\n") break
      else if (c == "#" && !has) break
      else if ((c == "<" || c == ">") && d == "(") { has = 1; plain = 0; i = skip_par(i + 1) }
      else if (c == "<" && d == "<") break
      else if (c == "<" || c == ">" || (c == "&" && d == ">")) {
        if (has && plain && w ~ /^[0-9]+$/) { has = 0; w = "" } else flush()
        while (i < n && substr(s, i + 1, 1) ~ /[>&]/) i++
        skipnext = 1
      }
      else if (c == ";" || c == "|" || c == "&") {
        x = c; while (i < n && substr(s, i + 1, 1) ~ /[;|&]/) { i++; x = x substr(s, i, 1) }
        op(x)
      }
      else if (c == "(" || c == ")") op("")
      else { has = 1; if (plain) w = w c }
    }
    if (i <= n + 1) flush()       # an unclosed quote or substitution: the open word is dropped

    pos = 0; prog = ""
    for (k = 1; k <= nt; k++) {
      x = tw[k]
      if (tk[k] == "o") { if (x != "") { emit(x); lab_emit(x) }; pos = 0; prog = ""; continue }
      if (pos == 0 && x ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
        sub(/=.*/, "", x); emit(length(x) <= 30 ? x "=A" : "A"); continue
      }
      if (!tp[k]) {               # part of the word was quoted or substituted
        if (pos == 0) { pos = 1; emit("A"); lab_emit("_"); continue }
        if (x ~ /^--[A-Za-z][A-Za-z0-9-]*=/ && length(x) <= 42) { sub(/=.*/, "=A", x); emit(x) }
        else if (x ~ /^-[A-Za-z]/) emit(substr(x, 1, 2) "A")
        else emit("A")
        continue
      }
      pos++
      if (pos == 1) {
        sub(/^.*\//, "", x)
        if (x ~ /^[A-Za-z0-9_.+-]+$/ && length(x) <= 30) { prog = x; emit(x) } else emit("A")
        lab_emit(x)
        continue
      }
      if (x == "--") emit(x)
      else if (x ~ /^--[A-Za-z][A-Za-z0-9-]*$/ && length(x) <= 32) emit(x)
      else if (x ~ /^--[A-Za-z][A-Za-z0-9-]*=/ && length(x) - length(substr(x, index(x, "="))) <= 32) { sub(/=.*/, "=A", x); emit(x) }
      else if (x ~ /^-[0-9]+$/) emit("-N")
      else if (x ~ /^-[A-Za-z]$/) emit(x)
      else if (x ~ /^-[A-Za-z]/) emit(substr(x, 1, 2) "A")
      else if (pos == 2 && (prog in has_sub) && (x in subs)) { emit(x); lab_emit(x) }
      else emit("A")
    }
    print out
    print lab
  }')
SHAPE=$(printf '%s\n' "$PAIR" | sed -n '1p')
LABEL=$(printf '%s\n' "$PAIR" | sed -n '2p')
[ -n "$LABEL" ] || LABEL=_
# For tests and for looking at how a command is simplified. Nothing is stored.
if [ -n "${COST_ROUTING_SHAPE_PRINT:-}" ]; then printf '%s\n' "$SHAPE"; exit 0; fi

[ -z "$SHAPE" ] && exit 0

# Not worth scripting: navigation, printing, and anything too small to have a body.
HEAD=${SHAPE%% *}
case "$HEAD" in
  cd|ls|pwd|echo|clear|which|command|true|false|exit|printf|wc|file|date|whoami) exit 0 ;;
esac
[ "${#SHAPE}" -lt 8 ] && exit 0
case "$SHAPE" in *' '*) ;; *) exit 0 ;; esac   # single token, nothing to script

if command -v shasum >/dev/null 2>&1; then HASH=$(printf '%s' "$SHAPE" | shasum -a 256 2>/dev/null | cut -c1-12)
elif command -v sha256sum >/dev/null 2>&1; then HASH=$(printf '%s' "$SHAPE" | sha256sum 2>/dev/null | cut -c1-12)
else HASH=$(printf '%s' "$SHAPE" | cksum 2>/dev/null | awk '{ printf "%012d", $1 }'); fi
case "$HASH" in *[!0-9a-f]*) HASH="" ;; esac
[ -z "$HASH" ] && exit 0

mkdir -p "$(dirname "$LOG")" 2>/dev/null || exit 0
# Adding the line and counting happen under a lock, so that the same command run
# several times at once is counted 1, 2, 3 and not 3, 3, 3.
LK="$LOG.lock"; GOT=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if ( set -o noclobber; : > "$LK" ) 2>/dev/null; then GOT=1; break; fi
  sleep 0.05
done
[ "$GOT" = 1 ] || find "$LK" -maxdepth 0 -type f -mmin +1 -delete 2>/dev/null
printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$HASH" "$LABEL" >> "$LOG" 2>/dev/null || { [ "$GOT" = 1 ] && rm -f "$LK"; exit 0; }
chmod 600 "$LOG" 2>/dev/null

N=$(cut -f2 "$LOG" 2>/dev/null | grep -cx -- "$HASH" 2>/dev/null) || N=0

# Keep the ledger bounded. Done after counting, so a rotation never inflates a count.
LINES=$(wc -l < "$LOG" 2>/dev/null || echo 0)
if [ "$LINES" -gt "$MAXLINES" ] 2>/dev/null; then
  tail -n "$((MAXLINES / 2))" "$LOG" > "$LOG.rot" 2>/dev/null && mv "$LOG.rot" "$LOG" 2>/dev/null
fi

[ "$GOT" = 1 ] && rm -f "$LK" 2>/dev/null

if [ "$N" -eq "$AT" ] || [ "$N" -eq "$AGAIN" ]; then
  jq -cn --arg s "$LABEL" --arg h "$HASH" --arg n "$N" \
    '{hookSpecificOutput:{hookEventName:"PostToolUse",
      additionalContext:("SCRIPT CANDIDATE — the command you just ran has the same shape as " + $n
        + " runs on this machine (" + $s + ", fingerprint " + $h + ")"
        + " — if it is deterministic and you are only plumbing (fetch, transform, filter, render), move it into the project .claude/scripts/, and have it write a file and print a path rather than a body. If the judgement differs every run, ignore this: it fires at most twice per shape.")}}'
fi

exit 0
