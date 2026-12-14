# Simulated balena device for load tests (see README "Load test"): registers with a provisioning
# key, keeps a real OpenVPN tunnel, serves a hello-world page on port 80 (public device URL) and
# talks to the API like a Supervisor (target state polls, state reports, logs). ~10 MB RAM.
FROM alpine:3.22

RUN apk add --no-cache openvpn curl jq busybox-extras ca-certificates tini

COPY sim-device.sh /usr/local/bin/sim-device
RUN chmod 755 /usr/local/bin/sim-device

VOLUME /data
EXPOSE 80
# needs NET_ADMIN + /dev/net/tun (docker: --cap-add NET_ADMIN --device /dev/net/tun; Kubernetes: privileged)
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/sim-device"]
