#!/bin/sh
# Hidden Ink guard. Exits fast unless the tool call mentions a .docx or .pdf file, or uses a wildcard
# (such as `cat inbox/*`) that could reach one without naming it.
input=$(cat)
printf '%s' "$input" | grep -qiE '\.(docx|pdf)|[*?]' || exit 0

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

if [ -n "$HIDDENINK_PYTHON" ]; then
  printf '%s' "$input" | "$HIDDENINK_PYTHON" -m hiddenink.cli guard
  exit 0
fi

uv_bin=$(command -v uv 2>/dev/null)
[ -z "$uv_bin" ] && [ -x "$HOME/.local/bin/uv" ] && uv_bin="$HOME/.local/bin/uv"
[ -z "$uv_bin" ] && [ -x "$HOME/.cargo/bin/uv" ] && uv_bin="$HOME/.cargo/bin/uv"
if [ -z "$uv_bin" ]; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"Hidden Ink could not check this file for hidden text because uv is not installed (install it with: curl -LsSf https://astral.sh/uv/install.sh | sh). Allow it only if you trust the file."}}'
  exit 0
fi

# First use: uv downloads Python and the libraries (about 2 minutes on a new computer), longer than
# Claude Code waits for a hook. Set up in the background and block documents until it is done, so no
# file is read unchecked.
ready="$root/.venv/.hiddenink-ready"
lock="$root/.setup-lock"
if [ ! -f "$ready" ]; then
  [ -d "$lock" ] && [ -n "$(find "$lock" -maxdepth 0 -mmin +10 2>/dev/null)" ] && rmdir "$lock" 2>/dev/null
  if mkdir "$lock" 2>/dev/null; then
    nohup sh -c '"$1" sync --locked --compile-bytecode --quiet --project "$2" && "$1" run --locked --quiet --project "$2" python -c "import hiddenink.scan, hiddenink.checks.docx, hiddenink.checks.pdf, hiddenink.guard" && mkdir -p "${3%/*}" && touch "$3"; rmdir "$4"' sh \
      "$uv_bin" "$root" "$ready" "$lock" >/dev/null 2>&1 &
  fi
  waited=0
  while [ ! -f "$ready" ] && [ "$waited" -lt "${HIDDENINK_SETUP_WAIT:-20}" ]; do sleep 1; waited=$((waited + 1)); done
  if [ ! -f "$ready" ]; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Hidden Ink is finishing its one-time setup, which takes about 2 minutes the first time. Until then it cannot check this file for hidden text, so it stopped this read. Tell the user, wait a minute, and try again."}}'
    exit 0
  fi
fi

out=$(printf '%s' "$input" | "$uv_bin" run --locked --quiet --project "$root" hiddenink guard)
status=$?
if [ "$status" -ne 0 ]; then
  # The scanner could not run: let the person decide rather than letting the file through unchecked
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"Hidden Ink could not run its check on this document, so it could not look for hidden text. Allow it only if you trust the file."}}'
  exit 0
fi
[ -n "$out" ] && printf '%s\n' "$out"
exit 0
