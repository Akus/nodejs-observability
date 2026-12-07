#!/usr/bin/env bash
# Deletes the practice namespace. The telemetry already sent stays in the platform's backends
# until their retention ends (traces 72 h, logs 7 d, metrics 15 d); verify.sh ignores it.
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
kubectl delete namespace nodejs-01 --ignore-not-found --wait=false
echo "Namespace nodejs-01 deleted. Your code changes are still in git; to start over:"
echo "  git -C $ROOT checkout -- services deploy kustomization.yaml && git -C $ROOT clean -fd services deploy"
