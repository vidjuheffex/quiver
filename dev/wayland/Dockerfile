# A real Wayland client nested inside a capturable X11 desktop.
FROM debian:trixie-slim
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates git make gcc pkg-config file rsync \
    emacs-pgtk libgtk-3-dev libcairo2-dev \
    weston wayland-utils dbus-daemon fonts-dejavu-core xkb-data \
    xvfb openbox x11-utils x11vnc novnc websockify xdotool scrot \
    python3 python3-cairo python3-pil \
    && rm -rf /var/lib/apt/lists/*
RUN emacs -Q --batch --eval "(unless (and (string-prefix-p \"30.1\" emacs-version) (fboundp 'module-load)) (error \"Expected Emacs 30.1 with dynamic modules\"))" \
    && useradd -m -s /bin/bash quiver \
    && mkdir -p /work/quiver && chown -R quiver:quiver /work
COPY dev/wayland/start.sh /usr/local/bin/quiver-wayland-lab
RUN chmod 755 /usr/local/bin/quiver-wayland-lab
USER quiver
WORKDIR /work/quiver
ENTRYPOINT ["/usr/local/bin/quiver-wayland-lab"]
CMD ["desktop"]
