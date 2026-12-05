FROM placeos/crystal:latest

WORKDIR /app

COPY . /app

# Keep test migrations identical to the reviewed runtime models.
RUN git clone --branch v9.126.0 --depth 1 https://github.com/PlaceOS/models \
    && mv ./models/migration/db ./db

ENV PATH /app/bin:$PATH

RUN shards build

ENTRYPOINT [ "/app/run.sh" ]
