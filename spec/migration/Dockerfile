FROM placeos/crystal:latest

WORKDIR /app

COPY . /app

# Keep test migrations identical to the reviewed runtime models.
RUN git clone --branch PPT-526-partner-client https://github.com/PlaceOS/models \
    && git -C models checkout 04f205539c1d8be9637c54c1360f8950e4134e99 \
    && mv ./models/migration/db ./db

ENV PATH /app/bin:$PATH

RUN shards build

ENTRYPOINT [ "/app/run.sh" ]
