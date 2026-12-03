# syntax=docker/dockerfile:1
# scheduled-task scope with custom-scope-override chained after its own scheduled_task override.
ARG BASE_VERSION=v1.22.0
FROM public.ecr.aws/nullplatform/scopes/scheduled-task:${BASE_VERSION}
# Whole repo, not only the override: its values.yaml reads $OVERRIDES_PATH/../scripts/ingress_service_refs.
COPY --chown=10001:10001 . /app/exposer
# np resolves $OVERRIDES_PATH per override, so both keep their own paths and values.
ENV NP_PACKAGE_NAME=scheduled-task-override \
    NP_OVERRIDES_PATH=/app/pkg/scheduled_task,/app/exposer/custom-scope-override
