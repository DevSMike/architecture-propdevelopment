#!/usr/bin/env bash
set -u

context=${TASK5_CONTEXT:-propdev}
namespaces=(accounting authorization customer-services dwh housing-services)
roles=(front-end back-end-api admin-front-end admin-back-end-api)
subjects=(
    'accounting accounting-accountant accounting-accountants named-pod'
    'authorization authorization-developer-user authorization-developer authorization'
    'customer-services customer-services-admin-user customer-services-admin admin'
    'customer-services customer-services-developer-user customer-services-developer developer'
    'dwh dwh-bi-analyst dwh-bi-analysts named-pod'
    'housing-services housing-services-admin-user housing-services-admin admin'
    'housing-services housing-services-developer-user housing-services-developer developer'
    'cluster cluster-pod-admins-user cluster-pod-admins cluster'
)
failed=0

kube() {
    kubectl --context "$context" --request-timeout=90s "$@"
}

check_access() {
    local expected=$1 ns=$2 actual status=0
    shift 2
    actual=$(kube -n "$ns" auth can-i "${identity[@]}" "$@") || status=$?
    actual=${actual%$'\r'}

    case "$expected:$actual:$status" in
        yes:yes:0|no:no:1)
            printf '    OK namespace=%-17s %s -> %s (expected)\n' "$ns" "$*" "$actual"
            return 0
            ;;
    esac

    printf 'FAIL RBAC %s namespace=%s %s: expected %s, got %s (exit %s)\n' \
        "$principal" "$ns" "$*" "$expected" "${actual:-no answer}" "$status" >&2
    case "$actual:$status" in
        yes:0|no:1) ;;
        *) exit 1 ;;
    esac
    failed=1
}

check_permissions() {
    local home=$1 profile=$2 ns resource verb
    local read_verbs=(get list watch)
    local write_verbs=(create update patch delete)

    if [[ $profile == cluster ]]; then
        for ns in "${namespaces[@]}" default; do
            for verb in "${read_verbs[@]}" "${write_verbs[@]}"; do
                check_access yes "$ns" "$verb" pods
            done
            check_access yes "$ns" get pods --subresource=log
            check_access yes "$ns" get pods --subresource=exec
            check_access yes "$ns" create pods --subresource=exec
            check_access no "$ns" create deployments.apps
            check_access no "$ns" list services
            check_access no "$ns" get secrets/example
        done
        return
    fi

    case "$profile" in
        admin)
            for resource in deployments.apps services configmaps pods; do
                for verb in "${read_verbs[@]}" "${write_verbs[@]}"; do
                    check_access yes "$home" "$verb" "$resource"
                done
            done
            check_access yes "$home" get pods --subresource=log
            ;;
        developer|authorization)
            for verb in "${read_verbs[@]}"; do
                check_access yes "$home" "$verb" pods
                if [[ $profile == authorization ]]; then
                    check_access yes "$home" "$verb" services
                else
                    check_access no "$home" "$verb" services
                fi
            done
            check_access yes "$home" get pods --subresource=log
            for verb in "${write_verbs[@]}"; do
                check_access no "$home" "$verb" pods
                check_access no "$home" "$verb" services
            done
            check_access no "$home" list deployments.apps
            ;;
        named-pod)
            check_access yes "$home" get "pods/$home-db-0"
            check_access no "$home" get pods/front-end
            check_access no "$home" get pods
            check_access no "$home" list pods
            check_access no "$home" watch pods
            check_access no "$home" get "pods/$home-db-0" --subresource=log
            check_access no "$home" delete "pods/$home-db-0"
            ;;
    esac

    check_access no "$home" create pods --subresource=exec
    check_access no "$home" create rolebindings.rbac.authorization.k8s.io
    check_access no "$home" get secrets/example

    for ns in "${namespaces[@]}" default; do
        [[ $ns == "$home" ]] && continue
        check_access no "$ns" list pods
        check_access no "$ns" get pods/front-end
        if [[ $ns == accounting || $ns == dwh ]]; then
            check_access no "$ns" get "pods/$ns-db-0"
        fi
    done
}

printf 'RBAC (%s)\n' "$context"
for subject in "${subjects[@]}"; do
    read -r home user group profile <<< "$subject"

    principal="user=$user"
    identity=(--as="$user" --as-group=system:authenticated)
    printf '  %s\n' "$principal"
    check_permissions "$home" "$profile"

    principal="group=$group"
    identity=(--as=task5-rbac-probe --as-group=system:authenticated --as-group="$group")
    printf '  %s\n' "$principal"
    check_permissions "$home" "$profile"
done

declare -A service_ips
for ns in "${namespaces[@]}"; do
    for role in "${roles[@]}"; do
        if ! ip=$(kube -n "$ns" get service "$role" -o jsonpath='{.spec.clusterIP}'); then
            exit 1
        fi
        ip=${ip%$'\r'}
        if [[ -z $ip || $ip == None ]]; then
            printf 'FAIL network: %s/%s has no ClusterIP\n' "$ns" "$role" >&2
            exit 1
        fi
        [[ $ip == *:* ]] && ip="[$ip]"
        service_ips["$ns/$role"]=$ip
    done
done

check_source() {
    local ns=$1 role=$2 peer pod target_ns target_role target
    local destinations=()
    case "$role" in
        front-end) peer=back-end-api ;;
        back-end-api) peer=front-end ;;
        admin-front-end) peer=admin-back-end-api ;;
        admin-back-end-api) peer=admin-front-end ;;
    esac
    pod=$role
    if [[ $role == back-end-api && ( $ns == accounting || $ns == dwh ) ]]; then
        pod="$ns-db-0"
    fi

    # Check the allowed path first so a broken source cannot pass by timing out.
    target="$ns/$peer"
    destinations+=("$target" "http://${service_ips[$target]}/" allowed)
    for target_ns in "${namespaces[@]}"; do
        for target_role in "${roles[@]}"; do
            if [[ $target_ns == "$ns" && ( $target_role == "$role" || $target_role == "$peer" ) ]]; then
                continue
            fi
            target="$target_ns/$target_role"
            destinations+=("$target" "http://${service_ips[$target]}/" blocked)
        done
    done

    kube -n "$ns" exec -i "$pod" -- sh -s -- "$ns/$pod" "${destinations[@]}" <<'PROBE'
source=$1
shift
failed=0
while [ "$#" -gt 0 ]; do
    target=$1 url=$2 expected=$3
    shift 3
    if output=$(busybox wget -Y off -T 2 -O /dev/null "$url" 2>&1); then
        actual=allowed
    else
        case "$output" in
            *'timed out'*|*'Timed out'*) actual=blocked ;;
            *) actual="probe error: $output" ;;
        esac
    fi

    if [ "$actual" = "$expected" ]; then
        printf 'OK network %s -> %s: %s (expected)\n' "$source" "$target" "$actual"
        continue
    fi

    printf 'FAIL network %s -> %s: expected %s, got %s\n' \
        "$source" "$target" "$expected" "$actual" >&2
    failed=1
    [ "$expected" = allowed ] && exit 1
done
exit "$failed"
PROBE
}

printf 'NetworkPolicy (%s): 380 HTTP checks\n' "$context"
pids=()
sources=()
for ns in "${namespaces[@]}"; do
    for role in "${roles[@]}"; do
        check_source "$ns" "$role" &
        pids+=("$!")
        sources+=("$ns/$role")
    done
done

for i in "${!pids[@]}"; do
    if ! wait "${pids[i]}"; then
        printf 'FAIL network checks from %s\n' "${sources[i]}" >&2
        failed=1
    fi
done

if (( failed )); then
    printf 'Task5 checks failed.\n' >&2
    exit 1
fi
printf 'Task5 checks passed.\n'
