#!/usr/bin/env bash
# Source Review Coverage — the composite action's one script.
#
# Builds a record for the revision that just landed, re-expresses it as an
# in-toto Statement, signs it with the workflow's own identity (ambient OIDC,
# never a developer key — rule R4), verifies what it just signed, and reports.
#
# Everything here is driven by environment variables so the same script runs
# on a laptop with SRC_SIGN=false. See docs/action.md for the contract.
set -euo pipefail

: "${SRC_MODE:=auto}"                 # auto | push | pull_request
: "${SRC_FAIL_ON:=signature}"         # never | signature | residual
: "${SRC_SIGN:=true}"
: "${SRC_DECLARED_BY:=github-actions}"
: "${SRC_SIGSTORE_VERSION:=4.5.0}"
: "${SRC_REPO:=${GITHUB_WORKSPACE:-.}}"
: "${SRC_OUT:=${RUNNER_TEMP:-/tmp}/source-review-coverage}"
: "${SRC_SIGNER_REPO:=${GITHUB_REPOSITORY:-}}"
: "${GITHUB_OUTPUT:=/dev/null}"
: "${GITHUB_STEP_SUMMARY:=/dev/null}"
: "${GITHUB_EVENT_NAME:=push}"
: "${SRC_APPROVALS:=auto}"           # auto | off  (auto = read the PR's reviews with the workflow token)
: "${SRC_COMMENT:=residual}"         # residual | always | never  (one PR comment, edited on re-runs)
: "${SRC_CHECK:=never}"              # never | residual | always  (a check run w/ inline annotations; needs checks: write)
: "${SRC_ARTIFACT_NAME:=source-review-coverage-attestation}"

case "$SRC_FAIL_ON" in
  never|signature|residual) ;;
  *) echo "::error::fail-on must be never, signature or residual (got '$SRC_FAIL_ON')"; exit 1 ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CEB="$here/../tools/ceb.py"
FORGE="$here/forge_github.py"
RENDER="$here/../tools/render_comment.py"
RENDER_CHECK="$here/../tools/render_check.py"
mkdir -p "$SRC_OUT"

out() { printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; }
note() { echo "::notice::$*"; }
warn() { echo "::warning::$*"; }
die()  { echo "::error::$*"; exit 1; }

out dir "$SRC_OUT"   # first, so a failed run still uploads whatever it produced

# ---- 1. which revision, which review state -------------------------------
mode="$SRC_MODE"
if [ "$mode" = auto ]; then
  case "$GITHUB_EVENT_NAME" in
    pull_request|pull_request_target|pull_request_review) mode=pull_request ;;
    *) mode=push ;;
  esac
fi

pr=""; approvals_file=""; n_approvals=0; check_sha=""
record_args=()

# Approvals come from the forge's review data, read with the workflow's own
# token. Each is bound to the revision it was given on; the reviewed head
# becomes the most recently approved revision, so the replay measures exactly
# what landed beyond what a reviewer saw.
fetch_approvals() {   # $1 = PR number; sets n_approvals (never via stdout: warnings go there too)
  n_approvals=0
  [ "$SRC_APPROVALS" = auto ] || return 0
  if [ -z "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]; then
    warn "no GITHUB_TOKEN; approvals not read (record will carry none)"; return 0
  fi
  python3 "$FORGE" approvals "$SRC_SIGNER_REPO" "$1" > "$SRC_OUT/forge.json"
  git -C "$SRC_REPO" fetch -q origin "refs/pull/$1/head:refs/remotes/pull/$1/head" 2>/dev/null \
    || warn "could not fetch refs/pull/$1/head; approved revisions may be unreachable"
  n_approvals=$(python3 -c 'import json,sys; f=json.load(open(sys.argv[1])); json.dump(f["approvals"], open(sys.argv[2],"w"), indent=2); print(len(f["approvals"]))' \
    "$SRC_OUT/forge.json" "$SRC_OUT/approvals.json")
}
latest_approved_commit() {
  python3 -c 'import json,sys; a=json.load(open(sys.argv[1])); print(a[-1]["commit"] if a else "")' "$SRC_OUT/approvals.json"
}
have_commit() { git -C "$SRC_REPO" cat-file -e "$1^{commit}" 2>/dev/null; }

if [ -n "${SRC_BASE:-}" ] && [ -n "${SRC_HEAD:-}" ]; then
  base="$SRC_BASE"; head="$SRC_HEAD"; merged="${SRC_MERGED:-HEAD}"
  if [ -n "${SRC_APPROVALS_FILE:-}" ]; then
    approvals_file="$SRC_APPROVALS_FILE"
    n_approvals=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$approvals_file")
  fi
elif [ "$mode" = pull_request ]; then
  [ -n "${GITHUB_EVENT_PATH:-}" ] || die "pull_request mode needs GITHUB_EVENT_PATH"
  read -r pr base head head_repo < <(python3 -c '
import json, sys
e = json.load(open(sys.argv[1]))["pull_request"]
print(e["number"], e["base"]["sha"], e["head"]["sha"], (e["head"].get("repo") or {}).get("full_name") or "-")' "$GITHUB_EVENT_PATH")
  check_sha="$head"   # captured before approvals may repoint head: a check run
                      # attaches to the PR's head sha or the Files tab never sees it
  merged=HEAD   # actions/checkout gives the merge ref; its parents are base and head
  if [ "$SRC_SIGN" = true ] && [ "$head_repo" != "-" ] && [ "$head_repo" != "$SRC_SIGNER_REPO" ]; then
    warn "pull request from a fork ($head_repo): no id-token is available, so this run cannot sign"
    SRC_SIGN=false
  fi
  fetch_approvals "$pr"
  if [ "$n_approvals" != 0 ]; then
    approvals_file="$SRC_OUT/approvals.json"
    latest=$(latest_approved_commit)
    if [ -n "$latest" ] && have_commit "$latest"; then head="$latest"; fi
  fi
else
  merged=HEAD; head=HEAD
  check_sha=$(git -C "$SRC_REPO" rev-parse HEAD)
  if git -C "$SRC_REPO" rev-parse --verify -q HEAD^ >/dev/null; then
    base=HEAD^
  else
    note "root commit: nothing to compare against, no record issued"
    out verdict SKIPPED; exit 0
  fi
  if [ "$SRC_APPROVALS" = auto ] && [ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]; then
    pr=$(python3 "$FORGE" pr-for-commit "$SRC_SIGNER_REPO" "$(git -C "$SRC_REPO" rev-parse HEAD)" || true)
    if [ -n "$pr" ]; then
      fetch_approvals "$pr"
      pr_head=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pr"]["head_sha"])' "$SRC_OUT/forge.json")
      if have_commit "$pr_head"; then head="$pr_head"; fi
      if [ "$n_approvals" != 0 ]; then
        approvals_file="$SRC_OUT/approvals.json"
        latest=$(latest_approved_commit)
        if [ -n "$latest" ] && have_commit "$latest"; then head="$latest"; fi
      fi
    else
      note "no merged pull request is associated with this commit (direct push); record carries no approvals"
    fi
  fi
fi
[ -n "$approvals_file" ] && record_args+=(--approvals "$approvals_file")
echo "mode=$mode pr=${pr:-none} approvals=$n_approvals base=$base reviewed-head=$head merged=$merged"

# ---- 2. record, statement -------------------------------------------------
python3 "$CEB" --repo "$SRC_REPO" record \
  --base "$base" --reviewed-head "$head" --merged "$merged" \
  --declared-by "$SRC_DECLARED_BY" ${record_args[@]+"${record_args[@]}"} > "$SRC_OUT/record.json"
python3 "$CEB" --repo "$SRC_REPO" intoto "$SRC_OUT/record.json" > "$SRC_OUT/statement.json"

# ---- 3. sign ----------------------------------------------------------------
verify_args=(--statement "$SRC_OUT/statement.json")
PY_SIG=python3   # the interpreter that has sigstore, when signing
if [ "$SRC_SIGN" = true ]; then
  # An isolated interpreter: the runner's system python carries a dist-packages
  # pyOpenSSL that breaks against the cryptography release pip installs, and
  # sigstore is the only package this action ever installs.
  venv="$SRC_OUT/venv"
  python3 -m venv "$venv"
  PY_SIG="$venv/bin/python"
  "$PY_SIG" -m pip install --quiet --disable-pip-version-check "sigstore==$SRC_SIGSTORE_VERSION"
  if ! "$PY_SIG" -m sigstore sign --bundle "$SRC_OUT/statement.sigstore.json" "$SRC_OUT/statement.json"; then
    die "signing failed (sigstore output above). If it mentions an identity token or OIDC, the job needs 'permissions: id-token: write' so the workflow identity can sign (rule R4)."
  fi
  verify_args+=(--bundle "$SRC_OUT/statement.sigstore.json" --signer-repo "$SRC_SIGNER_REPO")
else
  warn "sign=false: the record is an assertion, not evidence (R4); verdict can be at best INCOMPLETE"
fi

# ---- 4. verify what we just produced --------------------------------------
set +e
"$PY_SIG" "$CEB" --repo "$SRC_REPO" verify "$SRC_OUT/record.json" "${verify_args[@]}" --json > "$SRC_OUT/verify.json"
set -e

# ---- 5. outputs, summary, fail-on -----------------------------------------
eval "$(python3 - "$SRC_OUT" "$SRC_SIGN" "$SRC_FAIL_ON" <<'PY'
import json, sys, shlex
out, sign, fail_on = sys.argv[1], sys.argv[2] == "true", sys.argv[3]
v = json.load(open(f"{out}/verify.json"))
steps = {s["step"]: s for s in v["steps"]}
sig = steps.get("signatures", {}).get("status", "INCOMPLETE")
residual = v.get("residual")
if residual:
    open(f"{out}/residual.diff", "w").write(residual)
with open(f"{out}/summary.md", "w") as f:
    f.write(f"### Source review coverage — `{v['verdict']}`\n\n| step | status | detail |\n|---|---|---|\n")
    for s in v["steps"]:
        f.write(f"| {s['step']} | {s['status']} | {s['detail']} |\n")
    if residual:
        f.write("\n**Residual — bytes that shipped with no approval covering them:**\n\n```diff\n" + residual[:20000] + "\n```\n")
    f.write("\nA pass establishes review coverage. It does not establish correctness, that a human read anything, "
            "that anyone read the change together with what moved under it, truthful authorship, "
            "reviewer independence, existence at a time, or compliance.\n")
rc = 0
if fail_on == "signature":
    if sign and sig != "PASS": rc = 1
elif fail_on == "residual":
    if (sign and sig != "PASS") or residual: rc = 1
print(f"VERDICT={shlex.quote(v['verdict'])}; SIG={sig}; RESIDUAL={'1' if residual else '0'}; RC={rc}")
PY
)"

out verdict "$VERDICT"
out signatures "$SIG"
out record "$SRC_OUT/record.json"
out statement "$SRC_OUT/statement.json"
out bundle "$([ -f "$SRC_OUT/statement.sigstore.json" ] && echo "$SRC_OUT/statement.sigstore.json" || true)"
out residual "$([ "$RESIDUAL" = 1 ] && echo "$SRC_OUT/residual.diff" || true)"
out pr "${pr:-}"
out approvals "$n_approvals"
cat "$SRC_OUT/summary.md" >> "$GITHUB_STEP_SUMMARY"

# ---- 5b. one pull-request comment: the residual, as a diff ------------------
# Rendered only when bytes shipped that no approval covers (or always, on
# request); posted with the workflow token; the earlier comment is edited on
# re-runs so a pull request carries one, current, comment.
case "$SRC_COMMENT" in never|residual|always) ;; *) die "comment must be never, residual or always (got '$SRC_COMMENT')" ;; esac
if [ "$SRC_COMMENT" != never ] && [ -n "${pr:-}" ]; then
  render_args=(--artifact "$SRC_ARTIFACT_NAME")
  [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ] && render_args+=(--run-url "$GITHUB_SERVER_URL/$SRC_SIGNER_REPO/actions/runs/$GITHUB_RUN_ID")
  [ "$SRC_COMMENT" = always ] && render_args+=(--always)
  python3 "$RENDER" "$SRC_OUT/verify.json" "$SRC_OUT/record.json" "${render_args[@]}" > "$SRC_OUT/comment.md"
  if [ -s "$SRC_OUT/comment.md" ]; then
    if [ -z "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]; then
      warn "comment rendered but not posted: no GITHUB_TOKEN"
    elif posted=$(python3 "$FORGE" comment "$SRC_SIGNER_REPO" "$pr" --marker "<!-- source-review-coverage -->" --body-file "$SRC_OUT/comment.md" 2>&1); then
      note "pull request comment $posted"; out comment "${posted#* }"
    else
      warn "comment not posted (${posted##*-> }); the job needs 'permissions: pull-requests: write' to comment"
    fi
  fi
fi

# ---- 5c. a check run: the verdict in the checks list, annotations on the ----
# residual lines. Rendered under the same residual/always/never rule as the
# comment; the conclusion follows fail-on (failure when this run is failing,
# success only for VERIFIED, neutral otherwise — neutral passes branch
# protection without painting UNVERIFIED green).
case "$SRC_CHECK" in never|residual|always) ;; *) die "check must be never, residual or always (got '$SRC_CHECK')" ;; esac
if [ "$SRC_CHECK" != never ] && [ -n "$check_sha" ]; then
  check_args=(--head-sha "$check_sha" --artifact "$SRC_ARTIFACT_NAME")
  [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ] && check_args+=(--run-url "$GITHUB_SERVER_URL/$SRC_SIGNER_REPO/actions/runs/$GITHUB_RUN_ID")
  [ "$SRC_CHECK" = always ] && check_args+=(--always)
  [ "$RC" != 0 ] && check_args+=(--fail)
  python3 "$RENDER_CHECK" "$SRC_OUT/verify.json" "$SRC_OUT/record.json" "${check_args[@]}" > "$SRC_OUT/check.json"
  if [ -s "$SRC_OUT/check.json" ]; then
    if [ -z "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]; then
      warn "check run rendered but not created: no GITHUB_TOKEN"
    elif churl=$(python3 "$FORGE" check-run "$SRC_SIGNER_REPO" --payload-file "$SRC_OUT/check.json" 2>&1); then
      note "check run created"; out check "$churl"
    else
      warn "check run not created (${churl##*-> }); the job needs 'permissions: checks: write'"
    fi
  fi
fi

echo; python3 - "$SRC_OUT/verify.json" <<'PY'
import json, sys
v = json.load(open(sys.argv[1])); w = max(len(s["step"]) for s in v["steps"])
for s in v["steps"]:
    print(f"  {dict(PASS='✓',FAIL='✗',WARN='!',INCOMPLETE='?')[s['status']]} {s['step'].ljust(w)}  {s['status']:<10} {s['detail']}")
print(f"\n  VERDICT: {v['verdict']}")
PY

if [ "$RC" != 0 ]; then
  die "fail-on=$SRC_FAIL_ON: verdict '$VERDICT' (signatures $SIG, residual $RESIDUAL)"
fi
note "source review coverage: $VERDICT (signatures $SIG)"
