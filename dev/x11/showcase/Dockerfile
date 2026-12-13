FROM quiver-x11-showcase-base
USER root
RUN apt-get update && apt-get install -y --no-install-recommends python3-pylsp \
    && rm -rf /var/lib/apt/lists/*
USER quiver
