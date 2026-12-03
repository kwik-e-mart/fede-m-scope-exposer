# syntax=docker/dockerfile:1
# Lambda scope with lambda-scope-override layered on, like the containers override.
ARG LAMBDA_VERSION=v0.14.0
FROM public.ecr.aws/nullplatform/scopes/lambda:${LAMBDA_VERSION}
COPY --chown=10001:10001 . /app/exposer
ENV NP_PACKAGE_NAME=lambda-override \
    NP_OVERRIDES_PATH=/app/exposer/lambda-scope-override
