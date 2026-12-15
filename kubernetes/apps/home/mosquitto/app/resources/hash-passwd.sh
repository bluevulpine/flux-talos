#!/bin/sh
# Sourced by both the init-passwd init container and the hasher sidecar, so the
# two cannot drift apart again (the init copy had already lost the acl.conf step,
# which made the broker exit 13 on every pod start). hash_passwd, copy_config
# and restore_lastgood below are everything both containers do to the config.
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
# The generated ConfigMap has Flux substitution disabled, or ${...} below would be
# expanded at build time.
#
# Last good file: /mosquitto/config is an emptyDir, so the file hash_passwd keeps
# on a rejection is gone at the next pod restart (a drain, a Talos upgrade, a Pi
# reboot), and init-passwd would then find only the bad secret: a delayed outage.
# Every successful hash is therefore also saved to the data PVC, and init-passwd
# starts from that copy when the secret is rejected. The cost, accepted
# 2026-12-14: $7$ hashes on the PVC and so in its kopiur backups, and a user
# removed or rotated in the bad secret keeps working until it is fixed (the
# alert fires throughout).
LASTGOOD=/mosquitto/data/.passwd.lastgood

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
  # Checked explicitly: both callers use `if`, which turns set -e off in here, so
  # a failed mv would otherwise go on to log APPLIED.
  if ! mv "$new" /mosquitto/config/passwd.conf; then
    echo "$tag MOSQUITTO_PASSWD_REJECTED: could not install the hashed file; keeping the previous passwd.conf"
    rm -f "$new"
    return 1
  fi
  echo "$tag MOSQUITTO_PASSWD_APPLIED: $(wc -l < /mosquitto/config/passwd.conf) users hashed"
  # A failed save costs the fallback, not this update, so it only warns. Same
  # temp-then-rename as above: a crash mid-copy must not leave a torn last-good.
  if ! { cp /mosquitto/config/passwd.conf "$LASTGOOD.new" && chmod 600 "$LASTGOOD.new" &&
    mv "$LASTGOOD.new" "$LASTGOOD"; }; then
    echo "$tag WARNING: could not save $LASTGOOD; the next restart has no fallback"
  fi
}

# Only for init-passwd after hash_passwd failed: start the broker on the last
# good file from the PVC. Returns 1 when there is none (first start, or a new
# PVC), and init-passwd then fails the pod. The REJECTED line hash_passwd just
# logged is the newest marker, so MosquittoPasswdRejected fires.
restore_lastgood() {
  tag="[${HASH_LOG_TAG:-hasher}]"
  if [ ! -s "$LASTGOOD" ]; then
    echo "$tag no $LASTGOOD to fall back on; failing the pod"
    return 1
  fi
  cp "$LASTGOOD" /mosquitto/config/.passwd.new
  chmod 600 /mosquitto/config/.passwd.new
  mv /mosquitto/config/.passwd.new /mosquitto/config/passwd.conf
  echo "$tag MOSQUITTO_PASSWD_FALLBACK: started on $LASTGOOD ($(wc -l < "$LASTGOOD") users, saved $(date -u -r "$LASTGOOD" +%Y-%m-%dT%H:%M:%SZ)); fix the secret"
}

# mosquitto.conf, and acl.conf when the secret has one. mosquitto.conf names
# acl_file, so the broker exits 13 if acl.conf is missing when it starts. Each
# step returns 1 itself, because the hasher calls this where set -e is off.
copy_config() {
  tag="[${HASH_LOG_TAG:-hasher}]"
  cp /mosquitto/config-src/mosquitto.conf /mosquitto/config/mosquitto.conf || return 1
  echo "$tag copied mosquitto.conf"
  if [ -f /mosquitto/config-src/acl.conf ]; then
    cp /mosquitto/config-src/acl.conf /mosquitto/config/acl.conf || return 1
    chmod 700 /mosquitto/config/acl.conf || return 1
    echo "$tag copied acl.conf"
  fi
}
