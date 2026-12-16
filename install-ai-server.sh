#!/usr/bin/env bash
# Корпоративный ИИ-сервер: vLLM + Open WebUI + RAG + Docling/Tika + MCP для 1С.
# Запуск: sudo AI_DOMAIN=ai.corp.example.com bash install-ai-server.sh all
# Важно: сначала используйте на выделенном пилотном сервере. Скрипт меняет пакеты,
# конфигурацию Docker и при отсутствии драйвера устанавливает рекомендованный драйвер NVIDIA.

set -Eeuo pipefail
umask 077

INSTALL_DIR="${INSTALL_DIR:-/srv/ai-server}"
AI_DOMAIN="${AI_DOMAIN:-ai.corp.example.com}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@example.local}"
ADMIN_NAME="${ADMIN_NAME:-AI Administrator}"
MODEL_ID="${MODEL_ID:-Qwen/Qwen3-30B-A3B-Instruct-2507-FP8}"
SERVED_MODEL_NAME="${SERVED_MODEL_NAME:-corp-qwen}"
VLLM_IMAGE="${VLLM_IMAGE:-vllm/vllm-openai:v0.35.0}"
OPEN_WEBUI_IMAGE="${OPEN_WEBUI_IMAGE:-ghcr.io/open-webui/open-webui:v0.14.0}"
QDRANT_IMAGE="${QDRANT_IMAGE:-qdrant/qdrant:v1.20.4}"
CADDY_IMAGE="${CADDY_IMAGE:-caddy:2.11.9}"
DOCLING_IMAGE="${DOCLING_IMAGE:-quay.io/docling-project/docling-serve:v1.43.0}"
TIKA_IMAGE="${TIKA_IMAGE:-apache/tika:4.3.0-1-full}"
RAG_1C_QDRANT_IMAGE="${RAG_1C_QDRANT_IMAGE:-qdrant/qdrant:v1.13.2}"
RAG_AGENT_COMMIT="${RAG_AGENT_COMMIT:-3dc164c023431069db708777ea7c1f1fc73082eb}"
RAG_AGENT_SHORT_COMMIT="${RAG_AGENT_SHORT_COMMIT:-${RAG_AGENT_COMMIT:0:12}}"
RAG_1C_BACKEND="${RAG_1C_BACKEND:-none}"
RAG_1C_HTTP_BASE_URL="${RAG_1C_HTTP_BASE_URL:-}"
RAG_1C_HTTP_AUTH="${RAG_1C_HTTP_AUTH:-basic}"
RAG_1C_HTTP_USERNAME="${RAG_1C_HTTP_USERNAME:-}"
RAG_1C_HTTP_PASSWORD="${RAG_1C_HTTP_PASSWORD:-}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-32768}"
MAX_NUM_SEQS="${MAX_NUM_SEQS:-8}"
MAX_NUM_QUEUED_REQS="${MAX_NUM_QUEUED_REQS:-64}"
GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION:-0.90}"
GPU_COUNT="${GPU_COUNT:-1}"
TENSOR_PARALLEL_SIZE="${TENSOR_PARALLEL_SIZE:-1}"
SHM_SIZE="${SHM_SIZE:-16gb}"
HTTP_BIND_IP="${HTTP_BIND_IP:-0.0.0.0}"
ALLOWED_CIDRS="${ALLOWED_CIDRS:-127.0.0.1 ::1 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7}"
TLS_MODE="${TLS_MODE:-internal}"
TIMEZONE="${TIMEZONE:-Europe/Moscow}"
RAG_EMBEDDING_MODEL="${RAG_EMBEDDING_MODEL:-intfloat/multilingual-e5-large}"
INSTALL_NVIDIA_DRIVER="${INSTALL_NVIDIA_DRIVER:-1}"
ENABLE_BACKUP_TIMER="${ENABLE_BACKUP_TIMER:-1}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
READY_TIMEOUT="${READY_TIMEOUT:-3600}"
WAIT_READY="${WAIT_READY:-1}"
REBOOT_REQUIRED=0

log()  { printf '\n\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\n\033[1;33m[ВНИМАНИЕ]\033[0m %s\n' "$*" >&2; }
die()  { printf '\n\033[1;31m[ОШИБКА]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Использование:
  sudo AI_DOMAIN=ai.corp.example.com bash install-ai-server.sh all
  sudo bash install-ai-server.sh prepare
  sudo bash install-ai-server.sh config
  sudo bash install-ai-server.sh start
  sudo /srv/ai-server/manage.sh check

Команды основного скрипта:
  all       подготовить ОС, создать конфигурацию и запустить сервисы;
  prepare   установить Docker, NVIDIA Container Toolkit и при необходимости драйвер;
  config    создать/обновить compose.yaml, Caddyfile и служебные скрипты;
  start     загрузить образы и запустить сервисы;
  check     проверить API и веб-интерфейс;
  stop      остановить сервисы без удаления данных;
  backup    выполнить холодное резервное копирование.

Основные переменные первого запуска:
  AI_DOMAIN, ADMIN_EMAIL, MODEL_ID, MAX_MODEL_LEN, MAX_NUM_SEQS,
  VLLM_IMAGE, OPEN_WEBUI_IMAGE, QDRANT_IMAGE, CADDY_IMAGE,
  DOCLING_IMAGE, TIKA_IMAGE, RAG_1C_QDRANT_IMAGE, RAG_AGENT_COMMIT,
  TLS_MODE=internal|custom, ALLOWED_CIDRS, INSTALL_DIR,
  INSTALL_NVIDIA_DRIVER=0|1, ENABLE_BACKUP_TIMER=0|1.

После первого запуска параметры изменяются в /srv/ai-server/.env.
EOF
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "Запустите команду через sudo."
}

load_env() {
  [[ -f "${INSTALL_DIR}/.env" ]] || return 0
  set -a
  # shellcheck disable=SC1091
  . "${INSTALL_DIR}/.env"
  set +a
}

dc() {
  cd "${INSTALL_DIR}"
  docker compose --env-file .env -f compose.yaml "$@"
}

random_hex() {
  openssl rand -hex "$1"
}

check_host() {
  [[ -r /etc/os-release ]] || die "Не удалось определить ОС."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID}" == "ubuntu" ]] || die "Поддерживается Ubuntu Server. Обнаружено: ${ID}. Для другой ОС используйте гайд как схему и адаптируйте пакеты."
  [[ "$(dpkg --print-architecture)" == "amd64" ]] || die "Нужен x86_64/amd64. ARM в этот комплект не входит."
  [[ "${INSTALL_DIR}" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "INSTALL_DIR должен быть абсолютным путём без пробелов."
}

install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    log "Docker и Docker Compose уже установлены."
  else
    log "Подключаю официальный репозиторий Docker и устанавливаю Docker CE."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091
    . /etc/os-release
    cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${UBUNTU_CODENAME:-$VERSION_CODENAME}
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
  systemctl enable --now docker
}

install_nvidia_stack() {
  if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
    if [[ "${INSTALL_NVIDIA_DRIVER}" == "1" ]]; then
      warn "Рабочий драйвер NVIDIA не обнаружен. Устанавливаю рекомендованный ubuntu-drivers."
      apt-get install -y ubuntu-drivers-common
      ubuntu-drivers install
      REBOOT_REQUIRED=1
    else
      die "nvidia-smi не работает. Установите совместимый драйвер вручную или запустите с INSTALL_NVIDIA_DRIVER=1."
    fi
  else
    log "Драйвер NVIDIA обнаружен: $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader | head -n 1)"
  fi

  log "Устанавливаю NVIDIA Container Toolkit."
  install -m 0755 -d /usr/share/keyrings
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
    gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
    sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
    > /etc/apt/sources.list.d/nvidia-container-toolkit.list
  apt-get update
  apt-get install -y nvidia-container-toolkit
  nvidia-ctk runtime configure --runtime=docker

  # Не перезаписываем существующие настройки Docker, а дополняем ротацию журналов.
  python3 - <<'PY'
import json
from pathlib import Path
p = Path('/etc/docker/daemon.json')
data = json.loads(p.read_text()) if p.exists() and p.read_text().strip() else {}
data.setdefault('log-driver', 'json-file')
opts = data.setdefault('log-opts', {})
opts.setdefault('max-size', '50m')
opts.setdefault('max-file', '5')
p.write_text(json.dumps(data, indent=2, ensure_ascii=False) + '\n')
PY
  systemctl restart docker
  docker info >/dev/null
}

prepare_host() {
  require_root
  check_host
  log "Обновляю индекс пакетов и устанавливаю базовые утилиты."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates curl gnupg openssl python3 jq tar gzip findutils
  install_docker
  install_nvidia_stack

  if [[ "${REBOOT_REQUIRED}" == "1" || -f /var/run/reboot-required ]]; then
    warn "Требуется перезагрузка. Выполните: sudo reboot"
    warn "После перезагрузки повторите первоначальную команду: sudo AI_DOMAIN=${AI_DOMAIN} bash $0 all"
  else
    log "Подготовка ОС завершена."
  fi
}

env_default() {
  local key="$1" value="$2"
  grep -q "^${key}=" "${INSTALL_DIR}/.env" || printf '%s=%s\n' "${key}" "${value}" >> "${INSTALL_DIR}/.env"
}

env_secret() {
  local key="$1"
  grep -q "^${key}=" "${INSTALL_DIR}/.env" || printf '%s=%s\n' "${key}" "$(random_hex 32)" >> "${INSTALL_DIR}/.env"
}

add_upgrade_defaults() {
  # Дополняем .env прежних версий, не меняя существующие значения и секреты.
  env_default DOCLING_IMAGE "${DOCLING_IMAGE}"
  env_default TIKA_IMAGE "${TIKA_IMAGE}"
  env_default RAG_1C_QDRANT_IMAGE "${RAG_1C_QDRANT_IMAGE}"
  env_default RAG_AGENT_COMMIT "${RAG_AGENT_COMMIT}"
  env_default RAG_AGENT_SHORT_COMMIT "${RAG_AGENT_COMMIT:0:12}"
  env_default RAG_1C_BACKEND "${RAG_1C_BACKEND}"
  env_default RAG_1C_HTTP_BASE_URL "${RAG_1C_HTTP_BASE_URL}"
  env_default RAG_1C_HTTP_AUTH "${RAG_1C_HTTP_AUTH}"
  env_default RAG_1C_HTTP_USERNAME "${RAG_1C_HTTP_USERNAME}"
  env_default RAG_1C_HTTP_PASSWORD "${RAG_1C_HTTP_PASSWORD}"
  env_secret DOCLING_API_KEY
  env_secret RAG_1C_QDRANT_API_KEY
  env_secret RAG_MCP_TOKEN
}

create_env() {
  mkdir -p "${INSTALL_DIR}"
  if [[ -f "${INSTALL_DIR}/.env" ]]; then
    log "Сохраняю существующий ${INSTALL_DIR}/.env; секреты не пересоздаются."
    load_env
    add_upgrade_defaults
    chmod 600 "${INSTALL_DIR}/.env"
    load_env
    return 0
  fi

  log "Создаю ${INSTALL_DIR}/.env со случайными ключами и паролем администратора."
  cat > "${INSTALL_DIR}/.env" <<EOF
# Создано $(date -Is). Файл содержит секреты: не отправляйте его в чат и Git.
AI_DOMAIN=${AI_DOMAIN}
WEBUI_URL=https://${AI_DOMAIN}
TIMEZONE=${TIMEZONE}
HTTP_BIND_IP=${HTTP_BIND_IP}
ALLOWED_CIDRS="${ALLOWED_CIDRS}"
TLS_MODE=${TLS_MODE}

VLLM_IMAGE=${VLLM_IMAGE}
OPEN_WEBUI_IMAGE=${OPEN_WEBUI_IMAGE}
QDRANT_IMAGE=${QDRANT_IMAGE}
CADDY_IMAGE=${CADDY_IMAGE}
DOCLING_IMAGE=${DOCLING_IMAGE}
TIKA_IMAGE=${TIKA_IMAGE}
RAG_1C_QDRANT_IMAGE=${RAG_1C_QDRANT_IMAGE}
RAG_AGENT_COMMIT=${RAG_AGENT_COMMIT}
RAG_AGENT_SHORT_COMMIT=${RAG_AGENT_SHORT_COMMIT}
RAG_1C_BACKEND=${RAG_1C_BACKEND}
RAG_1C_HTTP_BASE_URL=${RAG_1C_HTTP_BASE_URL}
RAG_1C_HTTP_AUTH=${RAG_1C_HTTP_AUTH}
RAG_1C_HTTP_USERNAME=${RAG_1C_HTTP_USERNAME}
RAG_1C_HTTP_PASSWORD=${RAG_1C_HTTP_PASSWORD}

MODEL_ID=${MODEL_ID}
SERVED_MODEL_NAME=${SERVED_MODEL_NAME}
MAX_MODEL_LEN=${MAX_MODEL_LEN}
MAX_NUM_SEQS=${MAX_NUM_SEQS}
MAX_NUM_QUEUED_REQS=${MAX_NUM_QUEUED_REQS}
GPU_MEMORY_UTILIZATION=${GPU_MEMORY_UTILIZATION}
GPU_COUNT=${GPU_COUNT}
TENSOR_PARALLEL_SIZE=${TENSOR_PARALLEL_SIZE}
SHM_SIZE=${SHM_SIZE}
HF_TOKEN=

VLLM_API_KEY=$(random_hex 32)
QDRANT_API_KEY=$(random_hex 32)
DOCLING_API_KEY=$(random_hex 32)
RAG_1C_QDRANT_API_KEY=$(random_hex 32)
RAG_MCP_TOKEN=$(random_hex 32)
WEBUI_SECRET_KEY=$(random_hex 32)
WEBUI_ADMIN_EMAIL=${ADMIN_EMAIL}
WEBUI_ADMIN_PASSWORD=$(random_hex 24)
WEBUI_ADMIN_NAME="${ADMIN_NAME}"

RAG_EMBEDDING_MODEL=${RAG_EMBEDDING_MODEL}
OFFLINE_MODE=false
ENABLE_BACKUP_TIMER=${ENABLE_BACKUP_TIMER}
BACKUP_RETENTION_DAYS=${BACKUP_RETENTION_DAYS}
BACKUP_DIR=${INSTALL_DIR}/backups
READY_TIMEOUT=${READY_TIMEOUT}
EOF
  chmod 600 "${INSTALL_DIR}/.env"
  load_env
}

validate_config() {
  load_env
  [[ "${AI_DOMAIN}" =~ ^[A-Za-z0-9.-]+$ ]] || die "AI_DOMAIN: только латинские буквы, цифры, точки и дефисы."
  [[ "${SERVED_MODEL_NAME}" =~ ^[A-Za-z0-9._-]+$ ]] || die "SERVED_MODEL_NAME содержит недопустимые символы."
  [[ "${MAX_MODEL_LEN}" =~ ^[0-9]+$ && "${MAX_NUM_SEQS}" =~ ^[0-9]+$ ]] || die "MAX_MODEL_LEN и MAX_NUM_SEQS должны быть целыми числами."
  [[ "${GPU_COUNT}" =~ ^[0-9]+$ && "${TENSOR_PARALLEL_SIZE}" =~ ^[0-9]+$ ]] || die "GPU_COUNT и TENSOR_PARALLEL_SIZE должны быть целыми числами."
  [[ "${GPU_MEMORY_UTILIZATION}" =~ ^0\.[0-9]+$|^1\.0$ ]] || die "GPU_MEMORY_UTILIZATION: число от 0 до 1, например 0.90."
  [[ "${ALLOWED_CIDRS}" =~ ^[0-9A-Fa-f:./[:space:]]+$ ]] || die "ALLOWED_CIDRS содержит недопустимые символы."
  [[ "${TLS_MODE}" == "internal" || "${TLS_MODE}" == "custom" ]] || die "TLS_MODE должен быть internal или custom."
  [[ "${RAG_AGENT_COMMIT}" =~ ^[0-9a-f]{40}$ ]] || die "RAG_AGENT_COMMIT должен содержать полный 40-символьный SHA коммита."
  [[ "${RAG_AGENT_SHORT_COMMIT}" =~ ^[A-Za-z0-9._-]+$ ]] || die "RAG_AGENT_SHORT_COMMIT содержит недопустимые символы."
  [[ "${RAG_1C_BACKEND}" == "none" || "${RAG_1C_BACKEND}" == "http" ]] || die "RAG_1C_BACKEND должен быть none или http."
  [[ -n "${DOCLING_API_KEY}" && -n "${RAG_1C_QDRANT_API_KEY}" && -n "${RAG_MCP_TOKEN}" ]] || die "Новые ключи OCR/Qdrant/MCP не должны быть пустыми."
  if [[ "${TLS_MODE}" == "custom" ]]; then
    [[ -s "${INSTALL_DIR}/tls/fullchain.pem" && -s "${INSTALL_DIR}/tls/privkey.pem" ]] || \
      die "Для TLS_MODE=custom поместите сертификат и ключ в ${INSTALL_DIR}/tls/fullchain.pem и privkey.pem."
  fi
}

prepare_1c_agent_source() {
  local source_dir="${INSTALL_DIR}/src/1c-mcp-rag-agent"
  local marker="${source_dir}/.source-commit"
  local tmp archive
  if [[ -f "${marker}" ]] && [[ "$(<"${marker}")" == "${RAG_AGENT_COMMIT}" ]] \
      && [[ -f "${source_dir}/main.py" && -f "${source_dir}/requirements.txt" && -f "${source_dir}/config.example.yaml" ]]; then
    log "Исходники 1C RAG Agent уже соответствуют коммиту ${RAG_AGENT_SHORT_COMMIT}."
    return 0
  fi
  if [[ -e "${source_dir}" && ! -f "${marker}" ]]; then
    die "Каталог ${source_dir} существует без метки управляемого источника. Сохраните его отдельно и повторите config."
  fi

  log "Загружаю malsem32/1c-mcp-rag-agent, коммит ${RAG_AGENT_COMMIT}."
  tmp="$(mktemp -d)"
  archive="${tmp}/agent.tar.gz"
  if ! curl -fsSL --retry 3 \
      "https://codeload.github.com/malsem32/1c-mcp-rag-agent/tar.gz/${RAG_AGENT_COMMIT}" \
      -o "${archive}"; then
    rm -rf "${tmp}"
    die "Не удалось скачать исходники агента. Проверьте доступ к GitHub/codeload.github.com."
  fi
  mkdir -p "${tmp}/source"
  if ! tar -xzf "${archive}" -C "${tmp}/source" --strip-components=1; then
    rm -rf "${tmp}"
    die "Архив исходников агента повреждён или имеет неожиданную структуру."
  fi
  if [[ ! -f "${tmp}/source/main.py" || ! -f "${tmp}/source/requirements.txt" || ! -f "${tmp}/source/config.example.yaml" ]]; then
    rm -rf "${tmp}"
    die "В скачанном коммите отсутствуют обязательные файлы агента."
  fi
  rm -rf "${source_dir}"
  mkdir -p "$(dirname "${source_dir}")"
  mv "${tmp}/source" "${source_dir}"
  printf '%s\n' "${RAG_AGENT_COMMIT}" > "${marker}"
  cat > "${source_dir}/.dockerignore" <<'EOF'
.git
.venv
__pycache__
*.pyc
.env
config.yaml
config.yaml.bak
.source-commit
knowledge/qdrant_data
knowledge/qdrant_ready
knowledge/qdrant_mirror
knowledge/код_конфигурации
exports
uploads
EOF
  rm -rf "${tmp}"
}

render_1c_agent() {
  mkdir -p "${INSTALL_DIR}/1c-rag"
  # Отдельный lock прямых зависимостей: fastmcp 4.x / mcp 2.x несовместимы
  # с mcp_compat.py зафиксированного коммита агента.
  cat > "${INSTALL_DIR}/src/1c-mcp-rag-agent/requirements.docker.txt" <<'EOF'
fastmcp==2.14.7
mcp==1.30.0
httpx==0.29.0
openai==3.69.1
PyYAML==6.0.5
openpyxl==3.1.5
qdrant-client==1.13.3
fastembed==0.10.0
numpy==2.5.5
pywin32==306; sys_platform == "win32"
snowballstemmer==3.2.1
EOF
  cat > "${INSTALL_DIR}/1c-rag.Dockerfile" <<'EOF'
FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1 \
    PYTHONUTF8=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /app
COPY requirements.docker.txt .
RUN apt-get update \
    && apt-get install -y --no-install-recommends libgomp1 \
    && rm -rf /var/lib/apt/lists/* \
    && pip install -r requirements.docker.txt
COPY . .
CMD ["python", "main.py", "--transport", "http", "--host", "0.0.0.0", "--port", "8100"]
EOF

  if [[ -f "${INSTALL_DIR}/1c-rag/config.yaml" ]]; then
    log "Сохраняю пользовательский ${INSTALL_DIR}/1c-rag/config.yaml."
  else
    cp "${INSTALL_DIR}/src/1c-mcp-rag-agent/config.example.yaml" "${INSTALL_DIR}/1c-rag/config.yaml"
    python3 - "${INSTALL_DIR}/1c-rag/config.yaml" "${SERVED_MODEL_NAME}" "${MAX_MODEL_LEN}" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
model = sys.argv[2]
context_window = sys.argv[3]
lines = path.read_text(encoding='utf-8').splitlines()
out = []
section = ''
for line in lines:
    if line and not line[0].isspace() and not line.startswith('#'):
        section = line.split(':', 1)[0]
        if line.startswith('backend:'):
            line = 'backend: none'
    elif section == 'paths' and line.startswith('  code_dir:'):
        line = '  code_dir: "/app/data/dump"'
    elif section == 'qdrant' and line.startswith('  url:'):
        line = '  url: "http://qdrant-1c:6333"'
    elif section == 'llm':
        if line.startswith('  provider:'):
            line = '  provider: custom'
        elif line.startswith('  model:'):
            line = f'  model: "{model}"'
        elif line.startswith('  base_url:'):
            line = '  base_url: "http://vllm:8000/v1"'
        elif line.startswith('  context_window:'):
            line = f'  context_window: {context_window}'
    elif section == 'agent' and line.startswith('  read_only:'):
        line = '  read_only: true'
    out.append(line)
path.write_text('\n'.join(out) + '\n', encoding='utf-8')
PY
  fi
  chmod 600 "${INSTALL_DIR}/1c-rag/config.yaml"
}

render_compose() {
  cat > "${INSTALL_DIR}/compose.yaml" <<'EOF'
name: corp-ai

x-default-logging: &default-logging
  driver: json-file
  options:
    max-size: "50m"
    max-file: "5"

services:
  vllm:
    image: ${VLLM_IMAGE}
    restart: unless-stopped
    ipc: host
    shm_size: ${SHM_SIZE}
    environment:
      HF_HOME: /root/.cache/huggingface
      HF_TOKEN: ${HF_TOKEN:-}
      NVIDIA_VISIBLE_DEVICES: all
      NVIDIA_DRIVER_CAPABILITIES: compute,utility
    volumes:
      - ./data/hf-cache:/root/.cache/huggingface
    command:
      - --model
      - ${MODEL_ID}
      - --served-model-name
      - ${SERVED_MODEL_NAME}
      - --host
      - 0.0.0.0
      - --port
      - "8000"
      - --api-key
      - ${VLLM_API_KEY}
      - --tensor-parallel-size
      - ${TENSOR_PARALLEL_SIZE}
      - --max-model-len
      - ${MAX_MODEL_LEN}
      - --max-num-seqs
      - ${MAX_NUM_SEQS}
      - --max-num-queued-reqs
      - ${MAX_NUM_QUEUED_REQS}
      - --gpu-memory-utilization
      - ${GPU_MEMORY_UTILIZATION}
      - --enable-prefix-caching
      - --disable-fastapi-docs
      - --max-log-len
      - "64"
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: ${GPU_COUNT}
              capabilities: [gpu]
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=5)"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 20m
    networks: [ai-internal]
    logging: *default-logging

  qdrant:
    image: ${QDRANT_IMAGE}
    restart: unless-stopped
    environment:
      QDRANT__SERVICE__API_KEY: ${QDRANT_API_KEY}
      QDRANT__LOG_LEVEL: INFO
    volumes:
      - ./data/qdrant:/qdrant/storage
    security_opt:
      - no-new-privileges:true
    networks: [ai-internal]
    logging: *default-logging

  open-webui:
    image: ${OPEN_WEBUI_IMAGE}
    restart: unless-stopped
    depends_on:
      - vllm
      - qdrant
      - docling
      - tika
      - 1c-rag
    environment:
      WEBUI_URL: ${WEBUI_URL}
      WEBUI_NAME: Корпоративный ИИ
      WEBUI_SECRET_KEY: ${WEBUI_SECRET_KEY}
      WEBUI_AUTH: "true"
      WEBUI_ADMIN_EMAIL: ${WEBUI_ADMIN_EMAIL}
      WEBUI_ADMIN_PASSWORD: ${WEBUI_ADMIN_PASSWORD:-}
      WEBUI_ADMIN_NAME: ${WEBUI_ADMIN_NAME}
      ENABLE_SIGNUP: "false"
      ENABLE_INITIAL_ADMIN_SIGNUP: "false"
      DEFAULT_USER_ROLE: pending
      ENABLE_PASSWORD_VALIDATION: "true"
      PASSWORD_VALIDATION_REGEX_PATTERN: "^.{12,}$"
      PASSWORD_VALIDATION_HINT: "Минимум 12 символов"
      ENABLE_LOGIN_FORM: "true"
      ENABLE_OLLAMA_API: "false"
      OPENAI_API_BASE_URL: http://vllm:8000/v1
      OPENAI_API_KEY: ${VLLM_API_KEY}
      ENABLE_OPENAI_API_PASSTHROUGH: "false"
      ENABLE_API_KEYS: "true"
      USER_PERMISSIONS_FEATURES_API_KEYS: "false"
      ENABLE_ADMIN_CHAT_ACCESS: "false"
      ENABLE_ADMIN_EXPORT: "false"
      ENABLE_COMMUNITY_SHARING: "false"
      ENABLE_CODE_EXECUTION: "false"
      ENABLE_CODE_INTERPRETER: "false"
      ENABLE_PLUGINS: "false"
      ENABLE_TOOL_SERVERS: "true"
      ENABLE_PIP_INSTALL_FRONTMATTER_REQUIREMENTS: "false"
      ENABLE_RAG_WEB_SEARCH: "false"
      ENABLE_IMAGE_GENERATION: "false"
      ENABLE_VERSION_UPDATE_CHECK: "false"
      OFFLINE_MODE: ${OFFLINE_MODE:-false}
      VECTOR_DB: qdrant
      QDRANT_URI: http://qdrant:6333
      QDRANT_API_KEY: ${QDRANT_API_KEY}
      ENABLE_QDRANT_MULTITENANCY_MODE: "true"
      RAG_EMBEDDING_MODEL: ${RAG_EMBEDDING_MODEL}
      CONTENT_EXTRACTION_ENGINE: docling
      DOCLING_SERVER_URL: http://docling:5001
      DOCLING_API_KEY: ${DOCLING_API_KEY}
      DOCLING_API_TIMEOUT: "600"
      DOCLING_PARAMS: '{"do_ocr":true,"force_ocr":false,"ocr_engine":"easyocr","ocr_lang":["ru","en"],"table_mode":"accurate","pipeline":"standard"}'
      TIKA_SERVER_URL: http://tika:9998
      TIKA_SERVER_VERSION: "4"
      RAG_TOP_K: "5"
      CHUNK_SIZE: "1000"
      CHUNK_OVERLAP: "150"
      ENABLE_PERSISTENT_CONFIG: "true"
      FORWARDED_ALLOW_IPS: "*"
      CORS_ALLOW_ORIGIN: ${WEBUI_URL}
      UVICORN_WORKERS: "1"
      THREAD_POOL_SIZE: "200"
      GLOBAL_LOG_LEVEL: INFO
      LOG_FORMAT: json
      LOGURU_DIAGNOSE: "false"
      AUDIT_LOG_LEVEL: METADATA
      ENABLE_AUDIT_LOGS_FILE: "true"
      TZ: ${TIMEZONE}
    volumes:
      - ./data/open-webui:/app/backend/data
    security_opt:
      - no-new-privileges:true
    healthcheck:
      test: ["CMD", "python3", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=5)"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 3m
    networks: [ai-internal]
    logging: *default-logging

  docling:
    image: ${DOCLING_IMAGE}
    restart: unless-stopped
    environment:
      DOCLING_SERVE_API_KEY: ${DOCLING_API_KEY}
      DOCLING_SERVE_ENABLE_UI: "false"
      DOCLING_SERVE_ENABLE_REMOTE_SERVICES: "false"
      DOCLING_SERVE_ENABLE_CALLBACKS: "false"
      DOCLING_SERVE_MAX_SYNC_WAIT: "120"
      UVICORN_WORKERS: "1"
      OMP_NUM_THREADS: "4"
      MKL_NUM_THREADS: "4"
    security_opt:
      - no-new-privileges:true
    healthcheck:
      test: ["CMD", "python", "-c", "import os,urllib.request; r=urllib.request.Request('http://127.0.0.1:5001/health',headers={'X-Api-Key':os.environ['DOCLING_SERVE_API_KEY']}); urllib.request.urlopen(r,timeout=5)"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 3m
    networks: [ai-internal]
    logging: *default-logging

  tika:
    image: ${TIKA_IMAGE}
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    networks: [ai-internal]
    logging: *default-logging

  qdrant-1c:
    image: ${RAG_1C_QDRANT_IMAGE}
    restart: unless-stopped
    environment:
      QDRANT__SERVICE__API_KEY: ${RAG_1C_QDRANT_API_KEY}
      QDRANT__LOG_LEVEL: INFO
    volumes:
      - ./data/qdrant-1c:/qdrant/storage
    security_opt:
      - no-new-privileges:true
    networks: [ai-internal]
    logging: *default-logging

  1c-rag:
    build:
      context: ./src/1c-mcp-rag-agent
      dockerfile: ../../1c-rag.Dockerfile
    image: corp-ai/1c-mcp-rag-agent:${RAG_AGENT_SHORT_COMMIT}
    pull_policy: build
    restart: unless-stopped
    depends_on:
      - vllm
      - qdrant-1c
    environment:
      RAG_BACKEND: ${RAG_1C_BACKEND:-none}
      RAG_CODE_DIR: /app/data/dump
      RAG_HTTP_BASE_URL: ${RAG_1C_HTTP_BASE_URL:-}
      RAG_HTTP_AUTH: ${RAG_1C_HTTP_AUTH:-basic}
      RAG_HTTP_USERNAME: ${RAG_1C_HTTP_USERNAME:-}
      RAG_HTTP_PASSWORD: ${RAG_1C_HTTP_PASSWORD:-}
      RAG_MCP_HOST: 0.0.0.0
      RAG_MCP_PORT: "8100"
      RAG_MCP_TOKEN: ${RAG_MCP_TOKEN}
      QDRANT_API_KEY: ${RAG_1C_QDRANT_API_KEY}
      RAG_LLM_PROVIDER: custom
      RAG_LLM_BASE_URL: http://vllm:8000/v1
      RAG_LLM_API_KEY: ${VLLM_API_KEY}
      RAG_LLM_MODEL: ${SERVED_MODEL_NAME}
      RAG_LLM_CONTEXT_WINDOW: ${MAX_MODEL_LEN}
      FASTEMBED_CACHE_PATH: /app/data/fastembed
      FASTMCP_SHOW_SERVER_BANNER: "false"
      FASTMCP_CHECK_FOR_UPDATES: "off"
    volumes:
      - ./1c-rag/config.yaml:/app/config.yaml:ro
      - ./data/1c-rag/dump:/app/data/dump:ro
      - ./data/1c-rag/qdrant_ready:/app/knowledge/qdrant_ready
      - ./data/1c-rag/qdrant_mirror:/app/knowledge/qdrant_mirror
      - ./data/1c-rag/exports:/app/exports
      - ./data/1c-rag/uploads:/app/uploads
      - ./data/1c-rag/fastembed:/app/data/fastembed
    security_opt:
      - no-new-privileges:true
    healthcheck:
      test: ["CMD", "python", "-c", "import socket; s=socket.create_connection(('127.0.0.1',8100),5); s.close()"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 3m
    networks: [ai-internal]
    logging: *default-logging

  caddy:
    image: ${CADDY_IMAGE}
    restart: unless-stopped
    depends_on:
      - open-webui
      - vllm
    ports:
      - "${HTTP_BIND_IP}:80:80"
      - "${HTTP_BIND_IP}:443:443"
    environment:
      AI_DOMAIN: ${AI_DOMAIN}
      ALLOWED_CIDRS: ${ALLOWED_CIDRS}
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./data/caddy:/data
      - ./data/caddy-config:/config
      - ./tls:/etc/caddy/tls:ro
    security_opt:
      - no-new-privileges:true
    networks: [ai-internal]
    logging: *default-logging

networks:
  ai-internal:
    driver: bridge
EOF
}

render_caddyfile() {
  local tls_directive
  if [[ "${TLS_MODE}" == "custom" ]]; then
    tls_directive="tls /etc/caddy/tls/fullchain.pem /etc/caddy/tls/privkey.pem"
  else
    tls_directive="tls internal"
  fi

  cat > "${INSTALL_DIR}/Caddyfile" <<EOF
https://${AI_DOMAIN} {
    ${tls_directive}
    encode zstd gzip

    # Доступ только из разрешённых сетей. Измените ALLOWED_CIDRS в .env при необходимости.
    @denied not remote_ip ${ALLOWED_CIDRS}
    respond @denied "Forbidden" 403

    # OpenAI-совместимый API для серверных интеграций, включая 1С.
    handle /v1/* {
        reverse_proxy vllm:8000 {
            flush_interval -1
            transport http {
                read_timeout 600s
            }
        }
    }

    # Веб-интерфейс сотрудников.
    handle {
        reverse_proxy open-webui:8080 {
            flush_interval -1
            transport http {
                read_timeout 600s
            }
        }
    }

    log {
        output stdout
        format json
    }
}
EOF
}

render_manage_script() {
  cat > "${INSTALL_DIR}/manage.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${INSTALL_DIR}"
set -a
. ./.env
set +a
READY_TIMEOUT="${READY_TIMEOUT:-3600}"

log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }
dc() { docker compose --env-file .env -f compose.yaml "$@"; }

local_url() {
  local path="$1"
  printf 'https://%s%s' "${AI_DOMAIN}" "${path}"
}

api_models() {
  curl -fsSk --max-time 20 \
    --resolve "${AI_DOMAIN}:443:127.0.0.1" \
    -H "Authorization: Bearer ${VLLM_API_KEY}" \
    "$(local_url /v1/models)"
}

web_health() {
  curl -fsSk --max-time 20 \
    --resolve "${AI_DOMAIN}:443:127.0.0.1" \
    "$(local_url /health)" >/dev/null
}

qdrant_health() {
  dc exec -T open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://qdrant:6333/healthz',timeout=5)" >/dev/null 2>&1
}

qdrant_1c_health() {
  dc exec -T open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://qdrant-1c:6333/healthz',timeout=5)" >/dev/null 2>&1
}

docling_health() {
  dc exec -T open-webui python3 -c "import os,urllib.request; r=urllib.request.Request('http://docling:5001/health',headers={'X-Api-Key':os.environ['DOCLING_API_KEY']}); urllib.request.urlopen(r,timeout=5)" >/dev/null 2>&1
}

tika_health() {
  dc exec -T open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://tika:9998/version',timeout=5)" >/dev/null 2>&1
}

agent_health() {
  dc exec -T 1c-rag python -c "import socket; s=socket.create_connection(('127.0.0.1',8100),5); s.close()" >/dev/null 2>&1
}

supporting_services_ready() {
  qdrant_health && qdrant_1c_health && docling_health && tika_health && agent_health
}

test_document_services() {
  log "Проверяю Qdrant, Docling и Tika во внутренней Docker-сети."
  qdrant_health || die 'Qdrant Open WebUI не отвечает.'
  qdrant_1c_health || die 'Qdrant агента 1С не отвечает.'
  docling_health || die 'Docling не отвечает или отклоняет X-Api-Key.'
  tika_health || die 'Tika не отвечает.'
  echo 'Qdrant, Docling и Tika: OK'
}

test_1c_mcp() {
  log "Проверяю MCP initialize с Bearer-токеном."
  dc exec -T 1c-rag python - <<'PY'
import json
import os
import urllib.request

payload = json.dumps({
    'jsonrpc': '2.0',
    'id': 1,
    'method': 'initialize',
    'params': {
        'protocolVersion': '2025-03-26',
        'capabilities': {},
        'clientInfo': {'name': 'corp-ai-check', 'version': '1.0'},
    },
}).encode()
request = urllib.request.Request(
    'http://127.0.0.1:8100/mcp',
    data=payload,
    headers={
        'Authorization': 'Bearer ' + os.environ['RAG_MCP_TOKEN'],
        'Content-Type': 'application/json',
        'Accept': 'application/json, text/event-stream',
    },
)
with urllib.request.urlopen(request, timeout=30) as response:
    data = json.loads(response.read())
if 'result' not in data:
    raise SystemExit(f'MCP initialize без result: {data}')
print('MCP 1C RAG Agent: OK')
PY
}

wait_ready() {
  log "Ожидаю готовность API и веб-интерфейса (до ${READY_TIMEOUT} сек.). Первая загрузка модели может быть долгой."
  local start=$SECONDS
  while (( SECONDS - start < READY_TIMEOUT )); do
    if api_models >/dev/null 2>&1 && web_health >/dev/null 2>&1 && supporting_services_ready; then
      log "Модель, веб-интерфейс, OCR, Qdrant и MCP отвечают."
      return 0
    fi
    sleep 20
  done
  dc ps || true
  warn_last_logs
  die "Сервисы не стали готовы за отведённое время. Загрузка модели может ещё продолжаться — проверьте: $0 logs vllm"
}

warn_last_logs() {
  printf '\n--- Последние сообщения vLLM ---\n' >&2
  dc logs --tail=40 vllm >&2 || true
  printf '\n--- Последние сообщения Open WebUI ---\n' >&2
  dc logs --tail=30 open-webui >&2 || true
  printf '\n--- Последние сообщения Docling ---\n' >&2
  dc logs --tail=20 docling >&2 || true
  printf '\n--- Последние сообщения Tika ---\n' >&2
  dc logs --tail=20 tika >&2 || true
  printf '\n--- Последние сообщения 1C RAG Agent ---\n' >&2
  dc logs --tail=30 1c-rag >&2 || true
  printf '\n--- Последние сообщения Caddy ---\n' >&2
  dc logs --tail=20 caddy >&2 || true
}

status() {
  dc ps
  printf '\n--- GPU ---\n'
  nvidia-smi || true
  printf '\n--- Память ---\n'
  free -h || true
  printf '\n--- Диски ---\n'
  df -h "${INSTALL_DIR}" /var/lib/docker 2>/dev/null || df -h "${INSTALL_DIR}"
  printf '\n--- Внутренние сервисы ---\n'
  if qdrant_health; then echo 'Qdrant Open WebUI: OK'; else echo 'Qdrant Open WebUI: не отвечает'; fi
  if qdrant_1c_health; then echo 'Qdrant 1C RAG: OK'; else echo 'Qdrant 1C RAG: не отвечает'; fi
  if docling_health; then echo 'Docling: OK'; else echo 'Docling: не отвечает'; fi
  if tika_health; then echo 'Tika: OK'; else echo 'Tika: не отвечает'; fi
  if agent_health; then echo 'MCP 1C RAG: порт отвечает'; else echo 'MCP 1C RAG: не отвечает'; fi
}

test_api() {
  log "Проверяю /v1/models."
  api_models | jq .
  log "Отправляю короткий тестовый запрос модели."
  local payload response
  payload=$(jq -n --arg model "${SERVED_MODEL_NAME}" '{model:$model,messages:[{role:"user",content:"Ответь одним словом: готов"}],temperature:0,max_tokens:32}')
  response=$(curl -fsSk --max-time 180 \
    --resolve "${AI_DOMAIN}:443:127.0.0.1" \
    -H "Authorization: Bearer ${VLLM_API_KEY}" \
    -H 'Content-Type: application/json' \
    -d "${payload}" "$(local_url /v1/chat/completions)")
  printf '%s' "${response}" | jq .
  printf '\nОтвет модели: '
  printf '%s' "${response}" | jq -r '.choices[0].message.content // "ПУСТОЙ ОТВЕТ"'
}

backup() {
  local backup_dir timestamp target tmp
  backup_dir="${BACKUP_DIR:-${INSTALL_DIR}/backups}"
  timestamp="$(date +%Y%m%d-%H%M%S)"
  target="${backup_dir}/ai-server-${timestamp}.tar.gz"
  tmp="${target}.partial"
  mkdir -p "${backup_dir}"

  log "Холодное резервное копирование: останавливаю веб-интерфейс, OCR, MCP и обе базы Qdrant."
  # Обязательно пытаемся поднять сервисы даже при ошибке stop/tar/checksum.
  trap 'dc start qdrant qdrant-1c docling tika 1c-rag open-webui caddy >/dev/null 2>&1 || true' EXIT
  dc stop caddy open-webui 1c-rag docling tika qdrant qdrant-1c
  tar --numeric-owner -czf "${tmp}" -C "${INSTALL_DIR}" \
    .env compose.yaml Caddyfile 1c-rag.Dockerfile 1c-rag/config.yaml \
    src/1c-mcp-rag-agent \
    data/open-webui data/qdrant data/qdrant-1c \
    data/1c-rag/dump data/1c-rag/qdrant_ready data/1c-rag/qdrant_mirror \
    data/1c-rag/exports data/1c-rag/uploads
  mv "${tmp}" "${target}"
  chmod 600 "${target}"
  (cd "${backup_dir}" && sha256sum "$(basename "${target}")" > "ai-server-${timestamp}.sha256")
  chmod 600 "${backup_dir}/ai-server-${timestamp}.sha256"
  dc start qdrant qdrant-1c docling tika 1c-rag open-webui caddy
  trap - EXIT
  find "${backup_dir}" -maxdepth 1 -type f -name 'ai-server-*.tar.gz' -mtime "+${BACKUP_RETENTION_DAYS:-14}" -delete
  find "${backup_dir}" -maxdepth 1 -type f -name 'ai-server-*.sha256' -mtime "+${BACKUP_RETENTION_DAYS:-14}" -delete
  log "Архив создан: ${target}"
  warn_backup_secrets
}

warn_backup_secrets() {
  printf 'ВАЖНО: архив содержит документы, чаты и секреты .env. Храните его на защищённом отдельном носителе.\n'
}

index_1c() {
  dc ps --status running --services | grep -qx 'qdrant-1c' || \
    die 'Сначала запустите стек: manage.sh start. Для индексации нужен qdrant-1c.'
  log 'Подготавливаю чанки выгрузки 1С и индексирую их в отдельный Qdrant. Это может занять часы на CPU.'
  dc run --rm --no-deps 1c-rag python scripts/full_qdrant_pipeline.py "$@"
  dc restart 1c-rag >/dev/null
  log 'Индексация завершена, агент перезапущен. Проверка: manage.sh 1c-status'
}

status_1c() {
  dc run --rm --no-deps 1c-rag python scripts/index_qdrant.py --status
}

mcp_info() {
  printf 'MCP URL для Open WebUI: http://1c-rag:8100/mcp\n'
  printf 'Authorization: Bearer %s\n' "${RAG_MCP_TOKEN}"
  printf 'Эти данные доступны только внутри Docker-сети; не публикуйте порт 8100 на хосте.\n'
}

update_stack() {
  backup
  log "Загружаю образы, указанные в .env, пересобираю агент и применяю обновление."
  dc pull
  dc build 1c-rag
  dc up -d --remove-orphans
  wait_ready
  test_api
  test_document_services
  test_1c_mcp
}

show_credentials() {
  grep -E '^WEBUI_ADMIN_(EMAIL|PASSWORD|NAME)=' .env || \
    echo 'Первичный пароль уже удалён из .env. Используйте восстановление пароля/учётную запись администратора.'
}

case "${1:-status}" in
  status)
    status
    ;;
  wait)
    wait_ready
    ;;
  check)
    wait_ready
    web_health
    test_api
    test_document_services
    test_1c_mcp
    ;;
  test)
    test_api
    ;;
  logs)
    shift || true
    dc logs --tail="${TAIL:-200}" "$@"
    ;;
  start|up)
    dc build 1c-rag
    dc up -d --remove-orphans
    ;;
  restart)
    dc up -d --remove-orphans --force-recreate
    ;;
  stop)
    dc stop
    ;;
  down)
    dc down
    ;;
  backup)
    backup
    ;;
  1c-index)
    shift || true
    index_1c "$@"
    ;;
  1c-index-recreate)
    shift || true
    index_1c --recreate "$@"
    ;;
  1c-status)
    status_1c
    ;;
  mcp-test)
    test_1c_mcp
    ;;
  mcp-info)
    mcp_info
    ;;
  update)
    update_stack
    ;;
  root-cert)
    [[ "${TLS_MODE}" == "internal" ]] || die 'При TLS_MODE=custom используется ваш корпоративный сертификат.'
    dc cp caddy:/data/caddy/pki/authorities/local/root.crt "${INSTALL_DIR}/caddy-root.crt"
    chmod 644 "${INSTALL_DIR}/caddy-root.crt"
    echo "Корневой сертификат: ${INSTALL_DIR}/caddy-root.crt"
    ;;
  credentials)
    show_credentials
    ;;
  load-test)
    python3 "${INSTALL_DIR}/load-test.py"
    ;;
  reconfigure)
    "${INSTALL_DIR}/install.sh" config
    ;;
  *)
    cat <<'USAGE'
Команды manage.sh:
  status       состояние контейнеров, GPU, RAM и дисков;
  wait         дождаться готовности сервисов;
  check        полная проверка, включая запрос к модели;
  test         тест OpenAI-совместимого API;
  logs [name]  журналы: vllm/open-webui/qdrant/docling/tika/qdrant-1c/1c-rag/caddy;
  start        собрать агент при необходимости и запустить контейнеры;
  restart      принудительно пересоздать контейнеры;
  stop|down    остановить без удаления данных;
  backup       холодная резервная копия;
  1c-index     подготовить и индексировать data/1c-rag/dump;
  1c-index-recreate  индексация с пересозданием коллекций;
  1c-status    состояние коллекций агента 1С;
  mcp-test     проверить MCP initialize и Bearer-аутентификацию;
  mcp-info     показать внутренний MCP URL и токен;
  update       backup + pull + build + запуск + проверка;
  root-cert    извлечь корневой сертификат внутреннего CA Caddy;
  credentials  показать первичные учётные данные, если они ещё в .env;
  load-test    нагрузочный тест; REQUESTS=20 CONCURRENCY=5 по умолчанию;
  reconfigure  заново сформировать конфигурацию из .env.
USAGE
    exit 1
    ;;
esac
EOF
  chmod 700 "${INSTALL_DIR}/manage.sh"
}

render_load_test() {
  cat > "${INSTALL_DIR}/load-test.py" <<'PY'
#!/usr/bin/env python3
"""Небольшой эталонный тест: не заменяет оценку качества на реальных задачах."""
import concurrent.futures
import json
import math
import os
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

DOMAIN = os.environ['AI_DOMAIN']
KEY = os.environ['VLLM_API_KEY']
MODEL = os.environ['SERVED_MODEL_NAME']
REQUESTS = int(os.environ.get('REQUESTS', '20'))
CONCURRENCY = int(os.environ.get('CONCURRENCY', '5'))
URL = f'https://{DOMAIN}/v1/chat/completions'


def one_request(number: int):
    payload = {
        'model': MODEL,
        'messages': [{'role': 'user', 'content': f'Коротко объясни, что такое регламент. Номер теста: {number}'}],
        'temperature': 0,
        'max_tokens': 128,
    }
    with tempfile.TemporaryDirectory(prefix='ai-load-') as td:
        body = Path(td) / 'request.json'
        result = Path(td) / 'response.json'
        body.write_text(json.dumps(payload, ensure_ascii=False), encoding='utf-8')
        cmd = [
            'curl', '-fsSk', '--max-time', '600',
            '--resolve', f'{DOMAIN}:443:127.0.0.1',
            '-H', f'Authorization: Bearer {KEY}',
            '-H', 'Content-Type: application/json',
            '--data-binary', f'@{body}', '-o', str(result),
            '-w', '%{time_total}', URL,
        ]
        started = time.monotonic()
        proc = subprocess.run(cmd, capture_output=True, text=True)
        wall = time.monotonic() - started
        if proc.returncode != 0:
            return {'ok': False, 'latency': wall, 'error': proc.stderr.strip()}
        try:
            data = json.loads(result.read_text(encoding='utf-8'))
            usage = data.get('usage') or {}
            return {
                'ok': True,
                'latency': float(proc.stdout.strip()),
                'prompt_tokens': usage.get('prompt_tokens', 0),
                'completion_tokens': usage.get('completion_tokens', 0),
            }
        except Exception as exc:
            return {'ok': False, 'latency': wall, 'error': str(exc)}


def percentile(values, p):
    if not values:
        return 0.0
    values = sorted(values)
    return values[min(len(values) - 1, math.ceil(len(values) * p) - 1)]


print(f'Запросов: {REQUESTS}; параллельно: {CONCURRENCY}; модель: {MODEL}')
started = time.monotonic()
with concurrent.futures.ThreadPoolExecutor(max_workers=CONCURRENCY) as pool:
    results = list(pool.map(one_request, range(1, REQUESTS + 1)))
wall = time.monotonic() - started
ok = [r for r in results if r['ok']]
errors = [r for r in results if not r['ok']]
latencies = [r['latency'] for r in ok]
completion = sum(r.get('completion_tokens', 0) for r in ok)
print(f'Успешно: {len(ok)}/{REQUESTS}; ошибок: {len(errors)}')
if latencies:
    print(f'Общее время: {wall:.2f} с')
    print(f'Задержка, средняя / p50 / p95 / max: {statistics.mean(latencies):.2f} / '
          f'{percentile(latencies, .50):.2f} / {percentile(latencies, .95):.2f} / {max(latencies):.2f} с')
    print(f'Сгенерировано токенов: {completion}; суммарно по стенке: {completion / wall:.2f} ток./с')
for error in errors[:5]:
    print('ОШИБКА:', error['error'])
raise SystemExit(1 if errors else 0)
PY
  chmod 700 "${INSTALL_DIR}/load-test.py"
}

install_backup_timer() {
  load_env
  if [[ "${ENABLE_BACKUP_TIMER:-1}" != "1" ]]; then
    systemctl disable --now ai-server-backup.timer >/dev/null 2>&1 || true
    return 0
  fi
  log "Настраиваю ежедневное резервное копирование на 03:30."
  cat > /etc/systemd/system/ai-server-backup.service <<EOF
[Unit]
Description=Cold backup of corporate AI server
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=${INSTALL_DIR}/manage.sh backup
EOF
  cat > /etc/systemd/system/ai-server-backup.timer <<'EOF'
[Unit]
Description=Daily corporate AI server backup

[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
  chmod 644 /etc/systemd/system/ai-server-backup.service /etc/systemd/system/ai-server-backup.timer
  systemctl daemon-reload
  systemctl enable --now ai-server-backup.timer
}

configure() {
  require_root
  check_host
  mkdir -p "${INSTALL_DIR}"/{data/open-webui,data/qdrant,data/qdrant-1c,data/hf-cache,data/caddy,data/caddy-config,tls,backups,src,1c-rag}
  mkdir -p "${INSTALL_DIR}/data/1c-rag"/{dump,qdrant_ready,qdrant_mirror,exports,uploads,fastembed}
  create_env
  validate_config
  prepare_1c_agent_source
  render_1c_agent
  log "Формирую compose.yaml, Caddyfile и служебные скрипты."
  render_compose
  render_caddyfile
  render_manage_script
  render_load_test
  chmod 600 "${INSTALL_DIR}/.env"
  chmod 700 "${INSTALL_DIR}/tls" "${INSTALL_DIR}/backups"

  if [[ "$(readlink -f "$0")" != "$(readlink -f "${INSTALL_DIR}/install.sh" 2>/dev/null || true)" ]]; then
    install -m 700 "$0" "${INSTALL_DIR}/install.sh"
  fi
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    dc config -q
  else
    warn "Docker Compose пока недоступен; YAML будет проверен при запуске prepare/start."
  fi
}

start_stack() {
  require_root
  [[ -f "${INSTALL_DIR}/compose.yaml" ]] || die "Сначала выполните config."
  load_env
  dc config -q
  log "Загружаю контейнерные образы. Это может занять заметное время."
  dc pull
  log "Собираю 1C RAG Agent из исходников зафиксированного коммита."
  dc build 1c-rag
  log "Проверяю доступность GPU внутри контейнера vLLM."
  docker run --rm --gpus all --entrypoint nvidia-smi "${VLLM_IMAGE}"
  dc up -d --remove-orphans
  install_backup_timer
  if [[ "${WAIT_READY}" == "1" ]]; then
    "${INSTALL_DIR}/manage.sh" wait
  else
    warn "Запуск выполнен без ожидания готовности. Проверка: ${INSTALL_DIR}/manage.sh check"
  fi
}

final_info() {
  load_env
  cat <<EOF

Готово. Адрес: https://${AI_DOMAIN}
Каталог: ${INSTALL_DIR}

Первичный администратор: ${WEBUI_ADMIN_EMAIL}
Пароль посмотрите командой:
  sudo ${INSTALL_DIR}/manage.sh credentials

После первого входа смените пароль и удалите WEBUI_ADMIN_PASSWORD из .env,
затем выполните: sudo ${INSTALL_DIR}/manage.sh restart

Проверка:       sudo ${INSTALL_DIR}/manage.sh check
Состояние:      sudo ${INSTALL_DIR}/manage.sh status
Журналы vLLM:   sudo ${INSTALL_DIR}/manage.sh logs vllm
Журналы агента: sudo ${INSTALL_DIR}/manage.sh logs 1c-rag
MCP для Open WebUI: sudo ${INSTALL_DIR}/manage.sh mcp-info
Выгрузка 1С:    ${INSTALL_DIR}/data/1c-rag/dump
Индексация 1С:  sudo ${INSTALL_DIR}/manage.sh 1c-index
Нагрузочный тест: sudo ${INSTALL_DIR}/manage.sh load-test
EOF
}

case "${1:-}" in
  all|install)
    prepare_host
    if [[ "${REBOOT_REQUIRED}" == "1" || -f /var/run/reboot-required ]]; then
      exit 0
    fi
    configure
    start_stack
    final_info
    ;;
  prepare)
    prepare_host
    ;;
  config|configure)
    configure
    ;;
  start|up)
    start_stack
    final_info
    ;;
  check)
    [[ -x "${INSTALL_DIR}/manage.sh" ]] || die "Комплект ещё не развёрнут."
    "${INSTALL_DIR}/manage.sh" check
    ;;
  stop)
    [[ -x "${INSTALL_DIR}/manage.sh" ]] || die "Комплект ещё не развёрнут."
    "${INSTALL_DIR}/manage.sh" stop
    ;;
  backup)
    [[ -x "${INSTALL_DIR}/manage.sh" ]] || die "Комплект ещё не развёрнут."
    "${INSTALL_DIR}/manage.sh" backup
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage
    exit 1
    ;;
esac
