#!/bin/sh
# Puts merge request $2 into checkout $1: its files as of commit $3 staged on
# $4, the commit it left its target at. Tern's Review then shows just its changes.
set -e
cd "$1"
shown=$(git rev-parse -q --verify refs/gitlab/shown || true)
base=$(git rev-parse -q --verify refs/gitlab/base || true)
was=$(git rev-parse HEAD)
if [ -n "$shown" ] && [ "$was" != "$base" ]; then
	echo "$1 has commits of its own. Remove it in Checkouts to review again." >&2
	exit 1
fi
[ "$shown" = "$3" ] && [ "$base" = "$4" ] && exit 0
git fetch -q --no-tags origin "refs/merge-requests/$2/head"
[ -z "$shown" ] || git reset -q --soft "$shown"
if ! git checkout -q --detach "$3"; then
	git reset -q --soft "$was"
	exit 1
fi
git reset -q --soft "$4"
git update-ref refs/gitlab/shown "$3"
git update-ref refs/gitlab/base "$4"
