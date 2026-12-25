#!/bin/sh
# Signs glab in to the GitLab host $1, whose web address is $2, with a personal
# access token. The token is typed here, not in the plugin, and glab keeps it in
# the keychain.

host=$1
PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
trap 'stty echo 2>/dev/null' EXIT
trap 'exit 130' INT TERM

fail() {
	printf '\n%s\nPress Return to close. ' "$1"
	read -r _
	exit 1
}

if ! command -v glab >/dev/null; then
	command -v brew >/dev/null || fail "glab is not installed: https://gitlab.com/gitlab-org/cli#installation"
	printf 'glab is not installed. Install it with Homebrew? [Y/n] '
	read -r answer || exit 1
	case $answer in [Nn]*) exit 1 ;; esac
	brew install glab || fail "Homebrew could not install glab."
fi

page="$2-/user_settings/personal_access_tokens?name=Tern%20on%20$(hostname -s)&scopes=api,write_repository"
printf 'Create a token on the page that opens in your browser, then paste it here.\n%s\n' "$page"
open "$page"

while :; do
	printf '\nToken (hidden, empty to cancel): '
	stty -echo
	IFS= read -r token || token=
	stty echo
	printf '\n'
	[ -n "$token" ] || exit 1
	# Tried before it is stored: a wrong one must not replace a login that works.
	if answer=$(GITLAB_HOST=$host GITLAB_TOKEN=$token glab api user --hostname "$host" 2>&1); then
		break
	fi
	case $answer in
	*401*) echo "$host does not accept this token." ;;
	*) printf '%s\n' "$answer" ;;
	esac
done

printf '%s\n' "$token" | glab auth login --hostname "$host" --stdin || fail "glab could not store the token."
