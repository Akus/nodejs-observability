#!/usr/bin/env bash
# Deletes the practice namespace, the vendor and its API key with it. The telemetry already
# sent stays in the platform's backends until their retention ends; verify.sh ignores it.
HERE="$(cd "$(dirname "$0")" && pwd)"
kubectl delete namespace nodejs-02 --ignore-not-found --wait=false
echo "Namespace nodejs-02 deleted. Your code changes are still in git; to start over:"
echo "  git -C $HERE checkout -- app && git -C $HERE clean -fd app"
