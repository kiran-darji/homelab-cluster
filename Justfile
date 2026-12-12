set dotenv-load := true

ns := "docker-stack"

default:
    just --list

# Idempotent — safe to run even if the namespace already exists
namespace:
    kubectl apply -f k8s/00-namespace.yaml

# (Re)create the stack-secrets/mosquitto-passwd Secrets from local files
secrets: namespace
    kubectl create secret generic stack-secrets -n {{ns}} \
        --from-env-file=.env \
        --dry-run=client -o yaml | kubectl apply -f -
    kubectl create secret generic mosquitto-passwd -n {{ns}} \
        --from-file=passwd=mosquitto/passwd \
        --dry-run=client -o yaml | kubectl apply -f -

# (Re)create the ConfigMaps from the checked-in provisioning/config files (see also: reload)
configs: namespace
    kubectl create configmap grafana-provisioning-datasources -n {{ns}} \
        --from-file=grafana/provisioning/datasources \
        --dry-run=client -o yaml | kubectl apply -f -
    kubectl create configmap grafana-provisioning-dashboards -n {{ns}} \
        --from-file=grafana/provisioning/dashboards \
        --dry-run=client -o yaml | kubectl apply -f -
    kubectl create configmap telegraf-config -n {{ns}} \
        --from-file=telegraf/telegraf.conf \
        --dry-run=client -o yaml | kubectl apply -f -
    kubectl create configmap telegraf-kubelet-config -n {{ns}} \
        --from-file=telegraf/telegraf-kubelet.conf \
        --dry-run=client -o yaml | kubectl apply -f -
    kubectl create configmap mosquitto-config -n {{ns}} \
        --from-file=mosquitto/mosquitto.conf \
        --dry-run=client -o yaml | kubectl apply -f -

# Start/update everything: namespace, secrets, configs, then all manifests.
up: namespace secrets configs
    kubectl apply -f k8s/

# Reapply Secrets/ConfigMaps and restart every workload — Secret env vars
# and ConfigMap files alike only reach a pod on restart, never live
reload: secrets configs
    just restart

# Check pod status across the stack
ps:
    kubectl get pods -n {{ns}} -o wide

# Show where to reach each Service (EXTERNAL-IP and ports)
where:
    kubectl get svc -n {{ns}}

# Tail logs for every pod in the stack
logs:
    kubectl logs -n {{ns}} -l stack={{ns}} -f --all-containers --prefix --max-log-requests=10

# Tail logs for a single app, e.g. `just logs-for grafana`
logs-for app:
    kubectl logs -n {{ns}} -l app={{app}} -f --all-containers --prefix

# Roll every Deployment/DaemonSet (also re-pulls images, imagePullPolicy: Always)
restart:
    kubectl rollout restart deployment/grafana deployment/influxdb deployment/mosquitto deployment/telegraf -n {{ns}}
    kubectl rollout restart daemonset/node-exporter daemonset/telegraf-kubelet -n {{ns}}

# Re-pull images and restart (equivalent of `docker compose pull && up`)
update: restart

# Stop the stack but keep the namespace, Secrets, ConfigMaps, and PVC data
down:
    kubectl delete deployment,daemonset,service -n {{ns}} -l stack={{ns}}

# Stop everything AND wipe all persisted data (deletes the whole namespace)
clean:
    kubectl delete namespace {{ns}}

# Print the node-join token — run this ON the k3s server, see README
join-token:
    sudo cat /var/lib/rancher/k3s/server/node-token

# Create an InfluxDB bucket, e.g. `just bucket test 7d` (the bucket the
# test/# MQTT topics are written to). Retention is a duration like 7d, 12h
# or 30d; 0 (the default) keeps data forever. Safe to re-run: skips if the
# bucket already exists (and leaves its retention unchanged)
bucket name retention="0":
    kubectl exec -n {{ns}} deploy/influxdb -- sh -c \
        'auth="--org $DOCKER_INFLUXDB_INIT_ORG --token $DOCKER_INFLUXDB_INIT_ADMIN_TOKEN"; \
        if influx bucket list $auth --name "$1" >/dev/null 2>&1; then \
            echo "bucket $1 already exists"; \
        else \
            influx bucket create $auth --name "$1" --retention "$2"; \
        fi' _ {{quote(name)}} {{quote(retention)}}

# Publish a test message, e.g. `just test-pub test/hello "hi"`
test-pub topic msg:
    kubectl exec -n {{ns}} deploy/mosquitto -- \
        mosquitto_pub -u "$MOSQUITTO_USERNAME" -P "$MOSQUITTO_PASSWORD" -t {{quote(topic)}} -m {{quote(msg)}}
