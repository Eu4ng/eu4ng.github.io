#!/usr/bin/env bash
#
# 쿠버네티스 클러스터에 Actions Runner Controller(ARC)를 Helm 으로 설치하고 GitHub Actions self-hosted runner 를 등록합니다.
# 러너가 쓰는 Docker Hub·quay.io 이미지를 캐시하는 레지스트리도 함께 설치합니다.
# kubectl 로 클러스터에 접근할 수 있는 곳(예: control plane)에서 실행합니다: bash install-arc.sh [GITHUB_CONFIG_URL]
#   개인 계정: https://github.com/[OWNER]/[REPO]
#   조직 계정: https://github.com/[ORG]

set -euo pipefail

# ---------- 환경에 맞게 수정 ----------
ARC_VERSION=0.14.2           # 두 Helm 차트의 버전
# 러너 종류: "이름 CPU 메모리 [CPU상한 메모리상한]". 줄을 추가·수정·삭제한 뒤 스크립트를 다시 실행하면 그대로 반영됩니다.
# CPU 와 메모리는 러너 파드 하나가 보장받는 자원이며, 상한을 생략하면 보장값과 같습니다. 가장 큰 worker 의 사양보다 작아야 합니다.
RUNNERS=(
  "arc-linux-xs      1  2Gi"   # 원격 서비스(추출·모델 서버)를 기다리기만 하는 작업용. wiki-papers paper job 실측 0.5GiB
  "arc-linux-low     2  4Gi"
  "arc-linux-medium  4  8Gi"
  "arc-linux-high    6  9Gi 8  9Gi"   # 메모리는 보장값 = 상한. 큰 worker 의 allocatable 에서 선점할 수 없는 상주 파드 요청을 뺀 만큼
)
# 러너 파드의 우선순위 등급(PriorityClass 이름, 비우면 기본 0). 러너는 기본 우선순위가 0 이라 그보다 낮은 등급의 서비스 파드
# (예: 음수 등급으로 둔 추출·모델 서버)를 선점해 내쫓습니다 — 그러면 러너 위의 작업이 그 서비스를 기다리다 멈춥니다. 러너를 그
# 서비스와 같은 등급으로 두면 선점이 없고, 자리가 없는 러너는 뜨지 않은 채 GitHub 쪽 대기열에 남습니다. 등급은 미리 만들어 둬야 합니다.
RUNNER_PRIORITY_CLASS=optional
# 러너별로 따로 줄 우선순위 등급과 노드 조건(선택). 여기에 없는 러너는 RUNNER_PRIORITY_CLASS 를 쓰고 노드를 가리지 않습니다.
# 큰 러너만 더 높은 등급으로 두면, 자리가 없을 때 그보다 낮은 등급의 서비스·작은 러너를 선점해 자리를 만듭니다.
declare -A RUNNER_PRIORITY_CLASSES=(
  [arc-linux-high]=ci-high
)
# "라벨=값" 인 노드에만 띄웁니다(nodeSelector). 메모리를 크게 잡은 러너를 그 메모리가 있는 노드에 묶을 때 씁니다.
declare -A RUNNER_NODE_SELECTORS=(
  [arc-linux-high]=eu4ng.com/pve=pve01
)
# 이미지 캐시(Docker Hub·quay.io 각각): 보존 기간과 캐시마다의 최대 용량입니다.
CACHE_TTL=720h    # 받은 시점부터 이 시간이 지나면 삭제되고 다음에 필요할 때 다시 받습니다 (30일). 사용 여부와는 관계없습니다. 0 이면 만료가 없어 용량 한도에 닿을 때까지 쌓입니다.
CACHE_SIZE=20Gi   # 넘으면 캐시 파드가 퇴출되어 새로 만들어지며 캐시 전체가 초기화됩니다. worker 노드의 디스크를 러너와 나눠 씁니다.
# --------------------------------------

HELM_INSTALL_URL=https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4
CHART_BASE=oci://ghcr.io/actions/actions-runner-controller-charts
CONTROLLER_NS=arc-systems
TOKEN_SECRET=arc-github-token
CACHE_NAME=docker-hub-cache
CACHE_ADDR=$CACHE_NAME.$CONTROLLER_NS.svc:5000
QUAY_CACHE_NAME=quay-cache
QUAY_CACHE_ADDR=$QUAY_CACHE_NAME.$CONTROLLER_NS.svc:5000

log() { echo -e "\n\033[1;32m==>\033[0m $*"; }
die() { echo -e "\033[1;31m[오류]\033[0m $*" >&2; exit 1; }
trap 'echo -e "\033[1;31m[오류]\033[0m ${LINENO}번째 줄에서 중단되었습니다." >&2' ERR
TEMPLATE_VALUES=$(mktemp)
trap 'rm -f "$TEMPLATE_VALUES"' EXIT

# ---------- 1. 사전 검사 ----------
log "사전 검사"
GITHUB_CONFIG_URL=${1:-}
GITHUB_CONFIG_URL=${GITHUB_CONFIG_URL%/}
[[ "$GITHUB_CONFIG_URL" == https://github.com/?* ]] || die "사용법: bash install-arc.sh https://github.com/[OWNER]/[REPO]"
kubectl get nodes >/dev/null || die "kubectl 로 클러스터에 접근할 수 없습니다."

# 러너 목록 형식 검사
[ "${#RUNNERS[@]}" -gt 0 ] || die "RUNNERS 가 비어 있습니다."
for runner in "${RUNNERS[@]}"; do
  read -r name cpu mem cpu_limit mem_limit extra <<<"$runner"
  { [ -n "${mem:-}" ] && [ -z "${extra:-}" ] && { [ -z "${cpu_limit:-}" ] || [ -n "${mem_limit:-}" ]; }; } \
    || die "RUNNERS 의 각 줄은 \"이름 CPU 메모리\" 또는 \"이름 CPU 메모리 CPU상한 메모리상한\" 이어야 합니다: $runner"
  [[ "$name" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ && ${#name} -le 45 ]] \
    || die "러너 이름은 소문자, 숫자, 하이픈으로 45자 이하여야 합니다: $name"
done

# 캐시 설정 형식 검사
[[ "$CACHE_TTL" =~ ^([0-9]+[smh]|0)$ ]] || die "CACHE_TTL 은 30m, 720h 같은 형식이거나 0 이어야 합니다: $CACHE_TTL"
[[ "$CACHE_SIZE" =~ ^[0-9]+(Mi|Gi)$ ]] || die "CACHE_SIZE 는 512Mi, 20Gi 같은 형식이어야 합니다: $CACHE_SIZE"
for class in "$RUNNER_PRIORITY_CLASS" "${RUNNER_PRIORITY_CLASSES[@]}"; do
  [ -z "$class" ] || kubectl get priorityclass "$class" >/dev/null \
    || die "PriorityClass $class 가 없습니다. 먼저 만들거나 RUNNER_PRIORITY_CLASS(ES) 에서 뺍니다."
done
for name in "${!RUNNER_PRIORITY_CLASSES[@]}" "${!RUNNER_NODE_SELECTORS[@]}"; do
  [[ " ${RUNNERS[*]} " == *" $name "* ]] || die "RUNNERS 에 없는 러너입니다: $name"
done
for selector in "${RUNNER_NODE_SELECTORS[@]}"; do
  [[ "$selector" =~ ^[A-Za-z0-9./_-]+=[A-Za-z0-9._-]+$ ]] || die "노드 조건은 \"라벨=값\" 형식이어야 합니다: $selector"
  [ -n "$(kubectl get nodes -l "$selector" -o name)" ] || die "\"$selector\" 라벨이 붙은 노드가 없습니다."
done

# 저장소(또는 조직)마다 네임스페이스를 나눠, 모든 저장소에서 같은 러너 이름을 쓸 수 있게 합니다.
slug=$(basename "$GITHUB_CONFIG_URL" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//' | cut -c1-51 | sed -E 's/-+$//')
[ -n "$slug" ] || die "주소에서 저장소 또는 조직 이름을 찾을 수 없습니다: $GITHUB_CONFIG_URL"
RUNNER_NS=arc-runners-$slug

# ---------- 2. 액세스 토큰 ----------
# 토큰이 화면과 셸 기록에 남지 않도록 입력받습니다. 환경 변수 GITHUB_PAT 가 있으면 그 값을 씁니다.
if [ -z "${GITHUB_PAT:-}" ]; then
  read -rsp "GitHub 액세스 토큰: " GITHUB_PAT
  echo
fi
[ -n "$GITHUB_PAT" ] || die "토큰이 비어 있습니다."

# ---------- 3. Helm ----------
if ! command -v helm >/dev/null; then
  log "Helm 설치"
  curl -fsSL "$HELM_INSTALL_URL" | sudo bash
fi

# ---------- 4. ARC 컨트롤러 ----------
log "ARC 컨트롤러 설치"
helm upgrade --install arc "$CHART_BASE/gha-runner-scale-set-controller" \
  --namespace "$CONTROLLER_NS" --create-namespace \
  --version "$ARC_VERSION" \
  --wait --timeout 5m

# ---------- 5. 이미지 캐시 ----------
# 러너 파드는 작업마다 새로 만들어져 Docker 이미지를 매번 내려받으므로, 클러스터 안에 이미지를 캐시하는 레지스트리를 둡니다.
# 처음 한 번만 인터넷에서 받고 이후에는 이 캐시에서 받습니다. 캐시는 파드의 emptyDir 에 쌓입니다.
# 받은 지 CACHE_TTL 이 지난 이미지 층은 삭제되어 다음에 필요할 때 다시 받고, CACHE_SIZE 를 넘으면 캐시 파드가 퇴출되어 새로 만들어지며 캐시 전체가 초기화됩니다.
# Docker Hub 캐시는 dind 의 --registry-mirror 로 자동으로 거칩니다. quay.io 캐시는 미러 설정이 Docker Hub 에만 적용되므로,
# 워크플로우에서 이미지 이름을 quay.io/pypa/manylinux_2_28_x86_64 대신 quay-cache.arc-systems.svc:5000/pypa/manylinux_2_28_x86_64 처럼 씁니다.
install_cache() {
  local cache_name=$1 remote_url=$2
  log "이미지 캐시 설치 ($cache_name: $remote_url)"
  kubectl apply -f - <<CACHE
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $cache_name
  namespace: $CONTROLLER_NS
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $cache_name
  template:
    metadata:
      labels:
        app: $cache_name
    spec:
      containers:
        - name: registry
          image: registry:3.1
          ports:
            - containerPort: 5000
          env:
            - name: REGISTRY_PROXY_REMOTEURL
              value: $remote_url
            - name: REGISTRY_STORAGE_DELETE_ENABLED
              value: "true"
            - name: REGISTRY_PROXY_TTL
              value: "$CACHE_TTL"
            - name: REGISTRY_LOG_LEVEL
              value: info
          readinessProbe:
            httpGet:
              path: /v2/
              port: 5000
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
          volumeMounts:
            - name: cache
              mountPath: /var/lib/registry
      volumes:
        - name: cache
          emptyDir:
            sizeLimit: $CACHE_SIZE
---
apiVersion: v1
kind: Service
metadata:
  name: $cache_name
  namespace: $CONTROLLER_NS
spec:
  selector:
    app: $cache_name
  ports:
    - port: 5000
CACHE
  kubectl rollout status deployment/"$cache_name" --namespace "$CONTROLLER_NS" --timeout=2m
}
install_cache "$CACHE_NAME" https://registry-1.docker.io
install_cache "$QUAY_CACHE_NAME" https://quay.io

# ---------- 6. 토큰 Secret ----------
# 토큰을 Helm 값으로 넘기지 않고 Secret 으로 분리합니다. 다시 실행하면 새 토큰으로 교체됩니다.
log "토큰 Secret 생성 ($RUNNER_NS)"
kubectl create namespace "$RUNNER_NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic "$TOKEN_SECRET" --namespace "$RUNNER_NS" \
  --from-literal=github_token="$GITHUB_PAT" \
  --dry-run=client -o yaml | kubectl apply -f -

# ---------- 7. 목록에서 빠진 러너 제거 ----------
names=" "
for runner in "${RUNNERS[@]}"; do
  read -r name _ <<<"$runner"
  names+="$name "
done
for release in $(helm list --namespace "$RUNNER_NS" --short); do
  [[ "$names" != *" $release "* ]] || continue
  log "목록에 없는 러너 제거 ($release)"
  helm uninstall "$release" --namespace "$RUNNER_NS" --wait
done

# ---------- 8. 러너 스케일 셋 ----------
# 러너 파드에 Docker 데몬(dind)을 함께 띄워 워크플로우에서 docker 명령과 컨테이너를 쓸 수 있게 합니다.
# 차트의 containerMode.type=dind 가 만드는 파드 템플릿과 같으며, dind 의 실행 부분만 다릅니다.
# dind 는 기본값으로 작업 컨테이너를 파드 밖(노드의 /docker cgroup)에 만들어 자원 상한이 걸리지 않으므로,
# --cgroup-parent 로 이 파드의 cgroup 아래에 만들게 합니다.
# Docker Hub 이미지는 --registry-mirror 로 위에서 설치한 클러스터 안 캐시를 거쳐 받습니다. quay.io 캐시는 이름으로 직접 받으므로 http 접속만 허용합니다.
# 파드 네트워크(예: flannel VXLAN)의 MTU 는 1500 보다 작은데 dind 의 docker 네트워크는 기본 1500 이라, 작업 컨테이너(container: 잡)·
# docker run·docker build 안의 https 연결이 멈춥니다. 파드 eth0 의 MTU 를 기본 bridge(--mtu)와 새로 만드는 네트워크(--default-network-opt)에 넘깁니다.
cat > "$TEMPLATE_VALUES" <<'VALUES'
template:
  spec:
    initContainers:
      - name: init-dind-externals
        image: ghcr.io/actions/actions-runner:latest
        command: ["cp", "-r", "/home/runner/externals/.", "/home/runner/tmpDir/"]
        volumeMounts:
          - name: dind-externals
            mountPath: /home/runner/tmpDir
      - name: dind
        image: docker:dind
        command: ["sh", "-c"]
        args:
          - |
            pod_cgroup=$(dirname "$(sed -n 's/^0:://p' /proc/self/cgroup)")
            case "$pod_cgroup" in /?*) set -- --cgroup-parent="$pod_cgroup/docker" ;; esac
            mtu=$(cat /sys/class/net/eth0/mtu 2>/dev/null || echo 1500)
            exec dockerd-entrypoint.sh dockerd --host=unix:///var/run/docker.sock --group="$DOCKER_GROUP_GID" \
              --registry-mirror=http://__CACHE_ADDR__ --insecure-registry=__CACHE_ADDR__ --insecure-registry=__QUAY_CACHE_ADDR__ \
              --mtu="$mtu" --default-network-opt=bridge=com.docker.network.driver.mtu="$mtu" "$@"
        env:
          - name: DOCKER_GROUP_GID
            value: "123"
        securityContext:
          privileged: true
        restartPolicy: Always
        startupProbe:
          exec:
            command: ["docker", "info"]
          initialDelaySeconds: 0
          failureThreshold: 24
          periodSeconds: 5
        volumeMounts:
          - name: work
            mountPath: /home/runner/_work
          - name: dind-sock
            mountPath: /var/run
          - name: dind-externals
            mountPath: /home/runner/externals
    containers:
      - name: runner
        image: ghcr.io/actions/actions-runner:latest
        command: ["/home/runner/run.sh"]
        env:
          - name: DOCKER_HOST
            value: unix:///var/run/docker.sock
          - name: RUNNER_WAIT_FOR_DOCKER_IN_SECONDS
            value: "120"
        volumeMounts:
          - name: work
            mountPath: /home/runner/_work
          - name: dind-sock
            mountPath: /var/run
    volumes:
      - name: work
        emptyDir: {}
      - name: dind-sock
        emptyDir: {}
      - name: dind-externals
        emptyDir: {}
VALUES
sed -i -e "s|__CACHE_ADDR__|$CACHE_ADDR|g" -e "s|__QUAY_CACHE_ADDR__|$QUAY_CACHE_ADDR|g" "$TEMPLATE_VALUES"

# 자원은 파드 단위(쿠버네티스 1.34 이상)로 지정해 러너, Docker 데몬, 작업 컨테이너가 한 예산을 같이 씁니다.
for runner in "${RUNNERS[@]}"; do
  read -r name cpu mem cpu_limit mem_limit <<<"$runner"
  priority=${RUNNER_PRIORITY_CLASSES[$name]:-$RUNNER_PRIORITY_CLASS}
  node_args=()
  node_selector=${RUNNER_NODE_SELECTORS[$name]:-}
  if [ -n "$node_selector" ]; then
    label=${node_selector%%=*}
    node_args=(--set-string "template.spec.nodeSelector.${label//./\\.}=${node_selector#*=}")
  fi
  log "러너 스케일 셋 설치 ($name: CPU $cpu, 메모리 $mem${priority:+, 등급 $priority}${node_selector:+, 노드 $node_selector})"
  helm upgrade --install "$name" "$CHART_BASE/gha-runner-scale-set" \
    --namespace "$RUNNER_NS" \
    --version "$ARC_VERSION" \
    --set githubConfigUrl="$GITHUB_CONFIG_URL" \
    --set githubConfigSecret="$TOKEN_SECRET" \
    --values "$TEMPLATE_VALUES" \
    --set-string template.spec.resources.requests.cpu="$cpu" \
    --set-string template.spec.resources.requests.memory="$mem" \
    --set-string template.spec.resources.limits.cpu="${cpu_limit:-$cpu}" \
    --set-string template.spec.resources.limits.memory="${mem_limit:-$mem}" \
    ${priority:+--set-string template.spec.priorityClassName="$priority"} \
    "${node_args[@]}"

  applied=$(kubectl get autoscalingrunnerset "$name" -n "$RUNNER_NS" -o jsonpath='{.spec.template.spec.resources.limits.cpu}')
  [ -n "$applied" ] || die "$name 에 자원 설정이 적용되지 않았습니다. 쿠버네티스 1.34 이상인지 확인합니다."
  dind_args=$(kubectl get autoscalingrunnerset "$name" -n "$RUNNER_NS" -o jsonpath='{.spec.template.spec.initContainers[*].args}')
  [[ "$dind_args" == *cgroup-parent* && "$dind_args" == *registry-mirror* && "$dind_args" == *--mtu=* && "$dind_args" == *"$QUAY_CACHE_ADDR"* ]] \
    || die "$name 의 Docker 데몬 설정이 적용되지 않았습니다."
  applied=$(kubectl get autoscalingrunnerset "$name" -n "$RUNNER_NS" -o jsonpath='{.spec.template.spec.priorityClassName}')
  [ "$applied" = "$priority" ] || die "$name 의 우선순위 등급이 $priority 가 아니라 '$applied' 입니다."
  applied=$(kubectl get autoscalingrunnerset "$name" -n "$RUNNER_NS" -o jsonpath='{.spec.template.spec.nodeSelector}')
  [ -z "$node_selector" ] || [[ "$applied" == *"\"${node_selector%%=*}\":\"${node_selector#*=}\""* ]] \
    || die "$name 의 노드 조건이 적용되지 않았습니다: $applied"
done

# ---------- 9. listener 확인 ----------
# GitHub 에 등록되면 컨트롤러가 러너마다 listener 파드를 만듭니다. 토큰이나 URL 이 틀리면 만들어지지 않습니다.
log "listener 파드 대기"
for runner in "${RUNNERS[@]}"; do
  read -r name _ <<<"$runner"
  selector="actions.github.com/scale-set-name=$name,actions.github.com/scale-set-namespace=$RUNNER_NS"
  phase=
  for _ in $(seq 1 60); do
    phase=$(kubectl get pods -n "$CONTROLLER_NS" -l "$selector" -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
    [ "$phase" != Running ] || break
    sleep 2
  done
  [ "$phase" = Running ] || die "$name 러너가 등록되지 않았습니다. 토큰 권한과 URL 을 확인합니다: kubectl logs -n $CONTROLLER_NS deploy/arc-gha-rs-controller"
done

log "완료. 워크플로우의 runs-on 에 아래 이름을 지정합니다. (네임스페이스: $RUNNER_NS)"
for runner in "${RUNNERS[@]}"; do
  read -r name cpu mem _ <<<"$runner"
  printf '  runs-on: %-20s # CPU %s, 메모리 %s\n' "$name" "$cpu" "$mem"
done
