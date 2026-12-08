#!/usr/bin/env bash
# Builds a release from the annotated vMAJOR.MINOR.PATCH tag at HEAD, so what
# ships is exactly what's tagged. Refuses a dirty tree (untracked files too).
# Clones the tag afresh, runs the gate there under the pinned Go, builds the
# static linux/amd64 and linux/arm64 binaries from a second fresh clone (never
# the working tree), checks what each binary says it was built from, builds
# them again from a third clone and requires the same bytes, and writes
# dist/<tag>/: the binaries, SHA256SUMS and optionally its signature. Then
# prints the gh command that publishes them. It never creates, moves or
# pushes a tag. Runs on Linux only, and says so if it isn't.
#
#   scripts/release.sh                     # gate, build, verify; print the gh command
#   scripts/release.sh --lab               # also run the scenario lab after the gate
#                                          # (sudo, about 13 minutes)
#   scripts/release.sh --publish ../notes.md
#                                          # then publish with gh, with those notes
#                                          # (outside the tree: it must be clean);
#                                          # refuses if the release exists or
#                                          # GitHub's tag isn't this very tag
#   SSTUI_RELEASE_GPG_KEY=<key id> scripts/release.sh
#                                          # also sign SHA256SUMS (SHA256SUMS.asc)
#   SSTUI_RELEASE_REPO=owner/repo scripts/release.sh --publish ../notes.md
#                                          # publish to another repository
set -euo pipefail

usage() {
	echo "usage: scripts/release.sh [--lab] [--publish NOTES_FILE]" >&2
	exit 2
}

lab='' publish='' notes=''
while [ $# -gt 0 ]; do
	case $1 in
	--lab) lab=1 ;;
	--publish)
		[ $# -ge 2 ] || usage
		publish=1
		# Resolved before the cd below, so a relative path means what it says.
		notes=$(realpath -e -- "$2") || { echo "no notes file $2" >&2; exit 2; }
		shift
		;;
	*) usage ;;
	esac
	shift
done

# A Linux host, on purpose: the script uses bash 4 arrays and GNU coreutils
# (realpath -e, sha256sum), and runs the binary built for this machine to
# check the version it prints. Refused up front rather than failing halfway.
[ "$(uname -s)" = Linux ] || { echo "release: runs on Linux only; this is $(uname -s)" >&2; exit 2; }
[ "${BASH_VERSINFO[0]}" -ge 4 ] || { echo "release: needs bash 4 or later; this is $BASH_VERSION" >&2; exit 2; }

cd "$(dirname "$0")/.."
root=$(pwd)

# The Go that builds releases, exactly. Bump deliberately, in a commit of its
# own: the binaries embed the standard library, so this picks the Go fixes a
# release carries, and verifying a release needs the same Go. It lives here,
# not as a go.mod toolchain line: that line is only a minimum (a newer local
# Go still builds), it would switch every contributor's go command to it, and
# go get rewrites it when a dependency wants a newer Go.
TOOLCHAIN=go1.27.5
REPO=${SSTUI_RELEASE_REPO:-filip-lebiecki/sstui}
ARCHES=(amd64 arm64)

step() { printf '\n== %s\n' "$*"; }
die() {
	printf 'release: %s\n' "$*" >&2
	exit 1
}

# Every go command below, the gate's included, runs the pinned Go and nothing
# but the source decides the build: no toolchain switching, no settings from
# `go env -w` (GOENV=off: empty variables don't override that file), no
# go.work above a temp dir, and none of these from the caller's environment.
# build() sets the target ones itself.
export GOTOOLCHAIN=$TOOLCHAIN GOENV=off GOWORK=off
unset GOFLAGS GOEXPERIMENT GOFIPS140 CGO_ENABLED GOOS GOARCH GOAMD64 GOARM64

# archlevel ARCH: the instruction-set level ARCH's binary targets, the
# baseline every CPU of that architecture runs. Go's default too; said
# explicitly, and checked in the binary.
archlevel() {
	case $1 in
	amd64) echo GOAMD64=v1 ;;
	arm64) echo GOARM64=v8.0 ;;
	*) die "no instruction-set level for $1" ;;
	esac
}

# clone DIR: a fresh clone of the tag. Never the working tree: a clone has
# only what's committed, and Go stamps it reliably (in a linked worktree
# under /tmp it silently skips VCS stamping, even with -buildvcs=true).
clone() {
	git clone --quiet --no-checkout "$root" "$1"
	git -C "$1" -c advice.detachedHead=false checkout --quiet "refs/tags/$tag"
	[ "$(git -C "$1" rev-parse HEAD)" = "$commit" ] || die "$tag moved while releasing"
}

# build SRC OUT: both binaries from the clone SRC into OUT, each with a build
# cache of its own, so nothing compiled earlier (by another Go, from other
# source) can end up in them, and the second build really rebuilds.
build() {
	local src=$1 out=$2 arch
	mkdir -p "$out"
	for arch in "${ARCHES[@]}"; do
		(cd "$src" && env GOCACHE="$out.cache/$arch" CGO_ENABLED=0 GOOS=linux GOARCH="$arch" "$(archlevel "$arch")" \
			go build -trimpath -ldflags "-s -w -X main.version=$tag" -o "$out/sstui-linux-$arch" .)
	done
}

# verify BIN ARCH: what BIN says it was built from must be exactly this
# release: the pinned Go (no GOEXPERIMENT suffix), the tag as the module
# version (a pseudo-version means it was built before tagging), the tag's
# commit and its time, a clean tree, and the settings build() uses; nothing
# more (no -tags, -race, GOEXPERIMENT...). The dep lines are left out: go.sum,
# in the tag, decides them. So is DefaultGODEBUG, which go.mod's go line does.
verify() {
	local bin=$1 arch=$2 want got
	want=$(
		echo "$TOOLCHAIN"
		printf '\tpath\t%s\n' "$module"
		printf '\tmod\t%s\t%s\t\n' "$module" "$tag"
		printf '\tbuild\t%s\n' -buildmode=exe -compiler=gc -trimpath=true CGO_ENABLED=0 \
			"GOARCH=$arch" GOOS=linux "$(archlevel "$arch")" \
			vcs=git "vcs.revision=$commit" "vcs.time=$vcstime" vcs.modified=false
	)
	got=$(go version -m "$bin" | sed '1s/^.*: //; /^\tdep\t/d; /^\tbuild\tDefaultGODEBUG=/d')
	if [ "$got" != "$want" ]; then
		diff -u --label "expected" --label "${bin##*/}" <(echo "$want") <(echo "$got") >&2 || true
		die "${bin##*/} isn't built from $tag as expected (above)"
	fi
	echo "${bin##*/}: $TOOLCHAIN, $module $tag, ${commit:0:12}, vcs.modified=false, $(archlevel "$arch")"
}

# publishable: GitHub has no release for the tag yet, drafts included (a
# release is never re-published), and GitHub's tag is this very tag object
# (pushed, and not moved since). Any doubt (gh failing) refuses.
publishable() {
	local releases remote
	releases=$(gh release list --repo "$REPO" --limit 1000 --json tagName --jq '.[].tagName') ||
		die "can't list $REPO's releases (gh auth status?)"
	if grep -qxF -- "$tag" <<<"$releases"; then
		die "$REPO already has a release for $tag; a published release is never replaced and its tag never moved: tag a new version"
	fi
	remote=$(gh api "repos/$REPO/git/ref/tags/$tag" --jq .object.sha) ||
		die "$tag isn't on GitHub ($REPO): push it first (git push <remote> $tag)"
	[ "$remote" = "$tagobj" ] ||
		die "GitHub's $tag is $remote, not this tag ($tagobj): it differs from the one here; tag a new version"
}

step "release tag"
# Untracked files said explicitly: status.showUntrackedFiles=no would hide them.
if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
	git status --short --untracked-files=normal >&2
	die "the working tree isn't clean (above): commit, stash or remove it first"
fi
mapfile -t tags < <(git tag --points-at HEAD | grep -E '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || true)
case ${#tags[@]} in
0)
	others=$(git tag --points-at HEAD | paste -sd ' ' -)
	die "HEAD ($(git rev-parse --short HEAD)) has no vMAJOR.MINOR.PATCH tag${others:+ (only: $others)}: tag it with git tag -a vX.Y.Z -m vX.Y.Z"
	;;
1) tag=${tags[0]} ;;
*) die "HEAD has more than one release tag (${tags[*]}): delete the wrong one" ;;
esac
# Annotated, so the tag records who tagged what, and when.
[ "$(git cat-file -t "refs/tags/$tag")" = tag ] ||
	die "$tag is a lightweight tag; releases need an annotated one (git tag -a)"
tagobj=$(git rev-parse "refs/tags/$tag")
commit=$(git rev-parse "$tag^{commit}")
# Go stamps the commit time as vcs.time, in UTC.
vcstime=$(TZ=UTC0 git log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ "$commit")
module=$(sed -n 's/^module[[:space:]]*//p' go.mod)
echo "$tag ($commit), annotated"

step toolchain
[ "$(go env GOVERSION)" = "$TOOLCHAIN" ] ||
	die "go runs $(go env GOVERSION), not $TOOLCHAIN (GOTOOLCHAIN=$GOTOOLCHAIN)"
go version
if [ -n "${SSTUI_RELEASE_GPG_KEY:-}" ]; then
	# Before the build, not after it: a missing key or card fails in seconds.
	gpg --list-secret-keys -- "$SSTUI_RELEASE_GPG_KEY" >/dev/null ||
		die "no secret key $SSTUI_RELEASE_GPG_KEY to sign with"
	echo "signing with $SSTUI_RELEASE_GPG_KEY"
fi
if [ -n "$publish" ]; then
	command -v gh >/dev/null || die "--publish needs gh"
	step "GitHub ($REPO): no release for $tag yet, and the tag pushed as is"
	publishable
	echo ok
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/sstui-release.XXXXXX")
trap 'rm -rf "$work"' EXIT

step "gate: scripts/check.sh at $tag"
clone "$work/gate"
SSTUI_CHECK_FLOOR=1 "$work/gate/scripts/check.sh"
if [ -n "$lab" ]; then
	step "scenario lab: scripts/lab.sh at $tag"
	"$work/gate/scripts/lab.sh"
fi

# Two clones at different paths, two cold caches: the second build checks
# the first is reproducible, which is what lets anyone verify a release.
step "build $tag twice, from two fresh clones"
for n in 1 2; do
	clone "$work/src$n"
	build "$work/src$n" "$work/out$n"
done

step "what each binary says it was built from"
for arch in "${ARCHES[@]}"; do
	verify "$work/out1/sstui-linux-$arch" "$arch"
done
# -trimpath keeps -ldflags out of the build info, so run the binary this
# machine can: a -X naming a variable that no longer exists is silently
# ignored, and the binary would say "dev".
hostbin=$work/out1/sstui-$(go env GOHOSTOS)-$(go env GOHOSTARCH)
if [ -x "$hostbin" ]; then
	v=$("$hostbin" --version)
	[ "$v" = "sstui $tag" ] || die "${hostbin##*/} --version says \"$v\", not \"sstui $tag\""
	echo "${hostbin##*/} --version: $v"
else
	echo "can't run either binary on $(go env GOHOSTOS)/$(go env GOHOSTARCH): main.version unchecked"
fi

step "reproducible: both clones built the same bytes"
for arch in "${ARCHES[@]}"; do
	a=$(sha256sum <"$work/out1/sstui-linux-$arch" | cut -d' ' -f1)
	b=$(sha256sum <"$work/out2/sstui-linux-$arch" | cut -d' ' -f1)
	[ "$a" = "$b" ] || die "sstui-linux-$arch differs between two builds of $tag ($a, $b): not reproducible"
	echo "sstui-linux-$arch $a"
done

step SHA256SUMS
out=$work/out1
assets=("${ARCHES[@]/#/sstui-linux-}")
(cd "$out" && sha256sum "${assets[@]}" >SHA256SUMS)
cat "$out/SHA256SUMS"
assets+=(SHA256SUMS)
if [ -n "${SSTUI_RELEASE_GPG_KEY:-}" ]; then
	gpg --local-user "$SSTUI_RELEASE_GPG_KEY" --armor --detach-sign --output "$out/SHA256SUMS.asc" "$out/SHA256SUMS"
	gpg --verify "$out/SHA256SUMS.asc" "$out/SHA256SUMS"
	assets+=(SHA256SUMS.asc)
fi

dist=dist/$tag
rm -rf "$dist"
mkdir -p "$dist"
for f in "${assets[@]}"; do
	mv "$out/$f" "$dist/"
done
paths=("${assets[@]/#/$root/$dist/}")
printf '\nwrote %s: %s\n' "$dist" "${assets[*]}"

if [ -z "$publish" ]; then
	step publish
	echo "Push the tag, then publish (or rerun with --publish NOTES_FILE):"
	echo "  git push <remote> $tag"
	printf '  %s\n' "$(printf '%q ' gh release create "$tag" --repo "$REPO" --verify-tag --title "$tag" --notes-file NOTES.md "${paths[@]}")"
	exit 0
fi

step "publish $tag to $REPO"
publishable # again: the build took a while
gh release create "$tag" --repo "$REPO" --verify-tag --title "$tag" --notes-file "$notes" "${paths[@]}"
