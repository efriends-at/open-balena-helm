# Simulated balena device for load tests (see README "Load test"): registers with a provisioning
# key, keeps a real OpenVPN tunnel, serves a hello-world page on port 80 (public device URL) and
# talks to the API like a Supervisor (target state polls, state reports, logs). ~10 MB RAM.
FROM alpine:3.22

# iproute2 + iptables: network namespaces for DEVICES_PER_POD > 1 (sim-entry)
RUN apk add --no-cache openvpn curl jq busybox-extras ca-certificates tini iproute2 iptables

COPY sim-device.sh /usr/local/bin/sim-device
COPY sim-entry.sh /usr/local/bin/sim-entry
RUN chmod 755 /usr/local/bin/sim-device /usr/local/bin/sim-entry

VOLUME /data
EXPOSE 80
# one device: NET_ADMIN + /dev/net/tun (docker: --cap-add NET_ADMIN --device /dev/net/tun);
# several (DEVICES_PER_POD > 1, network namespaces) or Kubernetes: privileged
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/sim-entry"]
