FROM arca-agent:dev
USER root
RUN apk add --no-cache openssh-server && sed -i 's/^postgres:/arca:/' /etc/passwd && passwd -d arca && mkdir -p /run/sshd
ENTRYPOINT ["/usr/sbin/sshd","-D","-e","-f","/etc/arca.conf"]
