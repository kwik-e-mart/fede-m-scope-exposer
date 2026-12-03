# syntax=docker/dockerfile:1
# containers scope with custom-scope-override layered on, like containers-datadog.
ARG BASE_VERSION=v1.22.0
FROM public.ecr.aws/nullplatform/scopes/containers:${BASE_VERSION}

# Whole repo, not only the override: its values.yaml reads $OVERRIDES_PATH/../scripts/ingress_service_refs.
COPY --chown=10001:10001 . /app/exposer
ENV NP_PACKAGE_NAME=containers-override \
    NP_OVERRIDES_PATH=/app/exposer/custom-scope-override
