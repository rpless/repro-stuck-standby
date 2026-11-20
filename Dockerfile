FROM openbao/openbao:2.7.3

USER root
RUN apk add --no-cache curl iptables

COPY openbao.hcl /openbao/config/openbao.hcl

EXPOSE 8200 8201
ENTRYPOINT ["bao", "server", "-config=/openbao/config/openbao.hcl"]
