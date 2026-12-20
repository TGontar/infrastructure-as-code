# Инфраструктура как код, проект (сервис на GO в Яндекс облаке)

В Yandex Cloud я развернул кластер Kubernetes на двух виртуальных машинах с Debian 12. На `control-plane` работают компоненты управления кластером, на `worker` запущен под с HTTP-сервисом.

В Git сохранил две версии инфраструктуры. В [v1](https://github.com/TGontar/infrastructure-as-code/tree/v1) на обеих ВМ создал пользователей `developer` и `admin`. В [v2](https://github.com/TGontar/infrastructure-as-code/tree/v2) добавил пользователя `tester` и удвоил число vCPU и объём памяти на `worker`.

| Узел | Версия | Зона | Внутренний IP | Публичный IP | vCPU | RAM |
|---|---|---|---|---|---:|---:|
| control-plane | v1, v2 | ru-central1-a | 192.168.50.28 | 51.250.92.89 | 2 | 4 ГиБ |
| worker | v1 | ru-central1-d | 192.168.51.10 | 153.51.181.225 | 2 | 2 ГиБ |
| worker | v2 | ru-central1-d | 192.168.51.10 | 51.250.45.121 | 4 | 4 ГиБ |

Адреса указаны на момент проверки. У обеих ВМ гарантированная доля vCPU составляла 20%.

## 1. Создание виртуальных машин

В `terraform/main.tf` описал сеть, две подсети, группу безопасности и две ВМ. Изначально в каждой зоне было доступно по 2 vCPU, поэтому разместил узлы в разных зонах. Между узлами разрешил обмен трафиком по внутренней сети, а из интернета открыл только SSH со своего IP.

Для доступа к Yandex Cloud использовал ключ сервисного аккаунта. Путь к ключу, идентификатор каталога и внешний IP передал через переменные окружения `YC_SERVICE_ACCOUNT_KEY_FILE`, `YC_FOLDER_ID` и `TF_VAR_ssh_ip`.

```bash
terraform -chdir=terraform init
terraform -chdir=terraform validate
terraform -chdir=terraform plan
terraform -chdir=terraform apply
```

Terraform создал шесть ресурсов. К обеим ВМ подключился по SSH под пользователем `debian` и проверил число процессоров и объём памяти командами `nproc` и `free -h`.

![Параметры control-plane и worker в Yandex Cloud](report/screenshots/01_cloud_vms.png)

*Рис. 1 - Виртуальные машины в v1*

## 2. Настройка узлов через Ansible

Адреса узлов указал в `ansible/inventory.ini`. Плейбук `ansible/site.yml` обновляет пакеты Debian, устанавливает Docker и добавляет пользователей из списка `cluster_users` в группу `docker`. Для подключения Docker к Kubernetes использовал адаптер `cri-dockerd`.

```bash
ansible -i ansible/inventory.ini all -m ping
ansible-playbook -i ansible/inventory.ini ansible/site.yml
```

На управляющем узле плейбук выполняет `kubeadm init` и устанавливает Flannel для связи между подами. Рабочий узел подключается к кластеру через `kubeadm join`. При повторном запуске Ansible пропустил инициализацию и подключение узла. На обеих ВМ результат был `changed=0`.

![Подключение worker и настройка kubectl для developer и admin](report/screenshots/03_ansible_playbook.png)

*Рис. 2 - Подключение worker к кластеру*

## 3. Проверка кластера и прав пользователей

На `control-plane` проверил состояние узлов и системных подов.

```bash
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o wide
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get pods -A
```

Оба узла Kubernetes v1.36.8 перешли в состояние `Ready`. В столбце `CONTAINER-RUNTIME` указан Docker. Все 10 системных подов запущены.

![Два узла Kubernetes v1.36.8 и системные поды](report/screenshots/03_nodes_pods.png)

*Рис. 3 - Состояние кластера до запуска приложения*

Для каждого пользователя Ansible выпустил отдельный клиентский сертификат и настроил `kubectl` на обеих ВМ. Группе `iac-viewers` назначил роль `view` в пространстве имён `default`. У `admin` и `developer` одинаковые права. Под каждой учётной записью на обоих узлах проверил `docker ps` и `kubectl get pods` без `sudo`.

## 4. Go-сервис и Docker-образ

В `app/main.go` написал HTTP-сервис на Go с помощью стандартного пакета `net/http`. Сервис слушает порт 8080 и на запрос `GET /hello` возвращает строку `Всем привеь`.

Скопировал каталог `app/` на `worker` и собрал образ под пользователем `developer`. В `app/Dockerfile` приложение компилируется в `golang:1.26-alpine`. В итоговый образ на основе `scratch` копируется только исполняемый файл.

```bash
cd ~/app
docker build -t iac-app:1 .
docker images iac-app
```

![Результат сборки iac-app:1 на рабочем узле](report/screenshots/04_docker_build.png)

*Рис. 4 - Образ iac-app:1 размером 8,43 МБ*

## 5. Развёртывание приложения в v1

В `k8s/deployment.yaml` описал Deployment с одной репликой. Образ есть только на `worker`, поэтому в `nodeSelector` указал этот узел. При `imagePullPolicy: Never` Kubernetes использует локальный образ.

Из корня проекта передал манифест на управляющий узел через SSH.

```bash
control=debian@51.250.92.89
ssh -i ~/.ssh/iac_yc "$control" \
  'sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf apply -f -' < k8s/deployment.yaml
```

На `control-plane` проверил результат развёртывания.

```bash
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf rollout status deployment/iac-app
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get deployments,pods -o wide
```

![Готовность Deployment и размещение пода на worker](report/screenshots/05_rollout.png)

*Рис. 5 - Под приложения на worker*

Для проверки с ноутбука пробросил локальный порт 18080 через SSH на `control-plane`. Команда `kubectl port-forward` передаёт запросы с порта 8080 управляющего узла на порт 8080 пода.

```bash
ssh -i ~/.ssh/iac_yc -L 127.0.0.1:18080:127.0.0.1:8080 "$control" \
  'sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf port-forward deployment/iac-app 8080:8080'
```

Во втором терминале выполнил запрос.

```bash
curl -i -w '\n' http://127.0.0.1:18080/hello
```

![HTTP 200 и текст ответа сервиса в первой версии](report/screenshots/05_http_hello.png)

*Рис. 6 - Ответ на GET /hello в v1*

## 6. Изменение инфраструктуры

После увеличения квоты в зоне `ru-central1-d` изменил параметры `worker` в `terraform/main.tf`. Для `cores` и `memory` задал значение 4 вместо 2. В `ignore_changes` добавил `metadata["serial-port-enable"]`, чтобы Terraform сохранил включённый вручную доступ к серийной консоли.

Команда `terraform -chdir=terraform plan` показала, что Terraform обновит только рабочий узел без пересоздания ВМ.

![Изменение cores и memory с 2 до 4 на worker](report/screenshots/06_terraform_plan.png)

*Рис. 7 - План изменения ресурсов worker*

Выполнил `terraform -chdir=terraform apply`. Обновление заняло 47 секунд. У `worker` сохранились идентификатор ВМ, диск и внутренний IP. После перезапуска публичный IP сменился с `153.51.181.225` на `51.250.45.121`. Чтобы обновить адрес в выводе Terraform, выполнил `terraform -chdir=terraform apply -refresh-only`.

![Обе виртуальные машины после увеличения ресурсов worker](report/screenshots/07_cloud_vms.png)

*Рис. 8 - Виртуальные машины в v2*

## 7. Проверка второй версии

Прямое SSH-подключение к новому публичному адресу `worker` завершалось по тайм-ауту. В `ansible/inventory.ini` я указал внутренний адрес `192.168.51.10` и настроил подключение через `control-plane` с помощью `ProxyCommand`.

В `ansible/site.yml` добавил `tester` в список `cluster_users` и повторно запустил плейбук. Затем проверил доступ к Docker и Kubernetes на обеих ВМ. Во всех шести сеансах `docker ps` завершилась с кодом 0, а `kubectl get pods` показала работающий под.

```bash
ansible-playbook -i ansible/inventory.ini ansible/site.yml

for account in developer admin tester; do
  ansible -i ansible/inventory.ini all -e "ansible_user=$account" \
    -m shell -a 'whoami && docker ps -q >/dev/null && echo "Docker OK" && kubectl get pods'
done
```

![Результаты docker ps и kubectl get pods во всех шести сеансах](report/screenshots/07_users.png)

*Рис. 9 - Доступ пользователей без sudo*

Образ `iac-app:1` сохранился на диске `worker`. При повторном применении манифеста из раздела 5 команда `kubectl apply` вернула `unchanged`. Оба узла в состоянии `Ready`. После обновления ВМ контейнер перезапустился один раз. Под снова готов к работе (`1/1`).

![Оба узла готовы и реплика приложения работает на worker](report/screenshots/07_deployment.png)

*Рис. 10 - Кластер и Deployment в v2*

Снова пробросил порт и повторил запрос к `/hello`.

![HTTP 200 и текст ответа сервиса после обновления](report/screenshots/07_http_hello.png)

*Рис. 11 - Ответ на GET /hello в v2*

## Вывод

В обеих версиях сервис вернул `HTTP 200` и строку `Всем привеь`. Для увеличения ресурсов и добавления пользователя пересобирать приложение и заново создавать кластер не пришлось.

Команда `git diff --stat v1 v2` показывает изменения в трёх файлах - `terraform/main.tf`, `ansible/site.yml` и `ansible/inventory.ini`.
