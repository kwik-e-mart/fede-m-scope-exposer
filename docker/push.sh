#!/bin/bash
# Usage: AWS_PROFILE=Implementations docker/push.sh <tag>
set -euo pipefail

TAG="${1:?tag required}"
REGISTRY=235494813897.dkr.ecr.us-east-1.amazonaws.com
cd "$(dirname "$0")/.."

aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin "$REGISTRY"

for pair in scope-exposer:exposer containers-override:containers-override scheduled-task-override:scheduled-task-override lambda-override:lambda-override; do
  docker buildx build --platform linux/amd64,linux/arm64 --push \
    -f "docker/${pair#*:}.Dockerfile" -t "$REGISTRY/spin/${pair%%:*}:$TAG" .
done
