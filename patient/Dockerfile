# Common part to build everything
FROM node:22-bookworm-slim AS builder
ENV VERSION=0.5.23
WORKDIR /usr/src/app
COPY package.json yarn.lock ./
RUN --mount=type=cache,id=sukoon-yarn-patient,target=/var/cache/yarn,sharing=locked \
    yarn install --frozen-lockfile --cache-folder /var/cache/yarn --network-concurrency 4
COPY . .
RUN npm run build

FROM docker.io/nginxinc/nginx-unprivileged:1.28-bookworm AS patient
COPY --from=builder /usr/src/app/www/ /usr/share/nginx/html/
COPY nginx /etc/nginx/templates/default.conf.template

