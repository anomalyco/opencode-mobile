#!/bin/zsh
# The daily performance pass (docs/performance.md, "Tracking it daily"): the
# newest origin/dev in its own worktree, `perf-run.sh --smooth` pinned to the
# mini (so every run lands in one history partition), recorded to the history,
# the dashboard regenerated and served, then the regressions over threshold.
# With it, the streaming Markdown parse cost per delta (`perf-run.sh --parse`).
# Not part of any release gate. Exit 0 when nothing regressed, 1 when
# something did, 2 when the run itself failed or came back incomplete.
#
#   ios/scripts/perf-nightly.sh                  # dev, --smooth, mini
#   ios/scripts/perf-nightly.sh --ref <sha>      # another commit
#   ios/scripts/perf-nightly.sh --no-smooth      # the load suites alone (about 27 min instead of 50)
#   PERF_WORKER=mini ios/scripts/perf-nightly.sh # pinned worker (default mini); never pro
set -uo pipefail
self=${0:A}
ios_dir=${self:h:h}
repo=$(git -C "$ios_dir" rev-parse --show-toplevel) || { print -u2 "perf-nightly: not in a git repository"; exit 2; }
subdir=$(git -C "$ios_dir" rev-parse --show-prefix)
subdir=${subdir%/}
remote=${PERF_REMOTE:-origin} branch=${PERF_BRANCH:-dev}
ref=${PERF_REF:-$remote/$branch} smooth=(--smooth) worker=${PERF_WORKER:-mini}
while (( $# )); do
  case $1 in
    --ref) ref=$2; shift ;;
    --no-smooth) smooth=() ;;
    -h|--help) sed -n '2,14p' "$self" | sed 's/^# \{0,1\}//'; exit 64 ;;
    *) print -u2 "perf-nightly: unknown argument $1"; exit 64 ;;
  esac
  shift
done
[[ $worker == pro ]] && { print -u2 "perf-nightly: never the Pro"; exit 64; }

hist=${PERF_HISTORY:-$HOME/code/home/loops/opencode-ios-perf/history.jsonl}
dash=${PERF_DASHBOARD_DIR:-$HOME/code/home/loops/opencode-ios-perf/dashboard}
# One reusable worktree, detached at the commit under test, so the run
# measures exactly that tree and never anyone's uncommitted work.
wt=${PERF_NIGHTLY_WORKTREE:-$HOME/code/open-source/opencode-mobile-perf-nightly}
if [[ $ref == */* ]] && git -C "$repo" remote get-url "${ref%%/*}" >/dev/null 2>&1; then
  fetch_remote=${ref%%/*}
  fetch_branch=${ref#*/}
else
  fetch_remote=$remote
  fetch_branch=$branch
fi
git -C "$repo" fetch -q "$fetch_remote" "$fetch_branch" || { print -u2 "perf-nightly: couldn't fetch $fetch_remote/$fetch_branch"; exit 2; }
sha=$(git -C "$repo" rev-parse --verify "$ref^{commit}") || { print -u2 "perf-nightly: unknown ref $ref"; exit 2; }
if [[ -d $wt ]]; then
  wt_real=${wt:A}
  repo_real=${repo:A}
  if [[ $wt_real == "$repo_real" ]]; then
    print -u2 "perf-nightly: refusing to reset $wt_real (same as repository $repo_real)"
    exit 2
  fi
  if [[ ! -f $wt/.git ]]; then
    print -u2 "perf-nightly: refusing to reset $wt_real ($wt/.git is not a regular file)"
    exit 2
  fi
  wt_list=$(git -C "$repo" worktree list --porcelain) \
    || { print -u2 "perf-nightly: couldn't list worktrees for $repo_real"; exit 2; }
  wt_detached=0 in_wt=0 cur_detached=0 cur_branch=0
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ -z $line ]]; then
      (( in_wt && cur_detached && !cur_branch )) && wt_detached=1
      in_wt=0 cur_detached=0 cur_branch=0
    elif [[ $line == "worktree "* ]]; then
      in_wt=0 cur_detached=0 cur_branch=0
      entry=${line#worktree }
      [[ ${entry:A} == "$wt_real" ]] && in_wt=1
    elif [[ $line == "detached" ]]; then
      cur_detached=1
    elif [[ $line == "branch "* ]]; then
      cur_branch=1
    fi
  done <<< "$wt_list"
  (( in_wt && cur_detached && !cur_branch )) && wt_detached=1
  if (( ! wt_detached )); then
    print -u2 "perf-nightly: refusing to reset $wt_real (not a registered detached worktree of $repo_real)"
    exit 2
  fi
  wt_ios=${subdir:+$wt_real/$subdir}
  [[ -n $wt_ios ]] || wt_ios=$wt_real
  git -C "$wt_real" checkout -qf --detach "$sha" || exit 2
  git -C "$wt_real" clean -qfd -e .lab-output -e "${subdir:+$subdir/}.lab-output" || exit 2
  rm -rf "$wt_ios/OpenCode.xcodeproj"
  find "$wt_ios" -name '*.generated.swift' -delete
else
  git -C "$repo" worktree add -q --detach "$wt" "$sha" || exit 2
  wt_real=${wt:A}
  wt_ios=${subdir:+$wt_real/$subdir}
  [[ -n $wt_ios ]] || wt_ios=$wt_real
fi
print "perf-nightly: $(git -C "$wt" log -1 --format='%h %s' "$sha") on $worker"

cd "$wt_ios" || exit 2
# Older harnesses run unpinned, and an unpinned job can land on Kit's Pro.
grep -q PERF_WORKER scripts/perf-run.sh \
  || { print -u2 "perf-nightly: $sha's perf-run.sh can't pin a worker; measure a commit with perf/tracking (OC-484) in it"; exit 2; }
# perf-run records into the history itself and prints the full table.
label=${ref#${fetch_remote}/}
[[ $sha == $label* ]] && label=detached
# The streaming Markdown parse cost, where the commit under test has it.
parse=()
grep -q -- '--parse)' scripts/perf-run.sh && parse=(--parse)
PERF_HISTORY=$hist PERF_WORKER=$worker scripts/perf-run.sh $smooth $parse --branch "$label"
run_rc=$?

"$ios_dir/scripts/perf-report.py" html --history "$hist" --out "$dash/index.html"
url=$("$ios_dir/scripts/perf-dashboard-serve.sh")
print "perf-nightly: dashboard $url"

"$ios_dir/scripts/perf-report.py" regressions --history "$hist"
flag_rc=$?
newest_complete=$(python3 -c 'import json, sys; lines = open(sys.argv[1]).read().splitlines(); print(int(bool(lines) and json.loads(lines[-1]).get("complete", False)))' "$hist")
if (( run_rc != 0 )) || [[ $newest_complete != 1 ]]; then
  print -u2 "perf-nightly: the run failed or was incomplete (perf-run exit $run_rc); see $wt_ios/.lab-output/perf/"
  exit 2
fi
exit $flag_rc
