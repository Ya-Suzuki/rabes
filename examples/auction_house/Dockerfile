# リポジトリ直下から作る（rabes-core と rabes-rails を path で参照するため）
#   docker build -f examples/auction_house/Dockerfile .
FROM rubylang/ruby:4.1-dev-noble

RUN apt-get update && apt-get install -y --no-install-recommends libpq-dev libyaml-dev tzdata \
    && rm -rf /var/lib/apt/lists/*

ENV RAILS_ENV=production BUNDLE_WITHOUT=development:test BUNDLE_FROZEN=true
WORKDIR /rabes
COPY rabes-core rabes-core
COPY rabes-rails rabes-rails
COPY examples/auction_house/Gemfile examples/auction_house/Gemfile.lock examples/auction_house/

WORKDIR /rabes/examples/auction_house
RUN bundle install
COPY examples/auction_house .
RUN SECRET_KEY_BASE=build bin/rails assets:precompile

EXPOSE 3000
CMD ["bin/start"]
