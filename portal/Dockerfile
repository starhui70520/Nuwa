# Populate new named volumes with a writable /data directory without running the storage server as root.
ARG MINIO_IMAGE=minio/minio:latest
FROM node:22-alpine AS data-layout
RUN mkdir -p /layout/data && chown 1000:1000 /layout/data

FROM ${MINIO_IMAGE} AS object-store
COPY --from=data-layout --chown=1000:1000 /layout/ /
ENV HOME=/tmp
USER 1000:1000

FROM node:22-alpine AS builder
WORKDIR /app
RUN corepack enable && corepack prepare pnpm@10.17.0 --activate
COPY package.json pnpm-workspace.yaml pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile
COPY . .
RUN pnpm run build

FROM node:22-alpine AS portal
WORKDIR /app
RUN corepack enable && corepack prepare pnpm@10.17.0 --activate
COPY package.json pnpm-workspace.yaml pnpm-lock.yaml ./
RUN pnpm install --prod --frozen-lockfile
COPY --from=builder /app/dist ./dist
COPY --from=builder /app/public ./public
RUN mkdir -p /app/dist/data && chown node:node /app/dist/data
USER node
ENV NODE_ENV=production
ENV PORT=3100
EXPOSE 3100
CMD ["node", "dist/server/index.js"]
