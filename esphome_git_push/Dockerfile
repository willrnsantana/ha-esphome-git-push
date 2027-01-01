ARG BUILD_FROM
FROM $BUILD_FROM

RUN apk add --no-cache git openssh-client gnupg inotify-tools curl jq

# Date and time in every log line.
ENV LOG_TIMESTAMP="%Y-%m-%d %T"

COPY run.sh /run.sh
RUN chmod a+x /run.sh

CMD [ "/run.sh" ]
