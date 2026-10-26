# calcount-gitops

Deployment files for the Calorie Bot. For now only the local stack; Kustomize, Strimzi, CloudNativePG and
Argo CD manifests come next.

## Run everything locally

Needs Docker. Secrets go into `.env`, which git ignores:

```
cp .env.example .env     # then fill in ANTHROPIC_API_KEY and TELEGRAM_BOT_TOKEN
docker compose --profile apps up -d --build
docker compose --profile apps logs -f bot-gateway nutrition-worker food-service
```

Then write to your bot in Telegram. The gateway uses long polling (profile `local`), so no public URL or
webhook is needed.

| What | Where |
| --- | --- |
| food-service | http://localhost:8080 (`/actuator/health`, `/v3/api-docs.yaml`) |
| nutrition-worker | http://localhost:8081/actuator/health |
| bot-gateway | http://localhost:8082/actuator/health |
| Postgres | `localhost:5432`, database, user and password `calories` |
| Kafka | `localhost:9092` |

Without a key the parts that need it fail on their own: without `ANTHROPIC_API_KEY` free-text and photo
meals answer with an error, but `/today`, `/undo` and barcode messages still work.

### Infrastructure only, services from the IDE

```
docker compose up -d                       # Postgres, Kafka and the topics
cd ../calcount-food-service  && SPRING_PROFILES_ACTIVE=local ./gradlew bootRun
cd ../calcount-nutrition-worker && SERVER_PORT=8081 ANTHROPIC_API_KEY=... ./gradlew bootRun
cd ../calcount-bot-gateway   && SPRING_PROFILES_ACTIVE=local SERVER_PORT=8082 TELEGRAM_BOT_TOKEN=... ./gradlew bootRun
```

Use Java 25. The three services all default to port 8080, hence `SERVER_PORT`.

### Reset

```
docker compose --profile apps down        # stop, keep the data
docker compose --profile apps down -v     # stop and delete the database
```

The images are built from the sibling checkouts because `messages-schema` is not published yet.
