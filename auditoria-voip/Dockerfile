# --- build: compila as gems nativas ---
FROM ruby:3.3.6-slim AS build

RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY Gemfile Gemfile.lock ./
RUN bundle install

# --- runtime: sem compilador, usuário sem privilégios ---
FROM ruby:3.3.6-slim
RUN useradd --system --uid 10001 rails
WORKDIR /app
COPY --from=build /usr/local/bundle /usr/local/bundle
COPY --chown=rails:rails . .
USER rails

ENTRYPOINT ["/app/bin/docker-entrypoint"]
EXPOSE 3000
CMD ["./bin/rails", "server", "-b", "0.0.0.0"]
