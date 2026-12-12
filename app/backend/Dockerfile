FROM node:22-alpine

ENV NODE_ENV=production

WORKDIR /app

# Copy the manifests first so the dependency layer is cached independently of
# the source. npm ci needs the lockfile and fails without it, which is the
# point: the same tree every time.
COPY package.json package-lock.json ./
RUN npm ci --omit=dev && npm cache clean --force

COPY --chown=node:node server.js ./

# node:22-alpine ships an unprivileged user. Running as it means a compromised
# process cannot write to the image.
USER node

ARG COMMIT_SHA=dev
ENV COMMIT_SHA=${COMMIT_SHA}

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/health || exit 1

CMD ["node", "server.js"]
