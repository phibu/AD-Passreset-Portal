# syntax=docker/dockerfile:1
#
# PassReset container image (Linux, LDAP provider). See docs/Deployment.md#docker.
#
#   docker build -t passreset:local .
#
# Production-shaped defaults: Production environment, ProviderMode=Ldap, no debug
# provider, plain HTTP on 8080 behind a TLS-terminating reverse proxy, non-root user.
# Startup fails with a configuration error when the LDAP settings are missing.

# ── 1. SPA (Vite → src/PassReset.Web/wwwroot) ─────────────────────────────────
FROM node:24-bookworm-slim AS spa
WORKDIR /src/PassReset.Web/ClientApp
COPY src/PassReset.Web/ClientApp/package.json src/PassReset.Web/ClientApp/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY src/PassReset.Web/ClientApp/ ./
RUN npm run build

# ── 2. .NET host (net10.0 on Linux: LDAP provider only) ──────────────────────
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY src/PassReset.Common/PassReset.Common.csproj PassReset.Common/
COPY src/PassReset.PasswordProvider.Ldap/PassReset.PasswordProvider.Ldap.csproj PassReset.PasswordProvider.Ldap/
COPY src/PassReset.Web/PassReset.Web.csproj PassReset.Web/
RUN dotnet restore PassReset.Web/PassReset.Web.csproj
COPY src/PassReset.Common/ PassReset.Common/
COPY src/PassReset.PasswordProvider.Ldap/ PassReset.PasswordProvider.Ldap/
COPY src/PassReset.Web/ PassReset.Web/
COPY --from=spa /src/PassReset.Web/wwwroot/ PassReset.Web/wwwroot/
ARG VERSION=0.0.0-container
RUN dotnet publish PassReset.Web/PassReset.Web.csproj --no-restore -c Release \
      -o /app -p:Version=${VERSION} -p:UseAppHost=false

# ── 3. Runtime ────────────────────────────────────────────────────────────────
FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
# curl serves the HEALTHCHECK only.
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /var/lib/passreset/keys /var/lib/passreset/brand \
 && chown -R "$APP_UID" /var/lib/passreset

WORKDIR /app
COPY --from=build /app/ ./

ENV ASPNETCORE_ENVIRONMENT=Production \
    DOTNET_ENVIRONMENT=Production \
    # Plain HTTP inside the container; the reverse proxy terminates TLS. The endpoint
    # keeps the name "Https" from appsettings.json so this replaces it, not adds to it.
    Kestrel__Endpoints__Https__Url=http://+:8080 \
    ASPNETCORE_HTTP_PORTS= \
    WebSettings__EnableHttpsRedirect=false \
    WebSettings__UseDebugProvider=false \
    # Client IP from the proxy's X-Forwarded-For (rate limiting, SIEM). Only the proxy
    # may reach port 8080: see docs/Deployment.md#docker.
    ASPNETCORE_FORWARDEDHEADERS_ENABLED=true \
    # LDAP provider, validated at startup (LdapHostnames, BaseDn, ServiceAccountDn,
    # ServiceAccountPassword are required; a missing one stops the container).
    PasswordChangeOptions__ProviderMode=Ldap \
    PasswordChangeOptions__UseAutomaticContext=false \
    AdminSettings__Enabled=false \
    AdminSettings__KeyStorePath=/var/lib/passreset/keys \
    ClientSettings__Branding__AssetRoot=/var/lib/passreset/brand \
    # Logs go to stdout; the file sink writes to the /tmp tmpfs only.
    Serilog__WriteTo__1__Args__path=/tmp/passreset-.log \
    Serilog__WriteTo__1__Args__retainedFileCountLimit=1 \
    # Docker/Compose secrets: one file per setting, named like its env var.
    PASSRESET_SECRETS_DIR=/run/secrets

USER $APP_UID
EXPOSE 8080
VOLUME ["/var/lib/passreset/keys", "/var/lib/passreset/brand"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD curl -fsS -o /dev/null http://127.0.0.1:8080/api/health || exit 1

ENTRYPOINT ["dotnet", "PassReset.Web.dll"]
