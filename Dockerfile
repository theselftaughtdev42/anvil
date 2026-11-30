# Production image: the FastAPI app, the built SPA, and Alembic with its
# migrations. Runs the app by default; run migrations with
# `docker run <image> alembic upgrade head`.

# --- SPA build -------------------------------------------------------------
FROM node:25-slim@sha256:81db02c4b671288a03915da9534dbd54f96d0e7c24d80ccc54f5b36b2e684370 AS frontend

WORKDIR /app/frontend
COPY frontend/package.json frontend/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --ignore-scripts
COPY frontend/ ./
RUN npm run build

# --- Python dependencies -----------------------------------------------------
FROM ghcr.io/astral-sh/uv:0.13.10@sha256:a3ea1357342c1a4bf9a0c53a3deb1b55379aefa037338d8113d5771efa01774f AS uv

FROM python:3.14-slim@sha256:af8a5aa14780025dbfbcfbc81bd8a91ebd87711dd5b0f48ed71090949dd7cb1d AS builder

COPY --from=uv /uv /usr/local/bin/uv
# Use the base image's Python (the runtime stage has the same one), compile
# bytecode now since the non-root runtime user can't write it later, and copy
# files out of the cache mount rather than hardlinking to it.
ENV UV_PYTHON_DOWNLOADS=0 \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy

WORKDIR /app
# Dependencies first, so source changes don't invalidate this layer. uv needs
# the workspace members' pyproject.toml files to resolve the lock, but not
# their source.
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    --mount=type=bind,source=packages/idea-refiner/pyproject.toml,target=packages/idea-refiner/pyproject.toml \
    uv sync --locked --no-dev --no-build --no-install-workspace
COPY pyproject.toml uv.lock README.md ./
COPY packages/ packages/
COPY src/ src/
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --locked --no-dev --no-build

# --- Runtime -----------------------------------------------------------------
FROM python:3.14-slim@sha256:af8a5aa14780025dbfbcfbc81bd8a91ebd87711dd5b0f48ed71090949dd7cb1d

# The app runs from the uv-built venv and never needs the base image's pip,
# whose vendored packages Trivy flags (#130).
RUN useradd --system --uid 10001 --no-create-home anvil \
    && python -m pip uninstall --yes --root-user-action=ignore pip

# The image keeps the checkout layout under /app. anvil locates the SPA build
# (and an optional .env) relative to its own source file, assuming it runs
# from a checkout (see PROJECT_ROOT in src/anvil/__init__.py). That's why the
# project must stay an editable install (uv's default): the venv then points
# at /app/src, so the lookup resolves to /app. A regular install would put
# anvil in site-packages and the SPA would not be found. Workspace members such
# as idea-refiner are editable installs too, so their source is copied as well.
#
# Copy by explicit path: anything new the app reads at runtime relative to
# the repo root must be added here too. pyproject.toml carries the
# [tool.fastapi] entrypoint and the [tool.alembic] config.
WORKDIR /app
COPY --from=builder /app/.venv .venv
COPY --from=builder /app/src src
COPY --from=builder /app/packages packages
COPY --from=frontend /app/frontend/dist frontend/dist
COPY pyproject.toml alembic.ini ./
COPY alembic/ alembic/

ENV PATH="/app/.venv/bin:$PATH" \
    PYTHONUNBUFFERED=1

USER anvil
EXPOSE 8000
# One server process per container; scale by adding containers. No
# HEALTHCHECK: platforms run their own probes against /api/health/*.
CMD ["fastapi", "run", "--port", "8000"]

# Build metadata last, so a new commit doesn't invalidate the layers above.
ARG GIT_COMMIT=unknown
ARG BUILD_DATE
ENV GIT_COMMIT=$GIT_COMMIT
LABEL org.opencontainers.image.source="https://github.com/theselftaughtdev42/anvil" \
      org.opencontainers.image.revision=$GIT_COMMIT \
      org.opencontainers.image.created=$BUILD_DATE
