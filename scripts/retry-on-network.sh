#!/usr/bin/env bash
# Run a command, and run it again after a wait if it failed for want of the
# network (#96).
#
# The 0.6.17 release failed because PyPI timed out once during the first-launch
# check, and a re-run passed. A blip on GitHub or PyPI says nothing about the
# release, so the steps that reach the network go through this: up to three
# more tries, 30, 60 and 120 seconds apart. Any other failure fails at once,
# because running a broken build again only makes the wait longer.
#
# Usage: scripts/retry-on-network.sh [--delays "30 60 120"] -- command [args...]
#        scripts/retry-on-network.sh --self-test
#
# RETRY_DELAYS in the environment does the same as --delays.
#
# The command's output goes to the console as it runs, and to a log this reads
# afterwards to decide whether the failure was the network. The command's own
# exit code is kept: the last attempt's, when every attempt failed.
set -uo pipefail

DEFAULT_DELAYS="30 60 120"

# What uv, pip, git, curl and the app's installer print when the network was
# the problem. Matched case-insensitively. The app's own list is
# PsyNeuLinkInstall.networkFailureMarkers; keep the two in step.
MARKERS=(
  "dns error"
  "failed to lookup address information"
  "client error (Connect)"
  "error sending request for url"
  "Failed to fetch:"
  "Network is unreachable"
  "operation timed out"
  "Connection timed out"
  "Connection reset by peer"
  "Could not resolve host"
  "Temporary failure in name resolution"
  "couldn't reach the internet"
  "The requested URL returned error: 50"
  "HTTP status server error (50"
  "TLS handshake timeout"
  "SSL_ERROR_SYSCALL"
  # npm, which builds the bundled PsyNeuView's page.
  "ETIMEDOUT"
  "ECONNRESET"
  "EAI_AGAIN"
)

# Whether the log at $1 shows a network failure.
is_network_failure() {
  local marker
  for marker in "${MARKERS[@]}"; do
    if grep -qiF -- "$marker" "$1"; then
      return 0
    fi
  done
  return 1
}

run_with_retries() {
  local log status attempt=1 delay
  local -a waits
  read -r -a waits <<<"${RETRY_DELAYS-$DEFAULT_DELAYS}"
  log="$(mktemp -t retry-on-network)"
  while true; do
    "$@" 2>&1 | tee "$log"
    status="${PIPESTATUS[0]}"
    if [ "$status" -eq 0 ]; then
      rm -f "$log"
      return 0
    fi
    if ! is_network_failure "$log"; then
      echo "retry-on-network: '$1' failed (exit $status), and not for want of the network — not retrying." >&2
      rm -f "$log"
      return "$status"
    fi
    if [ "$attempt" -gt "${#waits[@]}" ]; then
      echo "retry-on-network: '$1' failed for want of the network $attempt times — giving up." >&2
      rm -f "$log"
      return "$status"
    fi
    delay="${waits[$((attempt - 1))]}"
    # A notice in the job summary, so a release that passed on a later try
    # still says it met a blip.
    echo "::warning::'$1' failed for want of the network (attempt $attempt, exit $status); trying again in ${delay}s."
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

self_test() {
  local dir fails=0 out status
  dir="$(mktemp -d -t retry-on-network-test)"
  # shellcheck disable=SC2064
  trap "rm -rf '$dir'" RETURN

  expect() { # name, expected exit, actual exit
    if [ "$2" = "$3" ]; then
      echo "  ok   $1"
    else
      echo "  FAIL $1 (wanted exit $2, got $3)"
      fails=$((fails + 1))
    fi
  }

  # A command that fails for want of the network the first $1 times it runs,
  # then succeeds. It counts its runs in a file, since each is a new process.
  cat >"$dir/flaky" <<'SH'
#!/usr/bin/env bash
count_file="$2"
n=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$count_file"
if [ "$n" -le "$1" ]; then
  echo "error: Request failed after 3 retries in 131.1s"
  echo "  Caused by: error sending request for url (https://pypi.org/simple/leabra-psyneulink/)"
  echo "  Caused by: operation timed out"
  exit 1
fi
echo "installed"
SH
  chmod +x "$dir/flaky"

  echo "retry-on-network self-test:"

  RETRY_DELAYS="0 0 0" run_with_retries true >/dev/null 2>&1
  expect "a command that succeeds runs once" 0 $?

  rm -f "$dir/n"
  RETRY_DELAYS="0 0 0" run_with_retries "$dir/flaky" 2 "$dir/n" >/dev/null 2>&1
  status=$?
  expect "two network failures, then success" 0 "$status"
  expect "  ...in three runs" 3 "$(cat "$dir/n")"

  rm -f "$dir/n"
  RETRY_DELAYS="0 0" run_with_retries "$dir/flaky" 5 "$dir/n" >/dev/null 2>&1
  status=$?
  expect "gives up when the network never comes back" 1 "$status"
  expect "  ...after the first run and one per wait" 3 "$(cat "$dir/n")"

  rm -f "$dir/n"
  printf '#!/usr/bin/env bash\necho x >>"%s"\necho "error: No solution found when resolving dependencies"\nexit 3\n' \
    "$dir/n" >"$dir/broken"
  chmod +x "$dir/broken"
  RETRY_DELAYS="0 0 0" run_with_retries "$dir/broken" >/dev/null 2>&1
  status=$?
  expect "any other failure is not retried, and keeps its exit code" 3 "$status"
  expect "  ...so it runs once" 1 "$(wc -l <"$dir/n" | tr -d ' ')"

  printf 'Updating https://github.com/PrincetonUniversity/PsyNeuLink.git (devel)\nfatal: unable to access: Could not resolve host: github.com\n' >"$dir/git.log"
  is_network_failure "$dir/git.log"
  expect "a GitHub outage is the network" 0 $?

  printf "[installer] PsyNeuView couldn't reach the internet to download Python packages.\n" >"$dir/app.log"
  is_network_failure "$dir/app.log"
  expect "the app's own offline message is the network" 0 $?

  printf 'error: Failed to build psyneulink: setup.py returned non-zero exit status 1\n' >"$dir/build.log"
  is_network_failure "$dir/build.log"
  expect "a build error is not the network" 1 $?

  out="$(RETRY_DELAYS="0" run_with_retries "$dir/flaky" 1 "$dir/m" 2>&1)"
  case "$out" in
    *"::warning::"*"trying again in 0s"*) expect "a retry is announced as a warning" 0 0 ;;
    *) expect "a retry is announced as a warning" 0 1 ;;
  esac

  if [ "$fails" -ne 0 ]; then
    echo "retry-on-network self-test: $fails failed"
    return 1
  fi
  echo "retry-on-network self-test: all passed"
}

case "${1:-}" in
  --self-test)
    self_test
    exit $?
    ;;
  --delays)
    export RETRY_DELAYS="${2:?--delays needs a list of seconds}"
    shift 2
    ;;
esac
[ "${1:-}" = "--" ] && shift
[ "$#" -gt 0 ] || { echo "usage: $0 [--delays \"30 60 120\"] -- command [args...]" >&2; exit 2; }
run_with_retries "$@"
