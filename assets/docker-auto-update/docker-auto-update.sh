#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
BASE_DIR_DEFAULT="$SCRIPT_DIR"
CONFIG_FILE="${CONFIG_FILE:-${SCRIPT_DIR}/auto-update.conf}"
[ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"

ROOT_DIR="${ROOT_DIR:-$(dirname -- "$BASE_DIR_DEFAULT")}"
BASE_DIR="${BASE_DIR:-$BASE_DIR_DEFAULT}"
LOG_DIR="${LOG_DIR:-$BASE_DIR/logs}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-7}"
DOCKCHECK_EXTRA_ARGS="${DOCKCHECK_EXTRA_ARGS:--m -t 30}"
AUTO_PRUNE="${AUTO_PRUNE:-false}"
DELAY_DAYS="${DELAY_DAYS:-0}"
CHECK_MAC="${CHECK_MAC:-true}"
HEARTBEAT_INTERVAL="${HEARTBEAT_INTERVAL:-15}"
HEARTBEAT_SILENCE_SECONDS="${HEARTBEAT_SILENCE_SECONDS:-60}"
DOCKCHECK_TIMEOUT="${DOCKCHECK_TIMEOUT:-1800}"
DOCKCHECK_TIMEOUT_GRACE="${DOCKCHECK_TIMEOUT_GRACE:-30}"
LOCK_WAIT_SECONDS="${LOCK_WAIT_SECONDS:-30}"

if ! [[ "$DOCKCHECK_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
  echo "❌ DOCKCHECK_TIMEOUT 必须是大于 0 的秒数：$DOCKCHECK_TIMEOUT"
  exit 2
fi
if ! [[ "$DOCKCHECK_TIMEOUT_GRACE" =~ ^[0-9]+$ ]]; then
  echo "❌ DOCKCHECK_TIMEOUT_GRACE 必须是非负秒数：$DOCKCHECK_TIMEOUT_GRACE"
  exit 2
fi
if ! [[ "$LOCK_WAIT_SECONDS" =~ ^[1-9][0-9]*$ ]]; then
  echo "❌ LOCK_WAIT_SECONDS 必须是大于 0 的秒数：$LOCK_WAIT_SECONDS"
  exit 2
fi
if ! [[ "$HEARTBEAT_SILENCE_SECONDS" =~ ^[1-9][0-9]*$ ]]; then
  echo "❌ HEARTBEAT_SILENCE_SECONDS 必须是大于 0 的秒数：$HEARTBEAT_SILENCE_SECONDS"
  exit 2
fi
if ! [[ "$HEARTBEAT_INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
  echo "❌ HEARTBEAT_INTERVAL 必须是大于 0 的秒数：$HEARTBEAT_INTERVAL"
  exit 2
fi
if ! [[ "$DELAY_DAYS" =~ ^[0-9]+$ ]]; then
  echo "❌ DELAY_DAYS 必须是非负整数：$DELAY_DAYS"
  exit 2
fi
if [ ! -t 0 ] && ! command -v setsid >/dev/null 2>&1; then
  echo "❌ 未找到 setsid，无法安全管理 Dockcheck 的非交互超时子进程。"
  exit 1
fi

mkdir -p "$LOG_DIR"
LOCK_FILE="$BASE_DIR/.docker-auto-update.lock"
RUN_INFO_FILE="$BASE_DIR/.docker-auto-update.running"
LOG_FILE="$LOG_DIR/update-$(date +%Y%m%d).log"

find_lock_owner() {
  local candidate cmd

  if [ -r "$RUN_INFO_FILE" ]; then
    read -r candidate _ < "$RUN_INFO_FILE" || true
    if [[ "$candidate" =~ ^[0-9]+$ ]] && [ "$candidate" != "$$" ] && kill -0 "$candidate" 2>/dev/null; then
      cmd="$(ps -p "$candidate" -o args= 2>/dev/null || true)"
      case "$cmd" in
        *"$BASE_DIR/docker-auto-update.sh"*|*"docker-auto-update.sh"*)
          printf '%s\n' "$candidate"
          return 0
          ;;
      esac
    fi
  fi

  command -v fuser >/dev/null 2>&1 || return 1
  for candidate in $(fuser "$LOCK_FILE" 2>/dev/null); do
    [ "$candidate" = "$$" ] && continue
    cmd="$(ps -p "$candidate" -o args= 2>/dev/null || true)"
    case "$cmd" in
      *"$BASE_DIR/docker-auto-update.sh"*|*"docker-auto-update.sh"*|*"$BASE_DIR/dockcheck.sh"*)
        printf '%s\n' "$candidate"
        return 0
        ;;
    esac
  done
  return 1
}

terminate_process_tree() {
  local parent="$1" signal="${2:-TERM}" child

  if command -v pgrep >/dev/null 2>&1; then
    while IFS= read -r child; do
      [ -n "$child" ] && terminate_process_tree "$child" "$signal"
    done < <(pgrep -P "$parent" 2>/dev/null || true)
  fi
  kill "-$signal" "$parent" 2>/dev/null || true
}

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  owner_pid="$(find_lock_owner || true)"
  if [ -z "$owner_pid" ]; then
    echo "❌ Dockcheck 锁已被占用，但无法可靠识别持有进程；未终止任何进程。"
    echo "$(date -Is) Dockcheck lock is held; owner could not be identified" >> "$LOG_FILE"
    exit 1
  fi

  if [ ! -t 0 ]; then
    echo "⚠️ Dockcheck 已有任务运行中（PID $owner_pid）；非交互任务不会终止已有任务。"
    echo "$(date -Is) Dockcheck lock held by pid=$owner_pid; non-interactive run cancelled" >> "$LOG_FILE"
    exit 1
  fi

  echo "⚠️ Dockcheck 已有任务运行中（PID $owner_pid）。"
  echo "1）强制终止旧任务及其子进程，再继续本次任务"
  echo "0）返回"
  read -r -p "请输入要操作的序号: " replace_choice
  if [ "$replace_choice" != "1" ]; then
    echo "ℹ️ 已取消，本次未执行。"
    exit 0
  fi

  echo "⚠️ 正在终止旧 Dockcheck 任务及其子进程..."
  echo "$(date -Is) terminating existing Dockcheck run: pid=$owner_pid" >> "$LOG_FILE"
  terminate_process_tree "$owner_pid" TERM
  if ! flock -w "$LOCK_WAIT_SECONDS" 9; then
    force_pid="$(find_lock_owner || true)"
    force_pid="${force_pid:-$owner_pid}"
    echo "⚠️ 等待 ${LOCK_WAIT_SECONDS}s 后旧任务仍未释放锁；正在强制终止 PID $force_pid..."
    terminate_process_tree "$force_pid" KILL
    if ! flock -w 5 9; then
      echo "❌ 强制终止后旧 Dockcheck 任务仍未释放锁；本次未执行。"
      echo "$(date -Is) existing Dockcheck run did not release lock after forced termination" >> "$LOG_FILE"
      exit 1
    fi
  fi
  echo "✅ 旧 Dockcheck 任务已终止；开始本次任务。"
fi

printf '%s %s\n' "$$" "$(date -Is)" > "$RUN_INFO_FILE"
trap 'rm -f "$RUN_INFO_FILE"' EXIT

export PATH="$BASE_DIR/bin:$PATH"
export ROOT_DIR
export HOME="${HOME:-/root}"

cleanup_old_logs() {
  local cutoff_date log_file log_name log_date

  if ! [[ "$LOG_RETENTION_DAYS" =~ ^[1-9][0-9]*$ ]]; then
    return 0
  fi

  # Logs are one file per calendar date. Compare their YYYYMMDD suffixes so
  # retention means exactly this date plus the preceding N-1 calendar dates,
  # rather than N rolling 24-hour periods.
  cutoff_date="$(python3 -c 'from datetime import date, timedelta; import sys; print((date.today() - timedelta(days=int(sys.argv[1]) - 1)).strftime("%Y%m%d"))' "$LOG_RETENTION_DAYS")" || return 1
  while IFS= read -r -d '' log_file; do
    log_name="${log_file##*/}"
    log_date="${log_name#update-}"
    log_date="${log_date%.log}"
    if [[ "$log_date" =~ ^[0-9]{8}$ && "$log_date" < "$cutoff_date" ]]; then
      rm -f -- "$log_file"
      echo "🧹 deleted old log: $log_file"
    fi
  done < <(find "$LOG_DIR" -maxdepth 1 -type f -name 'update-*.log' -print0)
}

run_with_heartbeat() {
  local start now elapsed pid rc sleep_pid deadline last_activity idle_seconds
  local last_notice_activity="" activity_file isolated="false"
  start="$(date +%s)"
  rc=0
  activity_file="$(mktemp "$BASE_DIR/.dockcheck-activity.XXXXXX")" || return 1
  printf '%s\n' "$start" > "$activity_file"
  export DOCKCHECK_ACTIVITY_FILE="$activity_file"

  # 交互式运行保留在当前终端进程组，Ctrl-C 可终止当前 Dockcheck。
  # systemd/timer 等非交互运行才隔离进程组，供超时处理整组清理。
  if [ -t 0 ]; then
    "$@" 9>&- &
  else
    setsid "$@" 9>&- &
    isolated="true"
  fi
  pid=$!

  terminate_heartbeat_child() {
    if [ "$isolated" = "true" ]; then
      kill -TERM -- "-$pid" 2>/dev/null || true
    else
      terminate_process_tree "$pid" TERM
    fi
  }

  trap 'terminate_heartbeat_child; wait "$pid" 2>/dev/null || true; rm -f "$activity_file"; exit 130' INT TERM

  while kill -0 "$pid" 2>/dev/null; do
    sleep "$HEARTBEAT_INTERVAL" 9>&- &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    if kill -0 "$pid" 2>/dev/null; then
      now="$(date +%s)"
      elapsed=$((now - start))
      if [ "$elapsed" -ge "$DOCKCHECK_TIMEOUT" ]; then
        echo "⏱️ Dockcheck 超时（${elapsed}s，限制 ${DOCKCHECK_TIMEOUT}s）；正在终止其进程组..."
        terminate_heartbeat_child
        deadline=$(( $(date +%s) + DOCKCHECK_TIMEOUT_GRACE ))
        while kill -0 "$pid" 2>/dev/null && [ "$(date +%s)" -lt "$deadline" ]; do
          sleep 1
        done
        if kill -0 "$pid" 2>/dev/null; then
          echo "⚠️ Dockcheck 在 ${DOCKCHECK_TIMEOUT_GRACE}s 宽限期后仍未退出，强制终止。"
          if [ "$isolated" = "true" ]; then
            kill -KILL -- "-$pid" 2>/dev/null || true
          else
            terminate_process_tree "$pid" KILL
          fi
        fi
        wait "$pid" 2>/dev/null || true
        trap - INT TERM
        rm -f "$activity_file"
        return 124
      fi
      last_activity="$(<"$activity_file")"
      if ! [[ "$last_activity" =~ ^[0-9]+$ ]]; then
        last_activity="$start"
      fi
      idle_seconds=$((now - last_activity))
      if [ "$idle_seconds" -ge "$HEARTBEAT_SILENCE_SECONDS" ] && [ "$last_notice_activity" != "$last_activity" ]; then
        echo "⏳ Dockcheck 已 ${idle_seconds}s 未输出进度，任务仍在运行..."
        last_notice_activity="$last_activity"
      fi
    fi
  done

  wait "$pid" || rc=$?
  trap - INT TERM
  rm -f "$activity_file"
  return "$rc"
}

stream_dockcheck_output() {
  local char

  # Dockcheck uses carriage-return-only progress updates. Convert them to
  # newline-delimited records so logs, systemd journal, and chat clients show
  # actual registry-check progress instead of buffering it until completion.
  "$@" 2>&1 | while IFS= read -r -n 1 char; do
    if [ -z "$char" ] || [ "$char" = $'\r' ]; then
      printf '\n'
      if [ -n "${DOCKCHECK_ACTIVITY_FILE:-}" ]; then
        printf '%s\n' "$(date +%s)" > "$DOCKCHECK_ACTIVITY_FILE"
      fi
    else
      printf '%s' "$char"
    fi
  done
}

recreate_compose_container() {
  local cname="$1" replace_conflict="${2:-false}"
  local project service workdir files env_files file existing_project existing_workdir existing_service
  local -a compose_files compose_env_files fargs=() env_args=()

  project="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true)"
  service="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null || true)"
  workdir="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null || true)"
  files="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' 2>/dev/null || true)"
  env_files="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.project.environment_file"}}' 2>/dev/null || true)"

  if [ -z "$project" ] || [ -z "$service" ] || [ -z "$workdir" ] || [ -z "$files" ]; then
    echo "❌ 无法重建 $cname：缺少 compose 标签。"
    return 1
  fi

  IFS=',' read -r -a compose_files <<< "$files"
  for file in "${compose_files[@]}"; do
    [ -n "$file" ] && fargs+=("-f" "$file")
  done

  if [ -n "$env_files" ] && [ "$env_files" != "<no value>" ]; then
    IFS=',' read -r -a compose_env_files <<< "$env_files"
    for file in "${compose_env_files[@]}"; do
      [ -n "$file" ] && env_args+=("--env-file" "$file")
    done
  fi

  echo "🔁 强制重建 $cname，应用已拉取的镜像并恢复 compose 配置..."
  if (cd "$workdir" && docker compose -p "$project" ${env_args[@]+"${env_args[@]}"} "${fargs[@]}" up -d --force-recreate "$service"); then
    return 0
  fi

  [ "$replace_conflict" = "true" ] || return 1
  existing_project="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true)"
  existing_workdir="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null || true)"
  existing_service="$(docker inspect "$cname" --format '{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null || true)"
  if [ "$existing_project" != "$project" ] || [ "$existing_workdir" != "$workdir" ] || [ "$existing_service" != "$service" ]; then
    echo "❌ 同名容器 $cname 不属于预期 Compose 服务，拒绝删除。"
    return 1
  fi

  echo "⚠️ $cname 同名冲突；删除旧容器后重新创建。"
  docker rm -f "$cname" || return 1
  (cd "$workdir" && docker compose -p "$project" ${env_args[@]+"${env_args[@]}"} "${fargs[@]}" up -d --force-recreate "$service")
}

retry_dockcheck_failed_recreates() {
  local output_file="$1" cname rc=0 esc=$'\033'
  local -a failed=()

  while IFS= read -r cname; do
    [ -n "$cname" ] && failed+=("$cname")
  done < <(awk -v esc="$esc" '
    {
      gsub(esc "\\[[0-9;?]*[ -/]*[@-~]", "")
      gsub(/\r/, "")
    }
    /Failed to recreate [^,]+, skipping\./ {
      for (i = 1; i <= NF; i++) {
        if ($i == "recreate") {
          name = $(i + 1)
          sub(/,.*/, "", name)
          if (name != "") print name
        }
      }
    }
  ' "$output_file" | sort -u)
  [ ${#failed[@]} -gt 0 ] || return 0

  echo "⚠️ Dockcheck 未能重建：${failed[*]}；正在使用 Compose 强制重建。"
  for cname in "${failed[@]}"; do
    if ! recreate_compose_container "$cname" true; then
      echo "❌ $cname 强制重建失败。"
      rc=1
    fi
  done
  return "$rc"
}

offer_fix_mac_mismatches() {
  local mac_output="$1"
  local ans cname
  local -a containers=()

  while IFS= read -r cname; do
    [ -n "$cname" ] && containers+=("$cname")
  done < <(printf '%s\n' "$mac_output" | awk '/^  [^ ]+ [^ ]+: expected=/{print $1}' | sort -u)
  [ ${#containers[@]} -gt 0 ] || return 0

  if [ ! -t 0 ]; then
    echo "ℹ️ 检测到 MAC 不一致；当前不是交互终端，跳过自动重建。"
    return 2
  fi

  echo "检测到以下容器 MAC 与 compose 不一致：${containers[*]}"
  read -r -p "是否立即重建这些容器以恢复固定 MAC？[y/N]: " ans
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    echo "ℹ️ 已跳过 MAC 修复。"
    return 2
  fi

  for cname in "${containers[@]}"; do
    recreate_compose_container "$cname" || return 1
  done
}

mode="update"
ignore_delay="false"
fix_mac_interactive="false"
docker_run="false"
include_names=()
for arg in "$@"; do
  case "$arg" in
    --check-only|-n) mode="check" ;;
    --ignore-delay) ignore_delay="true" ;;
    --fix-mac-interactive) fix_mac_interactive="true" ;;
    --docker-run) docker_run="true" ;;
    --help|-h)
      echo "Usage: $0 [--check-only|--ignore-delay|--fix-mac-interactive|--docker-run] [container[,container...]]"
      exit 0
      ;;
    --*)
      echo "❌ 未知参数：$arg"
      exit 2
      ;;
    *) include_names+=("$arg") ;;
  esac
done

{
  echo "=== $(date -Is) yehbp docker auto update start mode=$mode ==="
  echo "ROOT_DIR=$ROOT_DIR"
  echo "BASE_DIR=$BASE_DIR"
  cleanup_old_logs

  cd "$BASE_DIR"
  if [ ! -x ./dockcheck.sh ]; then
    echo "❌ 未找到可执行的 Dockcheck 脚本：$BASE_DIR/dockcheck.sh"
    echo "👉 请重新执行 66 安装 Dockcheck。"
    exit 1
  fi
  if ! printf '%s\n' test | xargs -P 1 -I{} true >/dev/null 2>&1; then
    echo "❌ 当前 xargs 不支持 Dockcheck 所需的 -P 和 -I 选项。"
    echo "👉 OpenWrt 请先执行 66 → 2 安装 Dockcheck，以安装 findutils。"
    exit 1
  fi

  args=()
  # Split configured args intentionally; config is root-owned local file.
  extra=( $DOCKCHECK_EXTRA_ARGS )
  for arg in "${extra[@]}"; do
    if [ "$arg" = "-m" ]; then
      echo "ℹ️ 已忽略 Dockcheck 的 -m 选项，以显示实时检查进度。"
      continue
    fi
    args+=("$arg")
  done
  if [ "$DELAY_DAYS" != "0" ] && [ "$ignore_delay" != "true" ]; then
    args+=("-d" "$DELAY_DAYS")
  fi
  if [ "$docker_run" = "true" ]; then
    args+=("-r")
  fi
  if [ "$AUTO_PRUNE" = "true" ] && [ "$mode" = "update" ]; then
    args+=("-p")
  fi
  if [ "$mode" = "check" ]; then
    args+=("-n")
  else
    args+=("-a")
  fi
  if [ ${#include_names[@]} -gt 0 ]; then
    args+=("${include_names[@]}")
  fi

  echo "+ ./dockcheck.sh ${args[*]}"
  dockcheck_capture="$(mktemp "$BASE_DIR/.dockcheck-output.XXXXXX")" || exit 1
  trap 'rm -f "$RUN_INFO_FILE" "$dockcheck_capture"' EXIT
  set +e
  export -f stream_dockcheck_output
  run_with_heartbeat bash -o pipefail -c 'stream_dockcheck_output "$@"' _ ./dockcheck.sh "${args[@]}" | tee "$dockcheck_capture"
  dockcheck_rc=${PIPESTATUS[0]}
  set -e
  if [ "$dockcheck_rc" -ne 0 ]; then
    exit "$dockcheck_rc"
  fi
  if ! retry_dockcheck_failed_recreates "$dockcheck_capture"; then
    exit 1
  fi
  rm -f "$dockcheck_capture"

  if [ "$CHECK_MAC" = "true" ]; then
    echo "+ ./check-compose-macs.py"
    set +e
    mac_output="$(./check-compose-macs.py 2>&1)"
    mac_rc=$?
    set -e
    printf '%s\n' "$mac_output"
    if [ "$mac_rc" -eq 2 ] && [ "$fix_mac_interactive" = "true" ]; then
      set +e
      offer_fix_mac_mismatches "$mac_output"
      fix_rc=$?
      set -e
      if [ "$fix_rc" -eq 0 ]; then
        echo "+ ./check-compose-macs.py"
        ./check-compose-macs.py
      else
        exit "$mac_rc"
      fi
    elif [ "$mac_rc" -ne 0 ]; then
      echo "❌ MAC 检查未通过（退出码 ${mac_rc}）；本次任务失败。"
      exit "$mac_rc"
    fi
  fi

  echo "=== $(date -Is) yehbp docker auto update done ==="
} 2>&1 | tee -a "$LOG_FILE"
