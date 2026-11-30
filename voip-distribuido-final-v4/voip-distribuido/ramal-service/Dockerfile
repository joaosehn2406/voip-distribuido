# --- build ---
FROM maven:3.9-eclipse-temurin-21 AS build
WORKDIR /src
COPY pom.xml .
RUN mvn -B -q dependency:go-offline
COPY src ./src
# Testes unitários rodam no build (contrato do evento): imagem só sai se passarem
RUN mvn -B -q package

# --- runtime ---
FROM eclipse-temurin:21-jre
WORKDIR /app
RUN useradd --system --uid 10001 ramal
COPY --from=build /src/target/ramal-service.jar app.jar
USER ramal

ENV PORT=8080
EXPOSE 8080

# bash explícito: o /bin/sh da imagem (dash) não abre /dev/tcp
HEALTHCHECK --interval=15s --timeout=5s --start-period=40s --retries=3 \
  CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/${PORT} && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]

ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75", "-jar", "/app/app.jar"]
