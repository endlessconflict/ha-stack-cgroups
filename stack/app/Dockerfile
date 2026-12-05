FROM node:22-alpine
WORKDIR /srv
COPY package.json .
RUN npm install --omit=dev --no-audit --no-fund && npm cache clean --force
COPY app.js .
USER node
EXPOSE 3000
HEALTHCHECK --interval=2s --timeout=1s --retries=15 CMD wget -qO- http://127.0.0.1:3000/salud >/dev/null || exit 1
CMD ["node", "app.js"]
LABEL org.opencontainers.image.title="ha-app" org.opencontainers.image.description="API de ejemplo de ha-stack-cgroups"
