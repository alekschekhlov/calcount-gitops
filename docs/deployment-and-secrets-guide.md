# Деплой calcount: Kubernetes, Argo CD и секреты для новичков

Подробный обзор на русском для первого знакомства с проектом. Документ объясняет, что и где запущено, как код попадает в кластер, откуда берутся пароли и ключи и как их менять. Справочники на английском с полным списком команд: `kubernetes-walkthrough.md` (каждый инструмент и файл с нуля) и `ci-pipelines.md` (CI) в этой же папке.

Содержание:

1. Коротко о главном
2. Kubernetes в десяти минутах
3. Локальный кластер: kind
4. Операторы: Postgres и Kafka без ручной работы
5. GitOps и Argo CD
6. Как устроен репозиторий calcount-gitops
7. Как изменение доходит до кластера
8. Секреты: где лежат и как попадают в поды
9. Ротация секретов
10. Новый кластер с нуля
11. Шпаргалка и типичные проблемы

## 1. Коротко о главном

Деплой в этом проекте — это коммит в `main` репозитория `calcount-gitops`. Argo CD внутри кластера замечает коммит и приводит кластер в соответствие с git. Руками `kubectl apply` никто не делает.

Что разворачивается:

- **Три сервиса на Spring Boot 4.1 (Java 25)**:
  - `food-service` — единственный, кто пишет в Postgres: поиск продуктов, записи о еде, внешние источники (Open Food Facts, USDA). Его вызывают по HTTP остальные два сервиса.
  - `nutrition-worker` — читает запросы из Kafka, спрашивает Claude через Spring AI, считает нутриенты через food-service и пишет результат обратно в Kafka. Его никто не вызывает напрямую, поэтому у него нет Service.
  - `bot-gateway` — общается с Telegram: принимает сообщения, кладёт запросы в Kafka, отправляет ответы пользователю.
- **Kafka** — очередь сообщений между gateway и worker. Топики: `meals.requests.v1` (запросы, 3 партиции), `meals.results.v1` (ответы, 3 партиции), `meals.requests.dlq.v1` (сообщения, которые не удалось обработать, хранятся 30 дней). Ею управляет оператор Strimzi.
- **PostgreSQL 17** — база `calories`. Ею управляет оператор CloudNativePG.

Путь одного сообщения пользователя:

```
Telegram --> bot-gateway --(Kafka: meals.requests.v1)--> nutrition-worker --HTTP--> food-service --> Postgres
                 ^                                              |
                 +---------(Kafka: meals.results.v1)------------+
```

Каждый сервис живёт в своём git-репозитории, у каждого своя CI. Всё, что описывает кластер, лежит в `calcount-gitops`. Сейчас кластер один — локальный `kind` на Mac (`overlays/local`). Прод-оверлей ещё не сделан.

## 2. Kubernetes в десяти минутах

### Главная идея: желаемое состояние

Kubernetes работает по принципу «опиши желаемое — я добьюсь». Вы не пишете команды «запусти контейнер», а отправляете в кластер описание: «хочу 2 копии food-service с таким-то образом». Это описание называется объектом (resource) и пишется в YAML.

Внутри кластера работают **контроллеры** — программы, которые в бесконечном цикле сравнивают желаемое с реальным и исправляют разницу. Под упал — контроллер Deployment создаёт новый. Нода умерла — поды пересоздаются на другой. Этот цикл называется reconciliation loop, и на нём построено всё остальное: операторы, Argo CD, Sealed Secrets работают точно так же.

```
вы (kubectl / Argo CD) --YAML--> API-сервер --хранит--> etcd (база кластера)
                                     ^
                                     | следят и исправляют
                          контроллеры, scheduler, kubelet на нодах
```

Все команды `kubectl` и `helm` — это HTTPS-запросы к API-серверу. API-сервер проверяет объект и сохраняет его в etcd. Дальше в дело вступают контроллеры. Scheduler выбирает ноду для каждого нового пода, kubelet на этой ноде запускает контейнеры.

### Понятия

| Понятие | Что это | Где в проекте |
| --- | --- | --- |
| Кластер | Набор машин под управлением Kubernetes плюс API-сервер, через который с ним говорят | Локальный кластер `calcount` в Docker (раздел 3) |
| Нода | Одна машина кластера, на ней работают контейнеры | Одна нода `calcount-control-plane` — это Docker-контейнер на вашем Mac (arm64) |
| Namespace | Папка внутри кластера, чтобы разделять объекты | `calcount` — приложение и инфраструктура; `argocd`, `kube-system`, `strimzi-system`, `cnpg-system`, `local-path-storage` — служебные |
| Pod | Минимальная единица запуска: один или несколько контейнеров с общей сетью и общим IP | Например, `food-service-5d84f4c996-6khd6` |
| ReplicaSet | «Держи ровно N подов по этому шаблону». Его создаёт Deployment, руками с ним не работают | Средняя часть имени пода (`5d84f4c996`) — хэш шаблона ReplicaSet |
| Deployment | Управляет ReplicaSet'ами. При смене шаблона (например, тега образа) создаёт новый ReplicaSet и постепенно переводит поды на него — rolling update | `base/apps/*/deployment.yaml` |
| Job | Под, который выполняется до успешного завершения и останавливается | `food-service-migrate` — миграции Flyway |
| StatefulSet | Как Deployment, но поды получают постоянные имена и свои диски | Им пользуется Argo CD (`argocd-application-controller-0`). Kafka и Postgres операторы запускают своими способами |
| Service | Постоянное DNS-имя и виртуальный IP перед группой подов. Отправляет трафик только на готовые (ready) поды | `food-service:8080` — так worker и gateway находят food-service |
| ConfigMap | Обычные настройки, становятся переменными окружения контейнера | `base/apps/*/configmap.yaml`: адреса Kafka, Postgres и food-service |
| Secret | То же, что ConfigMap, но для паролей и ключей | `calcount-secrets`, `calories-db-app`, `ghcr-pull` |
| PVC / PV | Заявка на диск (PersistentVolumeClaim) и сам диск (PersistentVolume). Под удалили — диск остался | `calories-db-1` (1 Gi, Postgres), `data-0-calcount-kafka-main-0` (2 Gi, Kafka) |
| Probe | Проверки здоровья: startup, liveness (жив ли), readiness (готов ли принимать трафик) | `/actuator/health/liveness` и `/actuator/health/readiness` у каждого сервиса |
| Оператор и CRD | Программа в кластере, которая добавляет новый тип объекта (Custom Resource Definition) и умеет им управлять | Strimzi (`Kafka`, `KafkaNodePool`, `KafkaTopic`), CloudNativePG (`Cluster`), Sealed Secrets (`SealedSecret`), Argo CD (`Application`) |
| Helm | Менеджер пакетов для Kubernetes. Пакет (chart) — набор шаблонов YAML, настройки передаются через values-файл | Так ставятся операторы и сам Argo CD (`operators/*.yaml`, `argocd/values.yaml`) |
| Kustomize | Склейка YAML без шаблонов: база + патчи. Встроен в `kubectl` и Argo CD | `base/` и `overlays/` |

### Как устроен под одного сервиса

На примере `base/apps/food-service/deployment.yaml`. Внутри пода всё описано явно, это полезно читать:

- **Образ**: `ghcr.io/alekschekhlov/calcount/food-service:latest-placeholder`. Заглушку заменяет оверлей на настоящий тег (раздел 6).
- **`imagePullSecrets: ghcr-pull`** — образы в GHCR приватные, kubelet скачивает их с токеном из этого Secret.
- **Переменные окружения** приходят из двух мест. `envFrom: configMapRef` превращает каждый ключ ConfigMap в переменную. `env[].valueFrom.secretKeyRef` берёт отдельный ключ из Secret: например, `SPRING_DATASOURCE_PASSWORD` ← `calories-db-app/password`. Spring Boot читает переменные окружения как обычные свойства: `SPRING_DATASOURCE_URL` = `spring.datasource.url`.
- **`resources`**. `requests` (250m CPU, 512 Mi памяти) — сколько scheduler резервирует для пода на ноде. `limits.memory` (768 Mi) — потолок: контейнер, который его превысит, убивается (`OOMKilled`). Лимита по CPU нет намеренно: при нехватке CPU под просто замедляется, а не убивается. `JAVA_TOOL_OPTIONS=-XX:MaxRAMPercentage=60` говорит JVM брать под кучу 60 % лимита.
- **Пробы**:
  - `startupProbe` — пока JVM стартует, проверяет liveness каждые 5 с, до 30 раз (до 150 с). Пока она не прошла, две другие не работают. Без неё медленный старт выглядел бы как зависание, и контейнер перезапускался бы по кругу.
  - `livenessProbe` — каждые 10 с. Три провала подряд — контейнер перезапускается. Базу не проверяет специально: если упал Postgres, перезапуск сервиса не поможет.
  - `readinessProbe` — каждые 5 с, включает проверку базы. Провал — под убирается из Service и не получает трафик, но не перезапускается.
- **Безопасность (`securityContext`)**: запуск от пользователя 10001 (он создан в Dockerfile), запрет root, файловая система только для чтения (писать можно лишь в `/tmp`, это `emptyDir`), все Linux capabilities сброшены, стандартный seccomp-фильтр системных вызовов.
- **`terminationGracePeriodSeconds`** — сколько времени есть у пода после SIGTERM, чтобы завершить текущую работу: 40 с у food-service и gateway, 60 с у worker (запрос к Claude может идти до 30 с). По истечении приходит SIGKILL.

### Три вещи, которые новички узнают на собственном опыте

- **Секрет не зашифрован.** В Secret значение хранится в base64, это просто кодировка. Любой, кто может читать секреты в namespace, видит пароль: `kubectl get secret calories-db-app -n calcount -o jsonpath='{.data.password}' | base64 -d`.
- **Переменные окружения читаются при старте.** Если изменить ConfigMap или Secret, уже работающие поды этого не увидят. Их нужно перезапустить: `kubectl rollout restart deploy/<имя> -n calcount`.
- **Правда — в кластере, а не в файлах.** YAML на диске — это лишь способ описать объект. Пока его не отправили в кластер (руками или через Argo CD), он ничего не меняет. И наоборот: изменение, сделанное в кластере руками, в git не появится (а Argo CD его отменит, раздел 5).

## 3. Локальный кластер: kind

**kind** (Kubernetes IN Docker) запускает Kubernetes без виртуальных машин. Каждая «нода» — это обычный Docker-контейнер из образа `kindest/node`. Внутри контейнера работают systemd, containerd (свой движок контейнеров), kubelet и компоненты control plane. Наши поды — это контейнеры внутри контейнера-ноды.

Кластер создан одной командой:

```
kind create cluster --config kind/cluster.yaml
```

Что она делает по шагам:

1. Читает `kind/cluster.yaml` и скачивает образ ноды (у нас `kindest/node:v1.37.0`).
2. Запускает контейнер с именем `<имя кластера>-<роль>`, то есть `calcount-control-plane`.
3. Внутри контейнера выполняет `kubeadm init` — стандартный установщик Kubernetes. Он поднимает etcd, API-сервер, scheduler и controller-manager. Патч из `kubeadmConfigPatches` подмешивается в конфиг kubeadm.
4. Ставит сетевой плагин `kindnet` (поды получают IP вида `10.244.0.x`) и `local-path-provisioner` (StorageClass `standard`: каждый PVC становится папкой внутри ноды).
5. Записывает в `~/.kube/config` контекст `kind-calcount` с адресом API и сертификатом. Поэтому `kubectl` сразу подключается к этому кластеру.

Что задаёт `kind/cluster.yaml`:

| Часть файла | Значение |
| --- | --- |
| `name: calcount` | Имя кластера. Отсюда имя контейнера `calcount-control-plane` и контекст `kind-calcount` |
| `nodes: - role: control-plane` | Одна нода. Control plane — роль «мозга» кластера (API, scheduler, etcd). В кластере из одной ноды она же запускает наши поды. Отдельных worker-нод нет |
| `node-labels: "ingress-ready=true"` | Метка на ноде. Её будет искать ingress-контроллер, когда он появится. Сейчас ни на что не влияет |
| `extraPortMappings` 80 и 443 | Проброс портов вашего Mac внутрь контейнера-ноды — заготовка под ingress |

Как это выглядит в Docker:

```
$ docker ps
calcount-control-plane  kindest/node:v1.37.0  Up 3 weeks
  0.0.0.0:80->80, 0.0.0.0:443->443, 127.0.0.1:51272->6443
```

Порт 6443 — это API-сервер Kubernetes. Docker пробрасывает его на случайный локальный порт (здесь 51272), и именно этот адрес записан в `~/.kube/config`.

Полезные команды:

```
kind get clusters                                   # список кластеров kind
kubectl config current-context                      # должен быть kind-calcount
kubectl get nodes                                   # одна нода, Ready
docker exec calcount-control-plane crictl ps        # контейнеры внутри ноды (их не видно в docker ps)
docker exec calcount-control-plane ls /var/local-path-provisioner   # диски Postgres и Kafka
```

Что сохраняется, а что нет:

| Действие | Данные целы? |
| --- | --- |
| Перезагрузка Mac, `docker stop` / `docker start calcount-control-plane`, удаление пода | Да — тот же контейнер, те же диски |
| `kind delete cluster --name calcount` | **Нет**: удаляется контейнер вместе с базой, Kafka, всеми Secret и приватным ключом Sealed Secrets |
| Docker Desktop «Reset to factory» / «Clean / Purge data» | Нет |

Бэкапов базы нет. Для прода понадобятся плановые бэкапы CloudNativePG в объектное хранилище.

## 4. Операторы: Postgres и Kafka без ручной работы

Kubernetes умеет запускать поды, но не знает, как правильно эксплуатировать Kafka или PostgreSQL: диски, пароли, обновления, переключение на реплику. **Оператор** — программа в кластере, в которую зашито это знание. Вы пишете несколько строк («хочу Postgres 17, одна копия, диск 1 Gi»), оператор создаёт и поддерживает всё остальное.

Операторы ставятся через Helm, один раз на новый кластер (раздел 10). Вместе с оператором ставятся его CRD — после этого API Kubernetes понимает новые типы объектов: `kubectl get crd | grep -E "strimzi|cnpg|sealed"`.

### CloudNativePG: `base/infra/postgres.yaml`

Мы пишем один объект `Cluster` с именем `calories-db`: одна копия (`instances: 1`), образ `postgresql:17`, диск 1 Gi, при первом старте создать базу `calories` с владельцем `calories`. Оператор по этому описанию создаёт:

| Что | Имя | Зачем |
| --- | --- | --- |
| Под с Postgres | `calories-db-1` | Сама база |
| PVC | `calories-db-1` | Диск с данными |
| Service | `calories-db-rw` | Всегда ведёт на primary (чтение и запись) — его использует food-service |
| Service | `calories-db-ro`, `calories-db-r` | Только реплики / любые копии. С одной копией не нужны |
| Secret | `calories-db-app` | Сгенерированные логин и пароль пользователя `calories` (и готовые URI для подключения) |

Пароль базы никто не придумывает и не вводит: оператор генерирует его сам. В git его нет.

### Strimzi: `base/infra/kafka.yaml` и `topics.yaml`

- `Kafka` с именем `calcount-kafka`, версия 4.2.2, режим KRaft (без ZooKeeper). Один listener `plain` на порту 9092, только внутри кластера, без TLS и логина.
- `KafkaNodePool` с именем `main`: одна нода, которая одновременно controller (управляет кластером Kafka) и broker (хранит сообщения). Диск 2 Gi, `deleteClaim: false` — при удалении Kafka диск остаётся.
- Так как брокер один, все настройки репликации стоят в 1.
- `KafkaTopic` — три топика. Topic operator (часть `entityOperator`) превращает их в настоящие топики Kafka.

Strimzi создаёт под `calcount-kafka-main-0`, Service `calcount-kafka-kafka-bootstrap` (адрес для подключения клиентов) и под `calcount-kafka-entity-operator`. По умолчанию Strimzi следит только за своим namespace, поэтому в `operators/strimzi-values.yaml` указано `watchNamespaces: [calcount]`.

### Как сервисы находят Postgres и Kafka

Операторы ничего не сообщают приложениям. Мы сами прописали адреса в ConfigMap. Это работает, потому что операторы строят имена по фиксированным правилам из имени, которое выбрали мы:

| Что нужно | Где написано | Откуда имя |
| --- | --- | --- |
| Адрес Postgres | `food-service/configmap.yaml`: `jdbc:postgresql://calories-db-rw:5432/calories` | `<имя Cluster>-rw` |
| Логин и пароль базы | `food-service/deployment.yaml`: `secretKeyRef` → `calories-db-app` | `<имя Cluster>-app` |
| Адрес Kafka | ConfigMap worker и gateway: `calcount-kafka-kafka-bootstrap:9092` | `<имя Kafka>-kafka-bootstrap` |
| Адрес food-service | ConfigMap worker и gateway: `http://food-service:8080` | Наш Service `food-service` |

Короткое имя вроде `calories-db-rw` работает, потому что CoreDNS внутри кластера разрешает имена Service в пределах namespace. Полное имя — `calories-db-rw.calcount.svc.cluster.local`.

Ловушка: если переименовать `calories-db` или `calcount-kafka`, ConfigMap придётся поправить вручную — никто это не проверяет.

## 5. GitOps и Argo CD

### Что такое GitOps

GitOps значит: желаемое состояние кластера хранится в git, а специальная программа приводит кластер в соответствие с ним. В нашем проекте эта программа — Argo CD. Он сам работает внутри кластера в namespace `argocd`.

```
без Argo CD:  вы --kubectl apply--> кластер
с Argo CD:    вы --git push--> GitHub <--следит-- Argo CD (в кластере) --применяет--> кластер
```

Зачем это нужно:

- **История.** Каждое изменение кластера — коммит с автором и описанием.
- **Ревью.** Изменения можно проходить через pull request.
- **Откат.** `git revert` — и кластер возвращается к прошлому состоянию.
- **Воспроизводимость.** Кластер можно пересобрать с нуля из репозитория (плюс несколько ручных шагов, раздел 10).
- **Безопасность.** Кластеру не нужно открывать доступ из CI: Argo CD сам ходит в GitHub (модель pull, а не push). У CI нет ключей от кластера.

### Из чего состоит Argo CD

Ставится Helm-чартом 10.18.0 (Argo CD v3.6.1) с настройками из `argocd/values.yaml`:

| Под | Что делает |
| --- | --- |
| `argocd-repo-server` | Клонирует git-репозиторий и запускает Kustomize на нужной папке — получает итоговый YAML |
| `argocd-application-controller-0` | Сравнивает этот YAML с тем, что есть в кластере, и применяет разницу |
| `argocd-server` | Веб-интерфейс и API |
| `argocd-redis` | Кэш для остальных частей |

Выключены для экономии памяти: Dex (вход через внешних провайдеров), уведомления и ApplicationSet-контроллер. `server.insecure: true` — UI внутри кластера отдаётся по обычному HTTP. Снаружи мы попадаем в него через туннель `kubectl port-forward`.

### Доступ к приватному репозиторию: deploy key

`calcount-gitops` — приватный репозиторий, поэтому Argo CD нужен ключ. Используется **deploy key** — SSH-ключ, привязанный к одному репозиторию и дающий только чтение:

1. Пара ключей создаётся `ssh-keygen -t ed25519` вне репозитория.
2. Публичная часть регистрируется в GitHub: `gh repo deploy-key add <файл>.pub --repo alekschekhlov/calcount-gitops --title "argocd (read-only)"`.
3. Приватная часть кладётся в Secret `repo-calcount-gitops` в namespace `argocd` с меткой `argocd.argoproj.io/secret-type=repository` и ключами `type: git`, `url: git@github.com:alekschekhlov/calcount-gitops.git`, `sshPrivateKey`. По этой метке Argo CD находит учётные данные репозитория.
4. Локальная копия приватного ключа удаляется: ключ живёт только в кластере.

Этот Secret нельзя положить в сам репозиторий (даже зашифрованным): Argo CD нужен ключ, чтобы прочитать репозиторий, в котором этот ключ лежал бы. Поэтому после `kind delete cluster` шаги повторяются.

### Application

**Application** — главный объект Argo CD. Он говорит: «держи namespace X в этом кластере равным папке Y в ветке Z репозитория». У нас их два (`argocd/applications/`):

| Application | Папка | Что внутри | prune |
| --- | --- | --- | --- |
| `calcount-infra-local` | `overlays/local/infra` | Postgres, Kafka, топики | `false` — никогда ничего не удаляет сам, здесь база |
| `calcount-apps-local` | `overlays/local/apps` | Три сервиса, миграция, зашифрованные секреты | `true` — файл удалили из git, объект удалится из кластера |

Поля Application:

| Поле | Значение |
| --- | --- |
| `source.repoURL`, `targetRevision: main`, `path` | Какой репозиторий, ветка и папка |
| `destination.server: https://kubernetes.default.svc`, `namespace: calcount` | Применять в тот же кластер, где работает Argo CD |
| `syncPolicy.automated` | Синхронизировать самому, без кнопки |
| `selfHeal: true` | Отменять ручные изменения в кластере |
| `prune` | Удалять из кластера то, что исчезло из git |

Сами Application создаются один раз руками: `kubectl apply -f argocd/applications/...`. Позже ими можно управлять через паттерн «app of apps» — одно Application, которое следит за папкой с остальными.

### Словарь Argo CD

- **Sync** — применить содержимое git к кластеру. С `automated` это происходит само. Argo CD опрашивает git раз в 3 минуты, кнопка Refresh в UI заставляет проверить сразу.
- **Synced / OutOfSync** — совпадает ли кластер с git.
- **Healthy / Progressing / Degraded / Missing** — работает ли то, что применили (поды готовы, Job завершился). Можно быть Synced, но Degraded: YAML применён, а под падает.
- **selfHeal: true** — если кто-то поменял кластер руками, Argo CD вернёт как в git. Проверено: после `kubectl scale deploy/nutrition-worker --replicas=3` число реплик стало снова 1 примерно за 5 секунд.
- **Hook и волны (sync waves)** — хук: объект, который Argo CD выполняет как шаг sync и ждёт его успеха (у нас Job миграций). Волны: порядок применения, меньший номер раньше; следующая волна начинается, когда предыдущая здорова. У нас: −1 секреты и ConfigMap, 0 миграция, 1 Deployment (подробнее в разделе 7).
- **Объекты не из git** Argo CD не трогает. Например, Secret `calories-db-app` создаёт оператор, а не git — Argo CD его не удалит и не изменит, даже с `prune: true`.

### Почему Application два, а не один

Миграции нужна работающая база, а выкатка сервисов не должна иметь шанса удалить базу (у infra `prune: false`). Поэтому сначала `calcount-infra-local`, ждём Healthy, потом `calcount-apps-local`.

Второй плюс разделения — разные правила удаления: инфраструктура с базой никогда не удаляется автоматически.

### Главная привычка

**Меняйте git, а не кластер.** Ручная правка через `kubectl edit` будет отменена через несколько секунд. Чтобы понять, откуда берётся значение, смотрите итоговый YAML: `kubectl kustomize overlays/local/apps`.

## 6. Как устроен репозиторий calcount-gitops

Репозиторий делится на «базу», общую для всех окружений, и «оверлеи» — то, что отличается в конкретном кластере. Склеивает их Kustomize.

```
calcount-gitops/
├── base/                      общее для всех окружений
│   ├── infra/                 postgres.yaml (CNPG Cluster), kafka.yaml, topics.yaml
│   └── apps/
│       ├── food-service/      deployment, service, configmap, migrate-job
│       ├── nutrition-worker/  deployment, configmap (Service нет: его никто не вызывает)
│       └── bot-gateway/       deployment, service, configmap
├── overlays/local/            отличия локального кластера kind
│   ├── infra/                 namespace calcount
│   └── apps/                  теги образов, реплики, профиль gateway,
│                              calcount-secrets.sealed.yaml, ghcr-pull.sealed.yaml
├── argocd/                    values.yaml для Helm и два Application
├── operators/                 values.yaml для Strimzi, CloudNativePG, Sealed Secrets
├── kind/cluster.yaml          конфигурация локального кластера
├── scripts/bump-image.sh      пишет новый тег образа в оверлей (для CI)
├── .github/workflows/         общий CI для трёх сервисов
├── docker-compose.yml         локальный запуск без Kubernetes
└── docs/                      документация
```

### Kustomize: база + патчи

Каждая папка с `kustomization.yaml` — это «сборка»: список файлов (`resources`) и правила, как их изменить. Сборка может подключать другую сборку, так оверлей подключает базу.

В базе Deployment описан полностью, но с тегом-заглушкой `latest-placeholder` и 2 репликами — значениями для будущего прода. Оверлей `overlays/local/apps/kustomization.yaml` подключает базу (`../../../base/apps`) и меняет то, что нужно локально:

- `namespace: calcount` — всё попадает в этот namespace.
- `images:` — настоящие теги образов в GHCR, например `nutrition-worker: 5c89406` (короткий SHA коммита сервиса). Kustomize заменяет тег во всех местах, где встречается этот образ, в том числе в Job миграции.
- `patches:` — JSON-патчи к конкретным объектам:
  - food-service: 1 реплика вместо 2;
  - bot-gateway: 1 реплика, стратегия `Recreate` и переменная `SPRING_PROFILES_ACTIVE=local`. У локального gateway нет публичного адреса для webhook, поэтому он сам опрашивает Telegram (long polling). На один токен бота допускается только один такой опрашивающий — отсюда одна реплика и `Recreate` (старый под останавливается до старта нового).
- `resources:` — кроме базы, два зашифрованных секрета.

Базовые `kustomization.yaml` сервисов добавляют всем объектам метку `app.kubernetes.io/part-of: calcount`, так всё приложение находится одним селектором: `kubectl get all -n calcount -l app.kubernetes.io/part-of=calcount`.

Посмотреть результат склейки, ничего не отправляя в кластер:

```
kubectl kustomize overlays/local/apps | less
kubectl kustomize overlays/local/apps | grep 'image:'    # какие теги уйдут в кластер
```

Именно это делает `argocd-repo-server` перед каждым sync.

### Три уровня установки

Не всё ставит Argo CD:

| Что | Кто ставит | Как |
| --- | --- | --- |
| Кластер | Вы, один раз | `kind create cluster --config kind/cluster.yaml` |
| Операторы: Strimzi, CloudNativePG, Sealed Secrets, сам Argo CD | Вы, один раз на новый кластер | `helm install … -f operators/*.yaml` / `-f argocd/values.yaml` |
| Инфраструктура: Postgres, Kafka, топики | Argo CD (`calcount-infra-local`) | Пишем объекты `Cluster`, `Kafka`, `KafkaTopic` — операторы создают поды, диски, Service, Secret |
| Приложения: три сервиса, миграция, секреты | Argo CD (`calcount-apps-local`) | Deployment, Service, ConfigMap, Job, SealedSecret |

Версии операторов зафиксированы в командах установки (README и раздел 10), а не в git как объекты. Обновление оператора — это ручной `helm upgrade`.

## 7. Как изменение доходит до кластера

Путь от merge в `main` сервиса до новых подов делится на две половины. CI в GitHub собирает и публикует образ, Argo CD в кластере его выкатывает. Связывает их один коммит в `calcount-gitops`, который меняет тег образа.

```mermaid
flowchart LR
  subgraph GH["GitHub Actions, репозиторий сервиса"]
    push["Push в main<br/>вызывает общий service-ci.yml"] --> test["Job test<br/>./gradlew build, Testcontainers"]
    test --> image["Job image<br/>Trivy, amd64 + arm64,<br/>push в GHCR, тег = SHA"]
    image -.-> bump["Job bump (пока выключен)<br/>тег в overlays/local/apps"]
  end
  subgraph K8S["Kubernetes-кластер, namespace calcount"]
    argo["Argo CD<br/>опрашивает git раз в 3 мин"] --> migrate["Волна −1: секреты, ConfigMap<br/>волна 0: миграция Flyway<br/>упала — выкатка стоп"]
    migrate --> rollout["Rolling update<br/>kubelet тянет образ (ghcr-pull)"]
    rollout --> live["Новые поды<br/>readiness OK, трафик"]
  end
  bump -. "коммит с новым тегом в calcount-gitops" .-> argo
```

Пунктир — шаг, который уже написан, но пока выключен.

### Половина 1: CI собирает образ

1. **Push в `main` сервиса.** В каждом сервисном репозитории свой короткий `ci.yml`, который вызывает общий workflow `.github/workflows/service-ci.yml` из `calcount-gitops` (`uses:`) и передаёт имя образа. Так логика CI одна на три сервиса.
2. **Job `test`**: `./gradlew build` на `ubuntu-latest` с Java 25. Тесты используют Testcontainers (настоящие Postgres и Kafka в Docker) и WireMock вместо внешних API. Для скачивания приватной библиотеки `messages-schema` из GitHub Packages нужен секрет `PACKAGES_TOKEN`. На pull request CI на этом заканчивается.
3. **Job `image`** (только push в `main`):
   - Тег образа — первые 7 символов SHA коммита, имя — `ghcr.io/alekschekhlov/calcount/<сервис>`.
   - Сначала образ собирается для архитектуры раннера (amd64) и загружается в локальный Docker раннера, ничего не публикуя.
   - **Trivy** сканирует его. Найдена уязвимость уровня CRITICAL, для которой есть исправление, — job падает, и образ не публикуется.
   - Затем образ собирается под `linux/amd64` и `linux/arm64` и пушится. Слои amd64 берутся из кэша, arm64 собираются через QEMU (эмулируются только несколько команд runtime-стадии, Gradle-сборка идёт нативно благодаря `--platform=$BUILDPLATFORM` в Dockerfile). Один тег содержит оба варианта (manifest list), поэтому образ запускается и на Mac (arm64), и на облачной машине (amd64).
   - Тег — это SHA, а не `latest`, поэтому всегда видно, какой код запущен, и есть к чему откатиться. В метках образа записаны исходный репозиторий и полный SHA.
4. **Job `bump`** (пока выключен). Получает короткоживущий токен GitHub App с правом записи только в `calcount-gitops`, клонирует его и запускает `scripts/bump-image.sh <сервис> <sha>`. Скрипт делает `kustomize edit set image`, коммитит «Deploy <сервис> <sha>» и пушит. Если в это же время запушил другой сервис, скрипт начинает заново от свежего `main` (до 6 попыток). Включится, когда будут созданы GitHub App и переменная `GITOPS_BUMP`.

Пока `bump` выключен, тег меняют руками: правят `newTag` в `overlays/local/apps/kustomization.yaml` (или запускают `scripts/bump-image.sh` локально на чистой рабочей копии), коммитят и пушат.

### Половина 2: Argo CD выкатывает

5. **Argo CD замечает коммит** (в пределах 3 минут). repo-server собирает Kustomize, controller видит, что у Deployment и Job изменился образ. Application становится OutOfSync, и запускается автоматический sync.
6. **Миграция (хук Sync, волна 0).** Сначала применяется волна −1: SealedSecrets и ConfigMap, они нужны миграции. Затем Job `food-service-migrate` запускает тот же образ food-service с профилем `migrate`: Flyway применяет новые миграции, веб-сервер не стартует, JVM завершается. Хук запускается при каждом sync `calcount-apps-local`, даже если менялся только gateway: миграций нет — Job быстро заканчивается успехом.
   - `hook-delete-policy: BeforeHookCreation` — завершённый Job изменить нельзя, поэтому перед каждым sync старый Job удаляется и создаётся новый.
   - `backoffLimit: 4` — до 4 повторов (например, пока база ещё стартует).
   - Если миграция так и не прошла, sync останавливается. Новые поды не появляются, старые продолжают работать на старой схеме.
7. **Rolling update.** Deployment создаёт новый ReplicaSet с новым шаблоном. kubelet скачивает образ с помощью `ghcr-pull`, выбирая вариант под архитектуру ноды. Новый под проходит startup-пробу, затем readiness — и только тогда Service начинает слать на него трафик. После этого старый под получает SIGTERM, Spring завершает текущие запросы (graceful shutdown), и под удаляется. Если новый под так и не стал ready, старый продолжает работать, а Application становится Degraded.
   У gateway локально стратегия `Recreate`: сначала останавливается старый под, потом стартует новый — короткий перерыв ради правила «один поллер на токен».

**Откат:** `git revert` коммита с тегом и push — Argo CD вернёт старый образ тем же путём. Миграции базы при этом назад не откатываются, поэтому старый код должен уметь работать с новой схемой. На практике миграции пишут совместимыми: сначала добавить колонку, и только в следующем релизе удалять старую.

**Проверить, что запущено:**

```
kubectl get deploy -n calcount -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
kubectl rollout status deploy/food-service -n calcount
kubectl rollout history deploy/food-service -n calcount
```

## 8. Секреты: где лежат и как попадают в поды

Коротко:

- Ключи, которые вводит человек (Anthropic, Telegram, токен GHCR), хранятся в git **в зашифрованном виде** через Sealed Secrets.
- Пароль базы **генерирует оператор**, в git он не попадает.
- Ключ доступа Argo CD к репозиторию и ключ самого Sealed Secrets существуют **только в кластере** (плюс резервная копия ключа Sealed Secrets вне git).
- Ключи CI лежат в **GitHub Secrets**.
- Для docker compose те же ключи лежат открытым текстом в `.env`, который git игнорирует.

### Все секреты проекта

| Секрет | Что внутри | Кто создаёт | Где хранится | Кто использует |
| --- | --- | --- | --- | --- |
| `calcount-secrets` | `anthropic-api-key`, `telegram-bot-token`. Необязательные `telegram-webhook-secret` и `usda-api-key` сейчас не заданы: в Deployment они помечены `optional: true` | Вы через `kubeseal` → контроллер Sealed Secrets | git, `overlays/local/apps/calcount-secrets.sealed.yaml` (зашифрован) | nutrition-worker (оба ключа: токен Telegram нужен, чтобы скачивать фото), bot-gateway (токен Telegram), food-service (USDA, если появится) |
| `ghcr-pull` | `.dockerconfigjson` с токеном GitHub `read:packages` | Вы через `kubeseal` | git, `overlays/local/apps/ghcr-pull.sealed.yaml` (зашифрован) | kubelet — скачивает приватные образы из GHCR (`imagePullSecrets`) |
| `calories-db-app` | Логин и пароль базы | CloudNativePG сам, при создании базы | Только в кластере | food-service и Job миграций |
| `repo-calcount-gitops` (ns `argocd`) | Приватная часть SSH deploy key (только чтение) | Вы руками | Только в кластере; публичная часть в GitHub | Argo CD — читает приватный репозиторий |
| Ключ Sealed Secrets (ns `kube-system`) | Приватный ключ для расшифровки | Контроллер при первом запуске | В кластере + резервная копия в менеджере паролей (вне git) | Контроллер Sealed Secrets |
| `argocd-initial-admin-secret` | Пароль `admin` для UI Argo CD | Argo CD при установке | Только в кластере | Вы, чтобы войти в UI |
| `PACKAGES_TOKEN` | Classic-токен `read:packages` | Вы в GitHub | GitHub Secrets трёх сервисных репозиториев | CI — скачивает приватный `messages-schema` |
| `GITHUB_TOKEN` | Временный токен, который GitHub выдаёт каждому запуску | GitHub автоматически | Нигде, живёт до конца запуска | CI — пушит образ в GHCR (`packages: write`) |
| `GITOPS_APP_CLIENT_ID`, `GITOPS_APP_PRIVATE_KEY` (в планах) | Ключ GitHub App | Вы в GitHub | GitHub Secrets сервисных репозиториев | CI-джоб `bump` — пишет тег в `calcount-gitops` |
| `.env` | Те же ключи в открытом виде | Вы | Только на вашем Mac, в `.gitignore` | docker compose |

### Как работает Sealed Secrets

Обычный Secret класть в git нельзя: base64 — не шифрование. Sealed Secrets решает это асимметричным шифрованием: шифровать может кто угодно публичным ключом, расшифровать — только владелец приватного.

1. **Контроллер** `sealed-secrets-controller` в `kube-system` при первом запуске создаёт пару ключей и хранит её как Secret в своём namespace. Приватный ключ никогда не покидает кластер. Публичный (сертификат) `kubeseal` забирает у контроллера сам; посмотреть его можно командой `kubeseal --fetch-cert`.
2. **На своём Mac** вы собираете обычный Secret командой `kubectl create secret … --dry-run=client -o yaml`. `--dry-run=client` значит «только напечатать YAML, в кластер не отправлять». Через pipe YAML уходит в `kubeseal`, тот шифрует каждое значение публичным ключом и печатает объект `SealedSecret`. Открытое значение на диск не попадает.
3. **Файл `*.sealed.yaml`** коммитится и пушится. Расшифровать его без приватного ключа нельзя, поэтому он безопасен даже в публичном репозитории.
4. **Argo CD** применяет `SealedSecret` в кластер как обычный объект.
5. **Контроллер** видит новый или изменённый `SealedSecret`, расшифровывает его и создаёт (или обновляет) обычный Secret с тем же именем. Secret получает ссылку-владельца (owner reference) на SealedSecret.
6. **kubelet** при старте контейнера копирует значения в переменные окружения. Deployment указывает их через `secretKeyRef`, например `ANTHROPIC_API_KEY` ← `calcount-secrets/anthropic-api-key`. Spring читает их как обычные свойства.

```
обычный Secret --kubeseal (публичный ключ)--> SealedSecret (шифротекст) --git--> Argo CD применяет
                                                                       |
                         контроллер (приватный ключ) расшифровывает --> Secret calcount-secrets --> поды
```

Как выглядит зашифрованный файл (значения сокращены):

```yaml
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: calcount-secrets
  namespace: calcount
spec:
  encryptedData:
    anthropic-api-key: AgB4k...   # шифротекст, у каждого ключа свой
    telegram-bot-token: AgCx9...
  template:
    metadata:
      name: calcount-secrets
      namespace: calcount
```

### Как секрет был создан в первый раз

Пример для `calcount-secrets` (кластер запущен, папка `calcount-gitops`). Значения вводятся без эха и не попадают ни в историю shell, ни на экран:

```
read -rs ANTHROPIC; read -rs TELEGRAM
kubectl create secret generic calcount-secrets -n calcount \
    --from-literal=anthropic-api-key="$ANTHROPIC" \
    --from-literal=telegram-bot-token="$TELEGRAM" \
    --dry-run=client -o yaml \
  | kubeseal --controller-name sealed-secrets-controller --controller-namespace kube-system \
    --format yaml > overlays/local/apps/calcount-secrets.sealed.yaml
unset ANTHROPIC TELEGRAM
```

Затем файл указывается в `resources:` оверлея, коммитится и пушится.

Для `ghcr-pull` нужен Secret другого типа — `docker-registry`. kubelet ожидает в нём JSON с адресом реестра и логином:

```
read -rs TOKEN
kubectl create secret docker-registry ghcr-pull -n calcount \
    --docker-server=ghcr.io --docker-username=<логин GitHub> --docker-password="$TOKEN" \
    --dry-run=client -o yaml \
  | kubeseal --controller-name sealed-secrets-controller --controller-namespace kube-system \
    --format yaml > overlays/local/apps/ghcr-pull.sealed.yaml
unset TOKEN
```

**Если Secret с таким именем уже существует** (например, создан раньше руками), контроллер откажется его перезаписывать с ошибкой `already exists and is not managed by SealedSecret`. Разрешение даётся аннотацией на самом Secret: `kubectl annotate secret calcount-secrets -n calcount sealedsecrets.bitnami.com/managed=true`. Так и было сделано при переходе на Sealed Secrets: значения при этом не изменились (отпечатки SHA-256 совпали).

### Важные свойства Sealed Secrets

- **Привязка к имени и namespace** (режим strict, по умолчанию). Зашифрованное значение для `calcount-secrets` в `calcount` не расшифруется, если скопировать его под другим именем или в другой namespace. Поэтому в команде `kubectl create secret` важно указать правильные имя и `-n calcount`.
- **Привязка к кластеру.** У каждого кластера свой ключ. Для будущего prod файлы придётся зашифровать заново, и лежать они будут в своём оверлее.
- **Потеря ключа = потеря всех sealed-файлов.** `kind delete cluster` уничтожает приватный ключ. Сделайте экспорт и храните его вне git и вне ноутбука (менеджер паролей):

  ```
  kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.yaml
  ```

  Этот файл — приватный ключ в открытом виде. Не кладите его в репозиторий и удалите с диска после переноса в менеджер паролей. Регулярный бэкап ключа пока не настроен (README, «Not built yet»).
- **Удалили из git — удалилось из кластера.** У `calcount-apps-local` включён `prune`. Вместе с SealedSecret исчезнет и Secret (из-за ссылки-владельца), и поды упадут при следующем старте с `CreateContainerConfigError`.
- **История git помнит всё.** Старые версии sealed-файла остаются в истории. Пока приватный ключ не утёк, это не страшно. Если утёк — расшифровать можно и старые версии, поэтому нужно менять сами секреты у провайдеров, а не только ключ.

## 9. Ротация секретов

Ротация — это замена секрета на новый: плановая или срочная, если старый мог утечь.

Порядок всегда один: **новый ключ у провайдера → зашифровать → коммит → дождаться sync → перезапустить поды → проверить → и только потом отозвать старый.**

Почему перезапуск обязателен: переменные окружения читаются при старте контейнера, а шаблон Deployment при смене Secret не меняется. Значит, ни Argo CD, ни Kubernetes поды сами не перезапустят — сервис продолжит работать со старым значением, пока под не пересоздастся.

Почему отзыв последний: пока старый ключ жив, откат — это просто `git revert`.

### Общая процедура (на примере ключа Anthropic)

1. **Выпустите новый ключ** в console.anthropic.com → API keys. Старый пока не трогайте.
2. **Зашифруйте и впишите в существующий файл только этот ключ** (из папки `calcount-gitops`, кластер запущен):

   ```
   read -rs NEW
   printf '%s' "$NEW" | kubectl create secret generic calcount-secrets -n calcount \
       --from-file=anthropic-api-key=/dev/stdin --dry-run=client -o yaml \
     | kubeseal --controller-name sealed-secrets-controller --controller-namespace kube-system \
       --format yaml --merge-into overlays/local/apps/calcount-secrets.sealed.yaml
   ```

   Что здесь происходит:
   - `read -rs` спрашивает значение без эха: оно не попадёт ни в историю shell, ни на экран.
   - `printf '%s'` не добавляет перевод строки в конце, в отличие от `echo`.
   - `--from-file=…=/dev/stdin` берёт значение из pipe, а не из аргумента командной строки (аргументы видны в списке процессов).
   - `--merge-into` заменяет в файле один ключ и не трогает остальные. Поэтому не нужно заново вводить токен Telegram.

   Если `--merge-into` по какой-то причине не сработал, можно зашифровать файл целиком, как при первом создании (раздел 8), — тогда нужно ввести все ключи.
3. **Проверьте diff:** `git diff` должен показать изменение одной строки `anthropic-api-key`. Затем коммит и push: `git commit -am "Rotate the Anthropic API key (sealed)" && git push`.
4. **Дождитесь sync.** Это до 3 минут; кнопка Refresh в UI ускорит. Затем сверьте отпечатки — две строки должны совпасть:

   ```
   kubectl get secret calcount-secrets -n calcount -o jsonpath='{.data.anthropic-api-key}' | base64 -d | shasum -a 256
   printf '%s' "$NEW" | shasum -a 256; unset NEW
   ```

   Сравниваются хэши, а не сами значения, — так ключ не появляется на экране. Если отпечатки не совпадают: SealedSecret ещё не применён (`kubectl get sealedsecret calcount-secrets -n calcount`) или не расшифровался (`kubectl describe sealedsecret calcount-secrets -n calcount`, раздел «Events»).
5. **Перезапустите потребителей:**

   ```
   kubectl rollout restart deploy/nutrition-worker -n calcount
   kubectl rollout status deploy/nutrition-worker -n calcount
   ```

   `rollout restart` добавляет в шаблон пода аннотацию с текущим временем. Шаблон изменился — Deployment делает обычный rolling update. Argo CD эту аннотацию не отменяет.
6. **Проверьте вживую:** напишите боту текстовый приём пищи и посмотрите `kubectl logs deploy/nutrition-worker -n calcount`. Ошибки 401 от Anthropic быть не должно.
7. **Отзовите старый ключ** у провайдера. Обновите `.env`, если пользуетесь docker compose.

**Откат**, пока старый ключ не отозван: `git revert <коммит>` + push + `rollout restart`. Именно поэтому отзыв идёт последним шагом.

**Урок из истории репозитория.** Коммит 03aedb1 чинил ключ Anthropic, в который попал лишний `%`. Zsh печатает его в конце вывода, у которого нет перевода строки, и он скопировался вместе с ключом. `read -rs` + `printf '%s'` + сверка отпечатков защищают и от этого, и от случайных пробелов. Похожая история — коммит fbd32e6: пробел перед `---` сломал YAML-файл `ghcr-pull.sealed.yaml`. Перед коммитом полезно проверить, что файл собирается: `kubectl kustomize overlays/local/apps > /dev/null`.

### Особенности по каждому секрету

| Секрет | Где выпустить новый | Что менять в команде | Кого перезапускать | Особенности |
| --- | --- | --- | --- | --- |
| `anthropic-api-key` | console.anthropic.com → API keys | Как в примере | `nutrition-worker` | Старый и новый ключи работают одновременно — ротация без простоя |
| `telegram-bot-token` | @BotFather → `/revoke` | `--from-file=telegram-bot-token=/dev/stdin` | `bot-gateway` и `nutrition-worker` | `/revoke` убивает старый токен сразу: бот молчит, пока не пройдут шаги 2–5. Откатиться нельзя. Делайте шаги 2–5 быстро и заранее подготовьте команды |
| `ghcr-pull` | GitHub → Settings → Developer settings → Personal access tokens (classic), только `read:packages` | Зашифровать файл целиком командой `kubectl create secret docker-registry …` из раздела 8 | Никого | Используется только при скачивании образа. Уже скачанный образ лежит в кэше ноды, поэтому новый токен по-настоящему проверяется первым деплоем нового тега. При ошибке будет `ImagePullBackOff` |
| `calories-db-app` | Не в git: им управляет CloudNativePG | — | `food-service` | По документации CNPG пароль меняют правкой этого Secret, оператор применяет его в Postgres. В проекте ещё не проверялось |
| Ключ Sealed Secrets | Контроллер сам добавляет новый ключ раз в 30 дней | — | — | Старые ключи остаются, старые файлы по-прежнему расшифровываются, новые шифруются новым ключом. После обновления ключа сделайте бэкап заново (команда экспорта забирает все ключи). Если ключ утёк, перевыпустите сами секреты: старые файлы в истории git уже скомпрометированы |
| Deploy key Argo CD | `ssh-keygen -t ed25519`, `gh repo deploy-key add` | Обновить Secret `repo-calcount-gitops` в `argocd` | — | Сначала добавить новый ключ и обновить Secret, проверить, что Argo CD видит репозиторий (Application не в ошибке), потом удалить старый ключ в GitHub |
| `PACKAGES_TOKEN` (CI) | GitHub, classic-токен `read:packages` | `gh secret set PACKAGES_TOKEN --repo alekschekhlov/<repo>` для трёх сервисных репозиториев | — | Проверка — повторный запуск CI |
| Пароль `admin` Argo CD | `argocd account update-password` (CLI Argo CD) | — | — | После первой смены пароля `argocd-initial-admin-secret` можно удалить |

Регулярность ротации в проекте не задана. Как минимум ротируйте ключ сразу, если он мог утечь: попал в чат, лог, скриншот или незашифрованный коммит.

## 10. Новый кластер с нуля

Что придётся сделать после `kind delete cluster` или на другом компьютере. Полные команды с пояснениями — в README (Option 2) и в `kubernetes-walkthrough.md`, разделы 3, 6, 11 и 13.

1. **Кластер:** `kind create cluster --config kind/cluster.yaml`, затем `kubectl create namespace calcount`.
2. **Операторы через Helm:** Strimzi 1.3.0 (`strimzi-system`), CloudNativePG 0.29.1 (`cnpg-system`), Argo CD 10.18.0 (`argocd`), Sealed Secrets 2.22.0 (`kube-system`). Для каждого свой values-файл из `operators/` или `argocd/`.
3. **Ключ Sealed Secrets.** У нового контроллера новый ключ, старые sealed-файлы он не расшифрует. Два варианта:
   - восстановить ключ из бэкапа: `kubectl apply -f sealed-secrets-key.yaml`, затем `kubectl rollout restart deploy/sealed-secrets-controller -n kube-system`;
   - или заново зашифровать все секреты новым ключом (раздел 8) и закоммитить.
4. **Deploy key** для Argo CD (раздел 5): новая пара ключей, публичная часть в GitHub, приватная в Secret `repo-calcount-gitops`.
5. **Application, строго по порядку:**

   ```
   kubectl apply -f argocd/applications/infra-local.yaml   # Postgres, Kafka, топики
   kubectl get applications -n argocd -w                   # ждём Synced + Healthy
   kubectl apply -f argocd/applications/apps-local.yaml    # миграция, затем три сервиса
   ```

6. **Проверка:** `kubectl get pods -n calcount` — все Running, Job миграции Completed. Напишите боту.

База на новом кластере пустая: данных из старого кластера нет, их негде взять без бэкапа.

## 11. Шпаргалка и типичные проблемы

### Команды

```
kubectl config current-context                            # убедиться, что это kind-calcount
kubectl get pods -n calcount                              # что запущено
kubectl get pods -A                                       # все поды всех namespace
kubectl get applications -n argocd                        # Synced / Healthy обоих Application
kubectl describe pod <под> -n calcount                    # события: почему не стартует
kubectl get events -n calcount --sort-by=.lastTimestamp   # последние события namespace
kubectl logs deploy/food-service -n calcount -f           # логи сервиса
kubectl logs deploy/food-service -n calcount --previous   # логи предыдущего (упавшего) контейнера
kubectl logs job/food-service-migrate -n calcount         # логи миграции
kubectl kustomize overlays/local/apps                     # что Argo CD применит, без отправки
kubectl rollout restart deploy/<имя> -n calcount          # перезапуск (после смены секрета)
kubectl rollout status deploy/<имя> -n calcount           # дождаться окончания выкатки
kubectl get sealedsecret -n calcount                      # зашифрованные секреты и их статус
kubectl port-forward svc/argocd-server -n argocd 8088:80  # UI Argo CD на http://localhost:8088
kubectl get secret argocd-initial-admin-secret -n argocd -o jsonpath='{.data.password}' | base64 -d
kubectl port-forward svc/food-service -n calcount 8080:8080   # food-service на http://localhost:8080
kubectl top pods -n calcount                              # память и CPU (если установлен metrics-server)
```

### Симптомы

| Симптом | Вероятная причина | Что делать |
| --- | --- | --- |
| `ImagePullBackOff` / `ErrImagePull` | Тега нет в GHCR или токен `ghcr-pull` неверный/просрочен | `kubectl describe pod` → текст ошибки внизу, в Events; проверьте тег в `overlays/local/apps/kustomization.yaml` и токен |
| `exec format error`, `CrashLoopBackOff` сразу при старте | Образ не той архитектуры | Убедитесь, что тег собран multi-arch: `docker buildx imagetools inspect <образ>` — должны быть `linux/amd64` и `linux/arm64` |
| `CrashLoopBackOff` через несколько секунд или минут | Приложение падает при старте: нет настроек, база недоступна, ошибка в коде | `kubectl logs <под> -n calcount --previous` — лог упавшего запуска |
| `OOMKilled` в `kubectl describe pod` | Контейнер превысил `limits.memory` | Посмотрите, что съедает память; при необходимости поднимите лимит в оверлее (патчем, не в базе) |
| `CreateContainerConfigError` | Нет Secret или ключа в нём | `kubectl get secret calcount-secrets -n calcount`; если SealedSecret не расшифровался — `kubectl describe sealedsecret calcount-secrets -n calcount` |
| SealedSecret: `no key could decrypt secret` | Кластер пересоздан, ключ Sealed Secrets новый | Восстановите ключ из бэкапа и перезапустите контроллер, или зашифруйте секреты заново (раздел 10) |
| SealedSecret: `already exists and is not managed by SealedSecret` | Secret с таким именем создан руками | `kubectl annotate secret <имя> -n calcount sealedsecrets.bitnami.com/managed=true` |
| Под `Pending` | Не хватает памяти/CPU на ноде или PVC не привязался | `kubectl describe pod` → Events (`Insufficient memory` и т. п.); Docker Desktop — увеличить память |
| Под Running, но `0/1 READY` | Не проходит readiness-проба (часто — нет связи с базой или Kafka) | `kubectl describe pod` → `Readiness probe failed`; проверьте поды `calories-db-1` и `calcount-kafka-main-0` |
| Application `OutOfSync`, новые поды не появились | Упала миграция (хук Sync, волна 0) | `kubectl logs job/food-service-migrate -n calcount`; старые поды продолжают работать |
| Application в ошибке `repository not accessible` | Нет или неверный deploy key | Проверьте Secret `repo-calcount-gitops` в `argocd` и ключ в GitHub (раздел 5) |
| Push сделан, а ничего не меняется | Argo CD ещё не опросил git (до 3 минут) | Кнопка Refresh в UI или подождать |
| Правка через `kubectl edit` откатилась | `selfHeal` | Вносите изменения в git |
| Бот не отвечает после рестарта gateway | Работают два поллера одного токена (kind и docker compose) | Запускайте только один gateway: `docker compose --profile apps stop bot-gateway` |
| Секрет обновили, а сервис ходит со старым | Поды не перезапущены | `kubectl rollout restart` |
