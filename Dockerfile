FROM httpd:2.4.72

# Metadata labels
LABEL maintainer="vaggeliskls <https://github.com/vaggeliskls>"
LABEL description="A WebDAV server running on Apache httpd, configured for non-root execution."
LABEL license="MIT"

# gettext-base: envsubst for the config templates. ca-certificates is listed
# explicitly because --no-install-recommends would otherwise drop it, and
# HTTPS calls to an OIDC provider or LDAPS server need it.
RUN apt-get update && apt-get install -y --no-install-recommends \
        gettext-base libapache2-mod-auth-openidc curl ca-certificates && \
    rm -rf /var/lib/apt/lists/*

# Create a non-root user and group. The IDs are fixed because the Helm chart
# (runAsUser / fsGroup) and existing data volumes rely on 999.
RUN groupadd -r -g 999 webuser && useradd -r -u 999 -g webuser webuser

# Create necessary directories and adjust ownership
# Only the paths the server writes at runtime belong to the non-root user:
# generated config (conf), the pid file (logs) and the data. Binaries and
# modules stay root-owned so a compromised server process cannot replace them.
RUN mkdir -p "/var/www/html" && \
    mkdir -p "/var/lib/dav/data" && \
    ln -s /usr/lib/apache2/modules/mod_auth_openidc.so /usr/local/apache2/modules/mod_auth_openidc.so && \
    chown -R webuser:webuser "/var/www/html" "/var/lib/dav" \
        "/usr/local/apache2/conf" "/usr/local/apache2/logs"

# Uncomment necessary LoadModule lines in httpd.conf
RUN for i in \
    authn_core authn_file authz_core authz_user \
    ldap authnz_ldap ssl auth_basic auth_digest authn_dbm \
    alias headers mime setenvif reqtimeout \
    dav dav_fs; \
    do \
    sed -i -e "/^#LoadModule ${i}_module.*/s/^#//" /usr/local/apache2/conf/httpd.conf; \
    done

# Enable Icons    
RUN sed -i '/httpd-autoindex.conf/s/^#//' conf/httpd.conf;

# Copy the new configuration files into the container
COPY ./webdav.conf /usr/local/apache2/conf/webdav.conf.template
COPY ./virtualhost.conf /usr/local/apache2/conf/virtualhost.conf.template

# Change ports in the Apache configuration to higher ports
# Suppress the "could not determine FQDN" startup warning
RUN sed -i 's/Listen 80/Listen 8080/' /usr/local/apache2/conf/httpd.conf && \
    sed -i 's/Listen 443/Listen 8443/' /usr/local/apache2/conf/httpd.conf && \
    echo "ServerName localhost" >> /usr/local/apache2/conf/httpd.conf

# Copy the entrypoint script into the container
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
# Make the entrypoint script executable
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

# Allow running as an arbitrary UID with GID 0 (e.g. OpenShift). Done last so
# it also covers the copied templates and the httpd.conf edited above.
RUN chgrp -R 0 "/var/www/html" "/var/lib/dav" "/usr/local/apache2/conf" "/usr/local/apache2/logs" && \
    chmod -R g=u "/var/www/html" "/var/lib/dav" "/usr/local/apache2/conf" "/usr/local/apache2/logs"

# Expose the new higher ports
EXPOSE 8080/tcp 8443/tcp
# Switch to the non-root user
USER webuser
ENTRYPOINT [ "docker-entrypoint.sh" ]
CMD [ "httpd-foreground" ]
