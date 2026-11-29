FROM hexpm/elixir:1.20.4-erlang-29.1.2-debian-bookworm-20261027-slim AS build

ENV MIX_ENV=prod
WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
RUN mix deps.get --only prod && mix deps.compile

COPY lib lib
COPY rel rel
RUN sed -i 's/\r$//' rel/*.eex && mix compile && mix release
RUN mix compile && mix release

FROM debian:bookworm-20261027-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

ENV LANG=en_US.UTF-8 \
    MIX_ENV=prod \
    CLUSTER_STRATEGY=gossip \
    RELEASE_DISTRIBUTION=name \
    RELEASE_COOKIE=some_cookie

WORKDIR /app
COPY --from=build /app/_build/prod/rel/iasc_elixir_horde_minimal_example ./

CMD ["sh", "-c", "RELEASE_NODE=vuelos@$(hostname -i) exec bin/iasc_elixir_horde_minimal_example start"]