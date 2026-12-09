#!/usr/bin/env bash
# Checks to run before committing: formatting, go.mod tidiness, vet,
# staticcheck, known vulnerabilities, and the tests with the race detector.
# The scenario lab (scripts/lab.sh, needs root) is vetted here but not run.
# Stops at the first failure. Needs the Go toolchain and network access:
# staticcheck and govulncheck are fetched at the pinned versions and cached,
# but go run and go install still ask the module proxy about a tool's
# package path on every run. govulncheck also fetches its vulnerability
# database each run; if that can't be reached, the step is skipped with a
# warning, repeated on the last line, instead of failing the gate.
#
# SSTUI_CHECK_FLOOR=1 also runs the tests on the oldest Go that go.mod
# promises to build with (its go line), downloaded once: go vet already
# flags newer library calls, this proves the rest.
#
#   scripts/check.sh
#   SSTUI_CHECK_FLOOR=1 scripts/check.sh
set -euo pipefail
cd "$(dirname "$0")/.."
# Every go command, including the ones staticcheck and govulncheck start
# themselves, runs the toolchain selected here (GOTOOLCHAIN, go.mod):
# govulncheck fails when it's built by one Go and loads packages with another.
PATH="$(go env GOROOT)/bin:$PATH"

# Bump deliberately: a new staticcheck release can add checks.
STATICCHECK=honnef.co/go/tools/cmd/staticcheck@v0.8.2
# Bump deliberately too; it needs Go 1.26 to run (as staticcheck does).
GOVULNCHECK=golang.org/x/vuln/cmd/govulncheck@v1.10.0
vuln_skipped=

step() { printf '\n== %s\n' "$*"; }

step gofmt
unformatted=$(gofmt -l .) || { echo "gofmt couldn't parse a file (syntax error above)"; exit 1; }
if [ -n "$unformatted" ]; then
	printf 'not gofmt-ed (run gofmt -w):\n%s\n' "$unformatted"
	exit 1
fi

step "go mod tidy"
if ! go mod tidy -diff; then
	echo "go.mod/go.sum are not tidy (run go mod tidy)"
	exit 1
fi

step "go vet"
go vet ./...
go vet -tags lab ./lab/ # the scenario lab only builds with its tag

step staticcheck
go run "$STATICCHECK" ./...
go run "$STATICCHECK" -tags lab ./lab/

step govulncheck
# Only vulnerabilities in code sstui calls fail the gate. govulncheck exits
# 3 for those and 1 when it can't run (no network for its database); go run
# would turn both into 1, so the binary runs itself.
tools=$(mktemp -d)
trap 'rm -rf "$tools"' EXIT
GOBIN=$tools go install "$GOVULNCHECK"
status=0
"$tools/govulncheck" ./... || status=$?
case $status in
0) ;;
3) exit 1 ;; # the vulnerabilities are listed above
*)
	vuln_skipped=" (but vulnerabilities NOT checked: govulncheck couldn't run, offline?)"
	echo "govulncheck couldn't run (exit $status); vulnerabilities NOT checked" >&2
	;;
esac

step "go test -race"
# The race detector needs cgo (and a C compiler), even where releases are
# built with CGO_ENABLED=0.
CGO_ENABLED=1 go test -race ./...

if [ -n "${SSTUI_CHECK_FLOOR:-}" ]; then
	floor=$(go list -m -f '{{.GoVersion}}')
	step "go test on the floor, go$floor"
	GOTOOLCHAIN=go$floor go test ./...
fi

printf '\nall checks passed%s\n' "$vuln_skipped"
