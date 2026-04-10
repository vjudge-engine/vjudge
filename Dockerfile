# =============================================================================
# Stage 1: Builder — compile native gems and aglio docs generator
# =============================================================================
FROM ruby:2.7-slim AS builder

ENV GEM_HOME="/opt/.gem"
ENV PATH="/opt/.gem/bin:$PATH"

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      build-essential \
      libpq-dev \
      nodejs \
      npm && \
    rm -rf /var/lib/apt/lists/* && \
    echo "gem: --no-document" > /root/.gemrc && \
    gem install bundler:2.1.4 && \
    npm install -g --unsafe-perm aglio@2.3.0

WORKDIR /api
COPY Gemfile* ./
RUN RAILS_ENV=production bundle

# =============================================================================
# Stage 2: Production — runtime only, no compilers
# =============================================================================
FROM ruby:2.7-slim AS production

ENV VJUDGE_HOMEPAGE="https://github.com/codingdud/vjudge"
LABEL homepage=$VJUDGE_HOMEPAGE

ENV VJUDGE_SOURCE_CODE="https://github.com/codingdud/vjudge"
LABEL source_code=$VJUDGE_SOURCE_CODE

ENV VJUDGE_MAINTAINER="akanoob"
LABEL maintainer=$VJUDGE_MAINTAINER

ENV GEM_HOME="/opt/.gem"
ENV PATH="/opt/.gem/bin:$PATH"

# Runtime-only dependencies (no build-essential, no npm)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      cron \
      libpq5 \
      nodejs \
      sudo && \
    rm -rf /var/lib/apt/lists/*

# Copy pre-built gems and aglio from builder
COPY --from=builder /opt/.gem /opt/.gem
COPY --from=builder /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=builder /usr/local/bin/aglio /usr/local/bin/aglio

EXPOSE 2358

WORKDIR /api

COPY cron /etc/cron.d
RUN cat /etc/cron.d/* | crontab -

COPY . .

# Strip Windows CRLF from all shell scripts and Ruby binstubs
RUN find /api -type f \( -name '*.sh' -o -name '*.rb' -o -path '*/bin/*' -o -path '*/scripts/*' -o -path '*/cron/*' \) \
      -exec sed -i 's/\r$//' {} \;

# Create non-root user (matches base image UID)
RUN useradd -u 1000 -m -r judge0 && \
    echo "judge0 ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers && \
    chown -R judge0: /api/tmp/ /api/Gemfile.lock

USER judge0

ENV VJUDGE_VERSION="1.13.1-vjudge"
LABEL version=$VJUDGE_VERSION

ENTRYPOINT ["/api/docker-entrypoint.sh"]
CMD ["/api/scripts/server"]


FROM production AS development

CMD ["sleep", "infinity"]
