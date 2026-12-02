#!/usr/bin/env bash
# Validate every PrometheusRule in kubernetes/ with promtool, then run the rule unit tests in
# tests/prometheus-rules/.
#
# Why: the cluster's admission webhook (kube-prometheus-stack-admission) does reject a malformed
# rule, but only when Flux applies it, which is after the merge: the failure then shows up as a
# stuck Kustomization on main. Running promtool here moves that check onto the PR. The unit tests
# go further: they pin down what an alert is meant to catch (and what it must not), so a later
# edit to the expression cannot quietly change its behaviour. A Thanos backtest proves a rule
# against history once; a test keeps proving it.
#
# promtool reads plain rule files, not the Kubernetes CR, so each PrometheusRule's `.spec` is
# extracted into a temp tree that mirrors the repo paths. A test file's `rule_files:` therefore
# names the manifest by its repo path, relative to the test file
# (../../kubernetes/apps/<ns>/<app>/app/prometheusrule.yaml), and promtool reads the extracted
# spec at that path.
#
# Flux postBuild placeholders (${SECRET_DOMAIN}) only appear in annotation text, which promtool
# treats as an opaque template string, so no substitution is needed.
#
# Needs: yq (mikefarah v4), promtool (set PROMTOOL to override the command).
set -euo pipefail

PROMTOOL=${PROMTOOL:-promtool}
command -v yq >/dev/null || { echo "check-prometheus-rules: yq is required" >&2; exit 1; }
command -v "$PROMTOOL" >/dev/null || { echo "check-prometheus-rules: $PROMTOOL is required" >&2; exit 1; }

root=$(git rev-parse --show-toplevel)
cd "$root"
work=$(mktemp -d "${TMPDIR:-/tmp}/promrules.XXXXXX")
trap 'rm -rf "$work"' EXIT

mapfile -t files < <(git ls-files 'kubernetes/*.yaml' | xargs grep -l '^kind: PrometheusRule$')
printf 'extracting %d PrometheusRule files\n' "${#files[@]}"
for f in "${files[@]}"; do
  mkdir -p "$work/$(dirname "$f")"
  # Merge the groups of every PrometheusRule document in the file (other kinds are skipped), so a
  # file holding more than one rule CR is still checked whole.
  yq eval-all '{"groups": [select(.kind == "PrometheusRule") | .spec.groups[]]}' "$f" > "$work/$f"
done

rc=0
(cd "$work" && "$PROMTOOL" check rules "${files[@]}") || rc=1

mapfile -t tests < <(git ls-files 'tests/prometheus-rules/*.yaml')
if (( ${#tests[@]} )); then
  mkdir -p "$work/tests/prometheus-rules"
  cp "${tests[@]}" "$work/tests/prometheus-rules/"
  printf 'running %d rule test files\n' "${#tests[@]}"
  (cd "$work" && "$PROMTOOL" test rules "${tests[@]}") || rc=1
fi

exit "$rc"
