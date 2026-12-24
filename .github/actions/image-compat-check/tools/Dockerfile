# Strumenti di image-compat-check (eslint + eslint-plugin-n, semver, shellcheck, checkbashisms).
# Base: node-24-slim di base-images, pinnata a tag e digest; IMG_REGISTRY e' il registry delle basi.
# Pacchetti deb pinnati come in base-images, dipendenze npm bloccate da package-lock.json (npm ci).
# Gira sull'architettura del runner: la build non fissa --platform.
ARG IMG_REGISTRY
FROM ${IMG_REGISTRY}/base-images:node-24-slim-24.24.0-20261221@sha256:88bef37289cee82d5091c8023c73120744dadf348b1c7c6af3abc8ad2f5fa463

# renovate: datasource=deb depName=devscripts
ARG DEVSCRIPTS_VERSION=2.25.15+deb13u1
# renovate: datasource=deb depName=shellcheck
ARG SHELLCHECK_VERSION=0.10.0-1
USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends devscripts="${DEVSCRIPTS_VERSION}" shellcheck="${SHELLCHECK_VERSION}" \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /tools
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund --ignore-scripts && npm cache clean --force
COPY *.mjs ./
USER node
ENTRYPOINT []
CMD ["node", "--version"]
