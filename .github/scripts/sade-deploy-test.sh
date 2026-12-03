#!/usr/bin/env bash
set -euo pipefail

module=${SADE_MODULE:?}
case "$module" in
  catalog-service) route=/api/products ;;
  order-service) route=/api/orders ;;
  *) printf 'Unknown test module %s\n' "$module" >&2; exit 1 ;;
esac
network="sade-bookstore-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
name="$network-$module"
work="$RUNNER_TEMP/$name"
jars=("$GITHUB_WORKSPACE/$module/target/$module"-*.jar)
[[ ${#jars[@]} == 1 && -f "${jars[0]}" ]]
mkdir -m 700 "$work"

docker network inspect "$network" >/dev/null 2>&1 || docker network create "$network" >/dev/null
db_password=$(openssl rand -hex 16)
docker run -d --name "$name-db" --network "$network" --network-alias "$module-db" \
  -e POSTGRES_USER=bookstore -e "POSTGRES_PASSWORD=$db_password" -e POSTGRES_DB=bookstore \
  postgres:18-alpine >/dev/null
for _ in {1..45}; do
  if docker exec "$name-db" pg_isready -U bookstore -d bookstore >/dev/null 2>&1; then break; fi
  sleep 1
done
docker exec "$name-db" pg_isready -U bookstore -d bookstore >/dev/null

options=(-e MANAGEMENT_SERVER_PORT=9090)
if [[ "$module" == order-service ]]; then
  rabbit_password=$(openssl rand -hex 16)
  docker run -d --name "$name-rabbitmq" --network "$network" --network-alias rabbitmq \
    --hostname rabbitmq --user 999:999 \
    --tmpfs /var/lib/rabbitmq:rw,nosuid,nodev,mode=0700,uid=999,gid=999 \
    -e RABBITMQ_DEFAULT_USER=bookstore -e "RABBITMQ_DEFAULT_PASS=$rabbit_password" \
    rabbitmq:4.0.4-management >/dev/null
  for _ in {1..60}; do
    if docker exec "$name-rabbitmq" rabbitmq-diagnostics -q check_port_connectivity >/dev/null 2>&1; then break; fi
    sleep 1
  done
  docker exec "$name-rabbitmq" rabbitmq-diagnostics -q check_port_connectivity >/dev/null
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$work/private.pem" 2>/dev/null
  openssl pkey -in "$work/private.pem" -pubout -out "$work/public.pem"
  unlink "$work/private.pem"
  options+=(
    -e RABBITMQ_HOST=rabbitmq -e RABBITMQ_USERNAME=bookstore -e "RABBITMQ_PASSWORD=$rabbit_password"
    -e ORDERS_CATALOG_SERVICE_URL=http://catalog-service:8081
    -e SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI=
    -e SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_PUBLIC_KEY_LOCATION=file:/test-public.pem
    --mount "type=bind,source=$work/public.pem,target=/test-public.pem,readonly"
  )
fi

docker run -d --name "$name-app" --network "$network" --network-alias "$module" -p '127.0.0.1::9090' \
  --mount "type=bind,source=${jars[0]},target=/app.jar,readonly" \
  -e "DB_URL=jdbc:postgresql://$module-db:5432/bookstore" -e DB_USERNAME=bookstore -e "DB_PASSWORD=$db_password" \
  -e MANAGEMENT_SERVER_ADDRESS=0.0.0.0 \
  -e MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE=health,mappings \
  "${options[@]}" \
  eclipse-temurin@sha256:69c2a26e9894016e274c880fa542956d005b3755f84db765145185e87405bd89 java -jar /app.jar >/dev/null

address=$(docker port "$name-app" 9090/tcp)
[[ "$address" =~ ^127\.0\.0\.1:[0-9]+$ ]]
url="http://$address/actuator/mappings"
for _ in {1..90}; do
  if curl --disable -fsS --max-time 3 "$url" -o "$work/mappings.json"; then break; fi
  if [[ $(docker inspect -f '{{.State.Running}}' "$name-app") == false ]]; then
    docker logs "$name-app" 2>&1 | tail -35
    exit 1
  fi
  sleep 1
done
jq -e --arg route "$route" 'any(.. | objects | .requestMappingConditions? // empty;
  ((.patterns // []) | index($route)) != null)' "$work/mappings.json" >/dev/null
docker cp "$name-app:/app.jar" "$work/running.jar"
cmp "${jars[0]}" "$work/running.jar"
printf 'jar=%s\nmappings-url=%s\n' "$work/running.jar" "$url" >> "$GITHUB_OUTPUT"
printf '%s registered %s and deployed the CI JAR.\n' "$module" "$route"
