#!/bin/bash
# Job-started hook of the CI runner on the owner's Mac mini (label `shepherd-ci`; docs/testing.md#where-ci-runs).
#
# The runner executes this (ACTIONS_RUNNER_HOOK_JOB_STARTED) before any step of a job it was given, and a
# non-zero exit fails the job during setup, so no workflow step runs. Shepherd is public: a fork's pull request
# can edit ci.yml to ask for `shepherd-ci`, and ci.yml's own fence cannot stop that. So the copy that counts is
# the one installed on the mini, owned by root where the CI user (and so a job) cannot change it; this file is
# its source and its tests (Tests/Release/test_ci_runner.py). Changing it here changes nothing on the mini.
#
# It accepts only Shepherd's own CI workflow for a push, the schedule, a manual run, or a pull request whose head
# branch lives in shepherd-app/shepherd itself (pushing one takes write access). It refuses everything else,
# including Release (which has its own runner and keys) and any fork.
#
# The pull request's head repository is read from the event file the runner wrote from GitHub's job message
# before any step ran, with macOS's plutil, never by matching text: a title or body is the author's to fill.
# Keep it bash 3.2 clean (macOS /bin/bash) and dependency free. It prints only the values it checks.
set -u

expected_repository="shepherd-app/shepherd"
expected_workflow_prefix="shepherd-app/shepherd/.github/workflows/ci.yml@"

repository=${GITHUB_REPOSITORY-}
event=${GITHUB_EVENT_NAME-}
workflow_ref=${GITHUB_WORKFLOW_REF-}
event_path=${GITHUB_EVENT_PATH-}
head_repository=""

# A value safe to print: control characters become '?', and it is cut short.
printable() {
  local value=${1-}
  value=${value//[^[:print:]]/?}
  printf '%s' "${value:0:160}"
}

refuse() {
  {
    echo "shepherd-ci runner: refusing this job: $1"
    echo "  GITHUB_REPOSITORY=$(printable "$repository")"
    echo "  GITHUB_EVENT_NAME=$(printable "$event")"
    echo "  GITHUB_WORKFLOW_REF=$(printable "$workflow_ref")"
    if [[ $event == pull_request ]]; then echo "  pull request head repository=$(printable "$head_repository")"; fi
  } >&2
  exit 1
}

for value in "$repository" "$event" "$workflow_ref"; do
  case $value in
    *[[:cntrl:]]*) refuse "a checked value contains a control character" ;;
  esac
done

[[ $repository == "$expected_repository" ]] ||
  refuse "the repository is not $expected_repository"

[[ $workflow_ref == "$expected_workflow_prefix"* ]] ||
  refuse "the workflow is not $expected_workflow_prefix<ref>"

case $event in
  push | schedule | workflow_dispatch) ;;
  pull_request)
    [[ -n $event_path && -f $event_path ]] || refuse "the pull request's event file is missing"
    head_repository=$(/usr/bin/plutil -extract pull_request.head.repo.full_name raw -o - "$event_path" 2>/dev/null) || head_repository=""
    case $head_repository in
      *[[:cntrl:]]*) refuse "the head repository contains a control character" ;;
    esac
    [[ $head_repository == "$expected_repository" ]] ||
      refuse "the pull request comes from another repository (a fork runs on GitHub's runners)"
    ;;
  *) refuse "the event is not push, schedule, workflow_dispatch or a pull request" ;;
esac

echo "shepherd-ci runner: accepted a CI run of $expected_repository ($event)"
