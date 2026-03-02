FROM nginx:1.25-alpine

RUN apk add --no-cache openssl

COPY nginx/generate-certs.sh /docker-entrypoint.d/10-generate-certs.sh
COPY nginx/s3-proxy.conf /etc/nginx/conf.d/s3-proxy.conf

# Remove default server block
RUN rm -f /etc/nginx/conf.d/default.conf

RUN chmod +x /docker-entrypoint.d/10-generate-certs.sh

EXPOSE 443
