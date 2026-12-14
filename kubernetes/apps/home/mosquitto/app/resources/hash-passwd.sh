#!/bin/sh
# Sourced by both the init-passwd init container and the hasher sidecar, so the
# two cannot drift apart again (the init copy had already lost the acl.conf step).
#
# hash_passwd turns the plaintext passwd.conf from the mosquitto-secret (OpenBao
# key `mosquitto`, hand-edited) into the hashed file the broker reads, and on any
# failure leaves the previous /mosquitto/config/passwd.conf untouched and returns 1.
#
# Why: `mosquitto_passwd -U` rejects blank, whitespace-only and `#` comment lines
# ("Error: Corrupt password file at line N", exit 1) and then hashes NOTHING:
# every line stays plaintext. The old scripts ran it with `|| true`, copied the
# plaintext file into place and SIGHUPed the broker, which then refused every
# client. On 2026-12-14 one blank line in the secret locked out all 124 clients
# for 25 minutes (14:19:47-14:44:50 CST). Verified against eclipse-mosquitto
# 2.0.23: CRLF endings and a missing final newline hash fine; the three line
# shapes above do not.
#
# The markers MOSQUITTO_PASSWD_REJECTED and MOSQUITTO_PASSWD_APPLIED are matched
# by the vlogs rule MosquittoPasswdRejected (observability/vmalert): it fires
# while the newer of the two is a rejection. Keep the strings in step.
#
# HASH_LOG_TAG names the caller in log lines (init-passwd sets it; default hasher).

hash_passwd() {
  src=/mosquitto/config-src/passwd.conf
  # Built in the destination directory so the final mv is a same-filesystem
  # rename: the broker never sees a half-written file.
  new=/mosquitto/config/.passwd.new

  tag="[${HASH_LOG_TAG:-hasher}]"
  # Drop CR, blank, whitespace-only and comment lines; mosquitto_passwd would
  # reject all but the first. Strip leading whitespace too: "  alice:pw" hashes
  # as user "  alice", passes every check below and then cannot log in.
  # Trailing whitespace stays, because it is part of the password. `|| true`:
  # grep exits 1 when nothing survives, and the empty-output check below
  # handles that case with a clear message.
  tr -d '\r' < "$src" | sed 's/^[[:space:]]*//' | grep -Ev '^(#|$)' > "$new" || true
  chmod 600 "$new"

  if ! mosquitto_passwd -U "$new"; then
    echo "$tag MOSQUITTO_PASSWD_REJECTED: mosquitto_passwd -U failed; keeping the previous passwd.conf"
    rm -f "$new"
    return 1
  fi
  # Belt and braces: exit 0 is not proof. Every line must now be user:$6$/$7$hash,
  # and an empty file would lock everyone out just as surely.
  if [ ! -s "$new" ] || grep -Evq '^[^:]+:\$[67]\$' "$new"; then
    echo "$tag MOSQUITTO_PASSWD_REJECTED: output empty or not fully hashed; keeping the previous passwd.conf"
    rm -f "$new"
    return 1
  fi
  # mv installs a new file owned by the caller, where the old cp kept the existing
  # one. That is safe only while every container runs as the same uid (1000, the
  # pod securityContext): give init-passwd or the hasher another runAsUser and
  # the broker can no longer read this mode-600 file.
  mv "$new" /mosquitto/config/passwd.conf
  echo "$tag MOSQUITTO_PASSWD_APPLIED: $(wc -l < /mosquitto/config/passwd.conf) users hashed"
}
