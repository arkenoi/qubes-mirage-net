# For the test scripts, to be sourced: W, the directory a run works in. With
# WORKDIR set it is that one, and it stays. Otherwise it is a new one, which
# goes when the run ends well; after a failed one it stays, and a line says where.
# A script with an EXIT trap of its own ends it with: leave_workdir STATUS
W=${WORKDIR:-$(mktemp -d)} || exit 1
leave_workdir() {
  [ -z "${WORKDIR:-}" ] || return 0
  if [ "$1" = 0 ]; then rm -rf "${W:?}"; else echo "the run's files: $W" >&2; fi
}
trap 'leave_workdir $?' EXIT
