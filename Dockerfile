FROM openbao/openbao:2.7.4

USER root
RUN apk add --no-cache curl iptables iproute2

# If you build openbao locally and put the binary in this directory, you can test changes by uncommenting this line
# COPY --chmod=555 bao /usr/bin/bao
# ENV BAO_LOG_LEVEL=trace

COPY openbao.hcl /openbao/config/openbao.hcl

EXPOSE 8200 8201
ENTRYPOINT ["bao", "server", "-config=/openbao/config/openbao.hcl"]
