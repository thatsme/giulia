#!/bin/sh
# Answers Git's questions for a user name and a password (GIT_ASKPASS), for
# the one host the token is meant for. Any other question, such as one for a
# host the server redirected to, gets no answer.
# Set for the one Git command by Giulia.Projects.Git.
case "$1" in
  "Username for '$GIULIA_GIT_SCHEME://$GIULIA_GIT_HOST': ")
    printf '%s\n' x-access-token ;;
  "Password for '$GIULIA_GIT_SCHEME://x-access-token@$GIULIA_GIT_HOST': ")
    printf '%s\n' "$GIULIA_GIT_TOKEN" ;;
  *)
    exit 1 ;;
esac
