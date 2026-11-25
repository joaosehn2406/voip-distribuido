# --- build ---
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY src/AudioRelay/AudioRelay.csproj src/AudioRelay/
RUN dotnet restore src/AudioRelay/AudioRelay.csproj
COPY src/AudioRelay/ src/AudioRelay/
RUN dotnet publish src/AudioRelay/AudioRelay.csproj -c Release -o /app --no-restore

# --- runtime: só o runtime do .NET (sem ASP.NET); a API de controle é um TcpListener ---
FROM mcr.microsoft.com/dotnet/runtime:10.0
WORKDIR /app
COPY --from=build /app .

# O Terraform define NODE_ID e a faixa de cada nó (media-1: 10000-10039, media-2: 10100-10139)
ENV NODE_ID=media-1 \
    PORT_MIN=10000 \
    PORT_MAX=10039 \
    MEDIA_NODES_TABLE=media-nodes \
    HEARTBEAT_SECONDS=5 \
    IDLE_TIMEOUT_SECONDS=90
EXPOSE 10000-10039/udp 10000/tcp
USER $APP_UID

# /health fica em TCP na porta de controle (padrão: PORT_MIN). bash explícito: o /bin/sh não abre /dev/tcp
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
  CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/${CONTROL_PORT:-$PORT_MIN} && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]

ENTRYPOINT ["dotnet", "AudioRelay.dll"]
