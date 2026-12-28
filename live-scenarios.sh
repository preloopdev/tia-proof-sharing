#!/usr/bin/env bash
# Live sharing/stop-early scenarios on preloopdev/tia-proof-sharing.
# Run on the Mac (has gh + ~/ci-tools/sql.sh). Never set namespace enforce.
# Gate policy is per-repo/per-workflow (control.repo_gate_policies) and is
# deleted again at the end of scenario 4.
set -u
GH=/opt/homebrew/bin/gh
REPO=preloopdev/tia-proof-sharing
SQL="bash -l ~/ci-tools/sql.sh"
cd /tmp/tia-proof-sharing || exit 1
git fetch -q origin
harvest() { # $1=label $2=sql
  echo "== $1 =="
  $SQL "$2"
}
branch_commit() { # $1=branch $2=file $3=content $4=msg
  git checkout -q origin/main
  git checkout -qb "$1" 2>/dev/null || git checkout -q "$1"
  printf '%s\n' "$3" > "$2"
  git -c user.name=ProofReuse -c user.email=proofreuse@example.invalid commit -qam "$4"
  git push -q origin "$1"
}
RUNS_SQL="SELECT run_id::text,event,ref,status,conclusion FROM control.runs WHERE repository='$REPO' AND created_at > now()-interval '30 minutes' ORDER BY created_at"
DEC_SQL="SELECT d.run_id::text,d.job_id,d.decision,d.reason,d.applied,d.source_run_id::text FROM control.adoption_decisions d JOIN control.runs r ON r.run_id=d.run_id WHERE r.repository='$REPO' AND r.created_at > now()-interval '30 minutes' ORDER BY d.run_id,d.job_id"

echo "### Scenario 1: push+PR same tree simultaneous (expect one execution, follower coalesced adopted/pending->settled, equal outputs; receipts git_metadata_reads=false post-fix)"
branch_commit proofreuse/live1 tia-probe/slow/README.txt "live1-$(date +%s)" live1
PR1=$($GH pr create --repo $REPO --base main --head proofreuse/live1 --title live1 --body live1 2>/dev/null | grep -oE '[0-9]+$')
echo "PR number: $PR1"
sleep 180
harvest "S1 runs" "$RUNS_SQL"
harvest "S1 decisions (expect follower coalesced_*)" "$DEC_SQL"
harvest "S1 observations (expect git_metadata_reads=f)" "SELECT o.run_id::text,o.job_id,o.complete,o.git_metadata_reads,o.observed_count FROM control.job_observations o JOIN control.runs r ON r.run_id=o.run_id WHERE r.repository='$REPO' AND r.created_at > now()-interval '30 minutes' ORDER BY 1,2"

echo "### Scenario 2: merge S1 PR, main push adopts identical-tree (expect main jobs adopted/coalesced_completed, outputs copied, no execution; run must conclude success for completed-coalesce eligibility)"
$GH pr merge "$PR1" --repo $REPO --merge --admin >/dev/null 2>&1 || $GH pr list --repo $REPO --state open
sleep 150
harvest "S2 runs" "$RUNS_SQL"
harvest "S2 decisions (expect main coalesced_completed)" "$DEC_SQL"
harvest "S2 main job outputs (expect digest copied from PR run)" "SELECT j.job_id,j.status,j.outputs::text FROM control.jobs j JOIN control.runs r ON r.run_id=j.run_id WHERE r.repository='$REPO' AND r.ref='refs/heads/main' AND r.created_at > now()-interval '30 minutes' ORDER BY r.created_at DESC, j.job_id LIMIT 8"

echo "### Scenario 3a: changed file the job reads (expect fresh/source_inputs_changed, never adopted)"
branch_commit proofreuse/live3a tia-probe/slow/README.txt "live3a-changed-$(date +%s)" live3a
sleep 120
harvest "S3a decisions" "$DEC_SQL"

echo "### Scenario 3b: secret rotation (expect secretjob fresh/secrets_dependent, never shared; envjob unaffected)"
echo "NOTE: delivery reads Preloop's secret store (control.secrets), not GitHub's. Confirm PROOF_DUMMY exists there first; a gh-only secret delivers empty."
harvest "S3b stored secret names" "SELECT name,scope FROM control.secrets WHERE name='PROOF_DUMMY'"
printf 'rotated-value-1' | $GH secret set PROOF_DUMMY --repo $REPO
branch_commit proofreuse/live3b tia-probe/secret/README.txt "live3b-$(date +%s)" live3b
$GH pr create --repo $REPO --base main --head proofreuse/live3b --title live3b --body live3b >/dev/null
sleep 150
harvest "S3b decisions" "$DEC_SQL"

echo "### Scenario 3c: failed source (expect follower coalesced_failed or fresh own-failure; never success)"
branch_commit proofreuse/live3c tia-probe/slow/README.txt "live3c-$(date +%s)" live3c
$GH pr create --repo $REPO --base main --head proofreuse/live3c --title live3c --body live3c >/dev/null
sleep 180
harvest "S3c runs+decisions" "$RUNS_SQL"
harvest "S3c decisions" "$DEC_SQL"

echo "### Scenario 3d: needs/outputs + artifact consumers get correct data (claims by workflow assertions)"
branch_commit proofreuse/live3d tia-probe/needs/README.txt "live3d-$(date +%s)" live3d
$GH pr create --repo $REPO --base main --head proofreuse/live3d --title live3d --body live3d >/dev/null
branch_commit proofreuse/live3e tia-probe/artifact/README.txt "live3e-$(date +%s)" live3e
$GH pr create --repo $REPO --base main --head proofreuse/live3e --title live3e --body live3e >/dev/null
sleep 180
harvest "S3d/e decisions" "$DEC_SQL"
harvest "S3d/e job outputs" "SELECT j.run_id::text,j.job_id,j.status,j.outputs::text FROM control.jobs j JOIN control.runs r ON r.run_id=j.run_id WHERE r.repository='$REPO' AND r.created_at > now()-interval '30 minutes' AND j.job_id IN ('producer','consumer','maker','user') ORDER BY 1,2"

echo "### Scenario 4: stop-early gate (per-repo rule; lint fails -> slow/slow2 cancelled, always() jobs run, rerun works; rule deleted after)"
$SQL "INSERT INTO control.repo_gate_policies (namespace_id,repository,workflow_path,rule,updated_at) VALUES ('org_preloop','$REPO','.github/workflows/proof-stop.yml','{\"mode\":\"enforce\",\"gates\":[\"lint\"],\"targets\":[\"slow\",\"slow2\"]}'::jsonb,now()) ON CONFLICT (namespace_id,repository,workflow_path) DO UPDATE SET rule=EXCLUDED.rule,updated_at=now();"
branch_commit proofreuse/live4 tia-stop/README.txt "live4-$(date +%s)" live4
$GH pr create --repo $REPO --base main --head proofreuse/live4 --title live4 --body live4 >/dev/null
sleep 180
harvest "S4 runs" "$RUNS_SQL"
harvest "S4 gate decisions" "SELECT table_name FROM information_schema.tables WHERE table_schema='control' AND table_name LIKE '%gate%'; SELECT * FROM control.run_gate_decisions ORDER BY 1 DESC LIMIT 10;"
echo "-- rerun the gated PR run via API check (apix POST /api/v1/runs/{id}/rerun) then re-harvest --"
harvest "S4 jobs" "SELECT j.run_id::text,j.job_id,j.status FROM control.jobs j JOIN control.runs r ON r.run_id=j.run_id WHERE r.repository='$REPO' AND r.workflow_path LIKE '%proof-stop%' ORDER BY j.run_id,j.job_id"
$SQL "DELETE FROM control.repo_gate_policies WHERE namespace_id='org_preloop' AND repository='$REPO' AND workflow_path='.github/workflows/proof-stop.yml'; SELECT count(*) AS gate_rows_left FROM control.repo_gate_policies WHERE repository='$REPO';"
echo "DONE. Compare expected vs actual per scenario; machine seconds saved = leader job durations for adopted/cancelled jobs."
