# Проверка RBAC и NetworkPolicy в Kubernetes

## 1. Запустить кластер

```powershell
minikube start -p propdev --driver=docker --cni=calico
```

## 2. Создать неймспейсы и применить политики

```powershell
$namespaces = 'accounting', 'authorization', 'customer-services', 'dwh', 'housing-services'

foreach ($ns in $namespaces) {
    kubectl --context propdev create namespace $ns --dry-run=client -o yaml |
        kubectl --context propdev apply -f -
    if ($LASTEXITCODE -ne 0) { throw "Namespace setup failed for $ns" }
}

kubectl --context propdev apply -k Task4
if ($LASTEXITCODE -ne 0) { throw 'Task4 RBAC setup failed' }

foreach ($ns in $namespaces) {
    kubectl --context propdev -n $ns apply -f Task5/non-admin-api-allow.yaml
    if ($LASTEXITCODE -ne 0) { throw "NetworkPolicy setup failed for $ns" }
}
```

RBAC берётся из `Task4/kustomization.yaml`. Имена пользователей и групп берутся из привязок ролей.

Также из задания используем метки для проверки сетевого взаимодействия:

| Источник | Разрешённый сервис |
| --- | --- |
| `front-end` | `back-end-api` |
| `back-end-api` | `front-end` |
| `admin-front-end` | `admin-back-end-api` |
| `admin-back-end-api` | `admin-front-end` |

## 3. Поднять поды и сервисы

Для роли `back-end-api` в `accounting` и `dwh` поды называются `accounting-db-0` и `dwh-db-0`, как в правилах RBAC. Имя сервиса в обоих случаях остаётся `back-end-api`.

```powershell
$roles = 'front-end', 'back-end-api', 'admin-front-end', 'admin-back-end-api'

foreach ($ns in $namespaces) {
    foreach ($role in $roles) {
        $pod = $role
        if ($role -eq 'back-end-api' -and $ns -in @('accounting', 'dwh')) {
            $pod = "$ns-db-0"
        }

        kubectl --context propdev -n $ns run $pod --image=nginx:alpine --port=80 --labels="role=$role" --dry-run=client -o yaml |
            kubectl --context propdev -n $ns apply -f -
        if ($LASTEXITCODE -ne 0) { throw "Pod setup failed for $ns/$pod" }

        kubectl --context propdev -n $ns expose pod $pod --name=$role --selector="role=$role" --port=80 --target-port=80 --type=ClusterIP --dry-run=client -o yaml |
            kubectl --context propdev -n $ns apply -f -
        if ($LASTEXITCODE -ne 0) { throw "Service setup failed for $ns/$role" }
    }

    kubectl --context propdev -n $ns wait --for=condition=Ready pod -l 'role in (front-end,back-end-api,admin-front-end,admin-back-end-api)' --timeout=180s
    if ($LASTEXITCODE -ne 0) { throw "Pods are not ready in $ns" }
}
```

## 4. Тестирование

```bash
bash Task5/test.sh
```

- **RBAC.** Для каждого пользователя и каждой группы из Task4 скрипт выводит неймспейс, операцию и ответ Kubernetes. `OK ... -> yes (expected)` подтверждает разрешение, `OK ... -> no (expected)` подтверждает запрет. Включены проверки доступа к именованным подам, запреты за пределами своего неймспейса и проверка кластерной роли `cluster-pod-admin`.
- **Сеть.** Для каждого HTTP-запроса скрипт выводит исходный под, целевой сервис и результат. `OK ... allowed (expected)` означает, что сервис ответил. `OK ... blocked (expected)` означает, что запрос завершился по тайм-ауту, как и ожидалось. 
