FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY src/Central.Api/Central.Api.csproj src/Central.Api/
RUN dotnet restore src/Central.Api/Central.Api.csproj
COPY src/Central.Api/ src/Central.Api/
RUN dotnet publish src/Central.Api/Central.Api.csproj -c Release -o /app --no-restore

FROM mcr.microsoft.com/dotnet/aspnet:10.0
WORKDIR /app
COPY --from=build /app .
ENV ASPNETCORE_HTTP_PORTS=8080
EXPOSE 8080
USER $APP_UID
ENTRYPOINT ["dotnet", "Central.Api.dll"]
