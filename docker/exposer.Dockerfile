# syntax=docker/dockerfile:1
# service-exposer as a worker: the bridge runs entrypoint/entrypoint --service-path=$NP_SERVICE_PATH.
FROM public.ecr.aws/nullplatform/scopes/worker-bridge:2.0.7

# bash, jq, np and curl ship in the base; aws is for verify_ingress_reconciliation.
RUN apk add --no-cache kubectl gomplate yq-go aws-cli

# --chown: np chmods the action script and workflows write under $SERVICE_PATH/output.
COPY --chown=10001:10001 . /app/pkg
ENV NP_PACKAGE_NAME=service-exposer \
    NP_SERVICE_PATH=/app/pkg \
    NP_SCOPE_ENTRYPOINT=/app/pkg/entrypoint/entrypoint

RUN chown -R 10001:10001 /home/app
USER 10001:10001
