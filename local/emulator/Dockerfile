# AWS Emulator container for the local AWS-API acceptance layer (ADR-0002 Layer 2).
#
# Source: https://docs.aws.amazon.com/emulator/latest/userguide/getting-started-docker.html
# accessed 2026-11-25. The only change from the documented Dockerfile is the
# package architecture: this project's machines are Apple silicon, so the
# aarch64 package is installed. The documented x86_64 line would install a
# binary this host cannot execute.
#
# Build context is this directory:
#   docker build -t aegis-aws-emulator:local local/emulator

FROM public.ecr.aws/amazonlinux/amazonlinux:2023-minimal

ADD https://downloads.aws.com/aws-emulator/packages/aws-emulator/LTS/latest/aws-emulator-aarch64.rpm /tmp/aws-emulator.rpm
RUN rpm -i /tmp/aws-emulator.rpm && rm /tmp/aws-emulator.rpm \
    && mkdir -p /home/emulator && chown 1000 /home/emulator
USER 1000
ENV HOME=/home/emulator EMULATOR_BIND_ADDRESS=0.0.0.0
ENTRYPOINT ["aws-emulator"]
