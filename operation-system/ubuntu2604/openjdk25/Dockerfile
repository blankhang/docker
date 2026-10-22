FROM blankhang/ubuntu2604
LABEL maintainer="blankhang <blankhang@gmail.com>" \
      version="1.0" \
      description="ubuntu26.04 with openjdk25 and chinese language and CST GMT+8 timezone support"

RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -qqy --no-install-recommends \
      openjdk-25-jdk ca-certificates ca-certificates-java \
 && rm -f /etc/ssl/certs/java/cacerts \
 && update-ca-certificates --fresh \
 && test -s /etc/ssl/certs/java/cacerts \
 && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
