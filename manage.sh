#!/usr/bin/env bash
set -euo pipefail
# manage.sh (physical) for jiangshan-map — static atlas site, 双形态：
# 生产（mini ~/Services/jiangshan-map）= 系统 LaunchDaemon
# com.koven.jiangshan-map（KeepAlive，开机自启）；Test = 本目录 nohup + pidfile，
# 绝不托管给系统。
# Local serve: python3 server.py (repo root over HTTP, /health on port 8930).
# Deploy = zero-transfer, run entirely in this directory:
#   validate (node) → push origin (koven2049/jiangshan-map — the ONLY remote
#   this checkout touches; the upstream repo is never fetched or pushed).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── deploy-check.sh: conditional source, no-op fallback when no parent repo ──
_deploy_check="$(dirname "${BASH_SOURCE[0]}")/../coding/deploy-common/deploy-check.sh"
if [[ -f "$_deploy_check" ]]; then
    source "$_deploy_check"
else
    _check_deploy_target() { :; }
fi

# ── log helpers (§9.4 — keep these names) ───────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo -e "${BLUE}[STEP]${NC}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }

# ── config ──────────────────────────────────────────────────────────────────
SERVICE="jiangshan-map"
PORT=8930
PY=python3
PIDFILE="$SCRIPT_DIR/run/server.pid"
LOGFILE="$SCRIPT_DIR/run/server.log"
# 托管形态（铁律：见 .workflow/environment.md「Mac 开机自启」）：生产（mini）
# = 系统 LaunchDaemon（deploy/ 下的 plist 模板与线上一致，UserName=admin，
# 开机自启不依赖 GUI 登录；重启免 sudo=kill 后 KeepAlive 拉起，真正停用才需
# sudo bootout）；Test（开发机）= 本目录 nohup + pidfile，**绝不托管给系统**
# ——install-daemon 有 Test 防呆（无部署章即拒绝）。
LAUNCHD_LABEL="${LAUNCHD_LABEL:-com.koven.jiangshan-map}"

# ── START COMMAND ───────────────────────────────────────────────────────────
START_CMD=("$PY" "$SCRIPT_DIR/server.py")
# ────────────────────────────────────────────────────────────────────────────

# 实例身份判定特征：PROC_IDENT = 命令行里最特异的本目录路径片段（绝对路径的
# server.py，每个检出各有一份 → 天然目录级）；SERVICE_MARKER = 服务标记
# （线上 plist 用相对路径 server.py 启动，命令行无绝对路径时退化为
# 标记 + cwd 判定）。
PROC_IDENT="$SCRIPT_DIR/server.py"
SERVICE_MARKER="server.py"

is_running() {
  [[ -f "$PIDFILE" ]] || return 1
  local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  [[ -n "${pid:-}" ]] && kill -0 "$pid" 2>/dev/null
}

# ── 进程侦查助手 ────────────────────────────────────────────────────────────
# 监听 $PORT 的 PID（无监听/无 lsof → 空）。launchd 直接拉起的实例没有 pidfile，
# 只能靠端口判断是否已在运行。lsof 无匹配时退出码为 1，须归零以免 set -e 误杀。
port_listener_pid() {
  command -v lsof &>/dev/null || return 0
  lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null | head -n 1 || true
}

# 监听 $PORT 的全部 PID（可能有多个；无监听/无 lsof → 空）。
port_listener_pids() {
  command -v lsof &>/dev/null || return 0
  lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null || true
}

# 一个 PID 是否属于本目录实例：命令行含本目录特征路径；launchd 相对路径启动
# （命令行无绝对路径）时退化为 命令行含服务标记 且 进程 cwd 是本目录。
# 身份不确认绝不杀。
pid_is_ours() {
  local pid="$1" cmdline cwd
  cmdline="$(ps -p "$pid" -o command= 2>/dev/null || true)"
  [[ "${cmdline:-}" == *"$PROC_IDENT"* ]] && return 0
  [[ "${cmdline:-}" != *"$SERVICE_MARKER"* ]] && return 1
  cwd="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"
  [[ "${cwd:-}" == "$SCRIPT_DIR" ]]
}

# 只保留确认是本目录实例的监听 PID：端口可能被无关进程或另一检出的同服务
# 占用——身份不确认绝不杀（launchd 与 nohup 实例都必须过身份判定）。
confirmed_server_pids() {
  local pid
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    pid_is_ours "$pid" && printf '%s\n' "$pid"
  done < <(port_listener_pids)
  return 0
}

alive() { kill -0 "$1" 2>/dev/null; }

# 停一个 PID：先 TERM，等 ${JM_STOP_TERM_WAIT:-3}s 不退再 KILL，再等
# ${JM_STOP_KILL_WAIT:-2}s。仍活着（杀不动/权限不够）返回 1。
stop_pid() {
  local pid="$1" waits="${JM_STOP_TERM_WAIT:-3}" i
  kill -TERM "$pid" 2>/dev/null || true
  for ((i = 0; i < waits * 10; i++)); do alive "$pid" || return 0; sleep 0.1; done
  log_warn "pid $pid ignored SIGTERM — sending SIGKILL …"
  kill -KILL "$pid" 2>/dev/null || true
  waits="${JM_STOP_KILL_WAIT:-2}"
  for ((i = 0; i < waits * 10; i++)); do alive "$pid" || return 0; sleep 0.1; done
  alive "$pid" && return 1
  return 0
}

# 轮询 GET /health 直到 200，超时 ${JM_HEALTH_WAIT:-15}s 返回 1。
# 无 curl 的机器退化为「确认过的本服务监听存在」。
wait_health() {
  local timeout="${JM_HEALTH_WAIT:-15}" i
  if command -v curl &>/dev/null; then
    for ((i = 0; i < timeout * 2; i++)); do
      curl -sf --max-time 2 "http://127.0.0.1:$PORT/health" &>/dev/null && return 0
      sleep 0.5
    done
  else
    for ((i = 0; i < timeout * 2; i++)); do
      if [[ -n "$(confirmed_server_pids | head -n 1)" ]]; then return 0; fi
      sleep 0.5
    done
  fi
  return 1
}

# launchd 是否在本机加载了本服务（含 gui 域）；查不了（无 launchctl）返回 2。
launchd_managed() {
  command -v launchctl &>/dev/null || return 2
  launchctl print "system/$LAUNCHD_LABEL" &>/dev/null && return 0
  launchctl print "gui/$(id -u)/$LAUNCHD_LABEL" &>/dev/null && return 0
  return 1
}

# ── 实例身份 = 部署盖章（2026-11-13 规约）──────────────────────────────────
# deploy-local 成功后在目标副本写 config/env=production（唯一写入点；deploy
# 走 git push 不落盘，不盖章）。两台机器的开发检出永远无章 → 都是 Test。
# manage.sh 只读章判身份；方向单向：源副本带章即拒绝部署（prod 不能当部署源，
# 见 cmd_deploy / cmd_deploy_local 的入口守卫）。禁止 hostname/IP/deploy.cfg
# 推断身份。
prod_stamp_file() { printf '%s/config/env' "$SCRIPT_DIR"; }
is_prod_instance() { [[ "$(cat "$(prod_stamp_file)" 2>/dev/null || true)" == production ]]; }
refuse_if_prod_source() {
  is_prod_instance || return 1
  log_error "本目录是生产副本（config/env=production，由 deploy-local 盖章）——不能作为部署源。"
  log_error "部署请在开发检出执行（本机或 mini 的 ~/Documents/... 检出，均无章=Test）。"
  return 0
}
system_managed() {
  command -v launchctl &>/dev/null || return 1
  launchctl print "system/$LAUNCHD_LABEL" &>/dev/null
}
# 目录级托管判定（2026-11-13 修订）：同机 Test 检出（~/Documents/...）与生产
# 副本（~/Services/...）共用同一个 label——只看 label 会把 Test 的 start/stop
# 误判成「生产托管中」。托管判定必须目录级：label 在 system 域 **且** 监听
# 进程属于本目录实例。
daemon_managed_here() {
  system_managed || return 1
  [[ -n "$(confirmed_server_pids | head -n 1)" ]]
}
# 端口被「别的目录」的本服务实例占用（典型：同机生产副本占着端口）。
port_held_elsewhere() {
  local listener; listener="$(port_listener_pid)"
  [[ -n "$listener" ]] || return 1
  [[ -z "$(confirmed_server_pids | head -n 1)" ]]
}
# 免密服务控制：root 所有的 svc-ctl 包装（白名单 label，只开放
# bootout/bootstrap/kickstart 三个动作）。缺失时（未安装）相关操作降级为
# 指引，不硬错。
SVC_CTL=/usr/local/bin/svc-ctl
svc_ctl() { sudo -n "$SVC_CTL" "$@"; }
# v2 helper（disable/enable/status 透传）缺失时 is_disabled 恒 false——四态退化旧三态。
plist_present() { [[ -f "/Library/LaunchDaemons/$LAUNCHD_LABEL.plist" ]]; }
is_disabled() {
  # darwin 27：launchctl disable/enable 整套废弃（兼容桩 no-op，exit 0 不落库），
  # print-disabled 也不再反映。持久停用 = svc_ctl disable（unload -w 写 disabled DB）；
  # helper 的 isdisabled 读 disabled DB 判定（加载中 false，未加载且在 DB true）。
  [[ "$(svc_ctl isdisabled "$LAUNCHD_LABEL" 2>/dev/null || echo false)" == "true" ]]
}

# 系统域托管守卫（仅当本目录实例被 Daemon 托管时触发）：软停无意义——kill 后
# KeepAlive 立即拉起，面板会显示「成功」但服务根本没停。真停 = svc_ctl disable
#（v2.6 = unload -w，真停 + 写 disabled DB 持久禁用一步完成）；
# helper 未装时降级为准确指引（一次性安装命令见提示）。
# 返回码：0=已真停完成；1=非本目录托管（调用方走各自路径）；2=托管但 helper
# 未装、无法免密真停（调用方必须拒绝软停，exit 1）。
guard_prod_daemon_stop() {
  daemon_managed_here || return 1
  if svc_ctl disable "system/$LAUNCHD_LABEL" 2>/dev/null; then
    sleep 1
    [[ -n "$(confirmed_server_pids | head -n 1)" ]] && stop_pid "$(confirmed_server_pids | head -n 1)" || true
    log_ok "已停用（unload -w，跨重启持久）。重新上线：./manage.sh start（load -w）。"
    return 0
  fi
  log_warn "本目录实例由系统 LaunchDaemon 托管（KeepAlive），软停会被立即拉起。"
  log_warn "免密真停需一次性安装 svc-ctl helper（root）："
  log_warn "  sudo bash ~/Services/install-svc-ctl.sh"
  log_warn "装好后本命令即可真停；或手动 ! sudo launchctl unload -w system/$LAUNCHD_LABEL"
  return 2
}

# ── 云端镜像（Linux）：aliyun-sz1 用户单元 jiangshan-map.service 托管 ──────────
# 该镜像由 deploy-mirror 同步并盖章；单元直接以本目录为 WorkingDirectory 跑
# python3 -m http.server（不经 server.py），/health 由远端自有的 health 静态文件提供。
SYSTEMD_UNIT=jiangshan-map.service
on_linux() { [[ "$(uname -s)" == Linux ]]; }
usvc() { systemctl --user "$@"; }
# 目录级托管判定（Linux）：有章 且 用户单元的 WorkingDirectory 就是本目录。
unit_managed_here() {
  on_linux && is_prod_instance && command -v systemctl &>/dev/null &&
    [[ "$(usvc show "$SYSTEMD_UNIT" -p WorkingDirectory --value 2>/dev/null)" == "$SCRIPT_DIR" ]]
}
# 人工停服（Linux）= stop 的 disable --now：单元未运行且未启用。
unit_disabled() {
  unit_managed_here && ! usvc is-active --quiet "$SYSTEMD_UNIT" &&
    [[ "$(usvc is-enabled "$SYSTEMD_UNIT" 2>/dev/null || true)" == disabled ]]
}
unit_main_pid() {
  local p; p="$(usvc show "$SYSTEMD_UNIT" -p MainPID --value 2>/dev/null || true)"
  [[ -n "$p" && "$p" != 0 ]] && printf '%s' "$p"
  return 0
}

# ── exit recovery（spec §异常自动恢复）：只作用于业务进程 ─────────────────────
# mini = 系统 LaunchDaemon（launchd 后端，经 svc-ctl v3 读写 KeepAlive）；
# aliyun-sz1 镜像 = 用户单元（systemd 后端，drop-in 在线切换）。按平台运行时选。
if on_linux; then
  RECOVERY_BACKEND=systemd
  RECOVERY_SCOPE=user
  RECOVERY_UNITS=("$SYSTEMD_UNIT")
  PORT=18923
else
  RECOVERY_BACKEND=launchd
  RECOVERY_LABELS=("$LAUNCHD_LABEL")
fi
# >>> manage-sh recovery core v1 >>>
# Source: manage-sh skill assets/recovery/core.sh (bash 3.2+). Paste verbatim into
# manage.sh together with exactly one backend block (systemd / launchd /
# podman / none); refresh by re-pasting, do not edit in place.
#
# Run intent (start / stop) and exit recovery (recovery enable / disable)
# are independent. manage.sh sets RECOVERY_BACKEND=systemd|launchd|podman|none
# (choose at runtime when one repo deploys to several managers; paste each
# backend block it needs). Backend <b> defines:
#   rc_<b>_read           fill R_* from the real manager (never guess)
#   rc_<b>_write on|off   persist the policy, apply it when the manager can
# and sets R_MANAGER, R_SUPPORTED, R_ONLINE, R_TARGET, R_COMPONENTS
# ("name|configured|effective|policy"), R_ERROR, R_NOTE.
# Optional hook: recovery_managed returns non-zero when this checkout is not
# the hosted instance (Test checkout, nohup); recovery is then unsupported.
R_MANAGER=""; R_TARGET=""; R_SUPPORTED=false; R_ONLINE=false
R_ERROR=""; R_NOTE=""; R_COMPONENTS=()

rc_reset() {
  R_MANAGER=""; R_TARGET=""; R_SUPPORTED=false; R_ONLINE=false
  R_ERROR=""; R_NOTE=""; R_COMPONENTS=()
}
rc_read() {
  rc_reset
  if declare -F recovery_managed >/dev/null && ! recovery_managed; then
    R_MANAGER=none
    R_NOTE="this checkout is not hosted by a service manager"
    return 0
  fi
  if ! declare -F "rc_${RECOVERY_BACKEND:-}_read" >/dev/null; then
    R_ERROR="recovery backend '${RECOVERY_BACKEND:-}' is not pasted"; return 0
  fi
  "rc_${RECOVERY_BACKEND}_read"
}
rc_json_str() {
  local s="${1-}"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/\\n}"
  s="${s//$'\t'/\\t}"; s="${s//$'\r'/}"
  printf '"%s"' "$s"
}
rc_json_opt() { if [[ -n "${1-}" ]]; then rc_json_str "$1"; else printf 'null'; fi; }

# Aggregate the components: configured / effective are on, off, mixed or "".
# Components whose configured policies disagree (a half-on mix made by hand)
# report state=error with rc_error_text; recovery enable|disable still writes
# and heals them because R_ERROR stays empty.
rc_aggregate() {
  local entry name conf eff pol c="" e="" first=true
  for entry in ${R_COMPONENTS[@]+"${R_COMPONENTS[@]}"}; do
    IFS='|' read -r name conf eff pol <<<"$entry"
    if [[ "$first" == true ]]; then c="$conf"; e="$eff"; first=false; continue; fi
    [[ "$conf" == "$c" ]] || c=mixed
    [[ "$eff" == "$e" ]] || e=mixed
  done
  RC_CONFIGURED="$c"; RC_EFFECTIVE="$e"
}

# state: on | off | pending | unsupported | error
rc_state() {
  rc_aggregate
  if [[ -n "$R_ERROR" ]]; then echo error
  elif [[ "$R_SUPPORTED" != true ]]; then echo unsupported
  elif [[ -z "$RC_CONFIGURED" || "$RC_CONFIGURED" == mixed ]]; then echo error
  elif [[ -n "$RC_EFFECTIVE" && "$RC_EFFECTIVE" != "$RC_CONFIGURED" ]]; then echo pending
  else echo "$RC_CONFIGURED"
  fi
}

# Reason shown with state=error.
rc_error_text() {
  rc_aggregate
  if [[ -n "$R_ERROR" ]]; then printf '%s' "$R_ERROR"
  elif [[ "$RC_CONFIGURED" == mixed ]]; then
    printf 'components disagree; run recovery enable or disable'
  elif [[ -z "$RC_CONFIGURED" && "$R_SUPPORTED" == true ]]; then
    printf 'policy unreadable'
  fi
}

rc_recovery_json() {
  local state entry name conf eff pol sep=""
  state="$(rc_state)"
  rc_aggregate
  printf '{"state":%s,"configured":%s,"effective":%s,' \
    "$(rc_json_str "$state")" "$(rc_json_opt "$RC_CONFIGURED")" "$(rc_json_opt "$RC_EFFECTIVE")"
  printf '"manager":%s,"target":%s,"supported":%s,"online":%s,' \
    "$(rc_json_opt "$R_MANAGER")" "$(rc_json_opt "$R_TARGET")" "$R_SUPPORTED" "$R_ONLINE"
  printf '"apply":%s,"components":[' "$(rc_json_str "$([[ "$R_ONLINE" == true ]] && echo immediate || echo restart)")"
  for entry in ${R_COMPONENTS[@]+"${R_COMPONENTS[@]}"}; do
    IFS='|' read -r name conf eff pol <<<"$entry"
    printf '%s{"name":%s,"configured":%s,"effective":%s,"policy":%s}' "$sep" \
      "$(rc_json_str "$name")" "$(rc_json_opt "$conf")" "$(rc_json_opt "$eff")" "$(rc_json_opt "$pol")"
    sep=","
  done
  printf '],"note":%s,"error":%s}' "$(rc_json_opt "$R_NOTE")" "$(rc_json_opt "$([[ "$state" == error ]] && rc_error_text)")"
}

# One human line for status: "Recovery: on" / "Recovery: pending (off after restart)".
rc_recovery_line() {
  local state; state="$(rc_state)"; rc_aggregate
  case "$state" in
    pending) printf 'Recovery: pending (%s after restart)\n' "$RC_CONFIGURED" ;;
    error) printf 'Recovery: error (%s)\n' "$(rc_error_text)" ;;
    unsupported) printf 'Recovery: unsupported (%s)\n' "${R_NOTE:-no exit-recovery manager}" ;;
    *) printf 'Recovery: %s (%s)\n' "$state" "$R_MANAGER" ;;
  esac
}

# Full machine status for the ledger. Args: lifecycle health url exit_code.
# lifecycle text values map to tokens: running, stopped (manual stop),
# down, not-installed.
rc_status_json() {
  local lifecycle="$1" health="$2" url="$3" code="$4" token
  case "$lifecycle" in
    running*) token=running ;;
    "stopped (intentional)"|stopped) token=stopped ;;
    down*) token=down ;;
    *) token=not-installed ;;
  esac
  rc_read
  printf '{"schema":"manage-sh.status/1","service":%s,"root":%s,"host":%s,' \
    "$(rc_json_str "$SERVICE")" "$(rc_json_str "${ROOT:-${SCRIPT_DIR:-$PWD}}")" "$(rc_json_str "$(hostname -s 2>/dev/null || hostname)")"
  printf '"lifecycle":%s,"health":%s,"url":%s,"exit":%s,"recovery":' \
    "$(rc_json_str "$token")" "$(rc_json_opt "$health")" "$(rc_json_opt "$url")" "$code"
  rc_recovery_json
  printf '}\n'
}

recovery_usage() {
  cat <<'EOF'
Usage: ./manage.sh recovery [status|enable|disable] [--json]

Show or change exit recovery for the registered business components of this
instance. Run state is untouched: a running service keeps running and a
manually stopped one stays stopped until the next explicit start.

  status    Show the policy read back from the manager (default).
  enable    Restart the components after an abnormal exit.
  disable   Leave the components down after an abnormal exit.
  --json    Print the manage-sh.recovery/1 document.

Exit codes: 0 done (state on, off or pending), 1 failure, 2 usage,
3 unsupported by this instance.
EOF
}

cmd_recovery() {
  local action=status json=false arg want=""
  for arg in "$@"; do
    case "$arg" in
      --json) json=true ;;
      -h|--help) recovery_usage; return 0 ;;
      status|enable|disable) action="$arg" ;;
      *) recovery_usage >&2; return 2 ;;
    esac
  done
  rc_read
  if [[ "$action" != status ]]; then
    want=on; [[ "$action" == disable ]] && want=off
    if [[ -z "$R_ERROR" && "$R_SUPPORTED" == true ]]; then
      local werr=""
      "rc_${RECOVERY_BACKEND}_write" "$want" || werr="${R_ERROR:-failed to write the recovery policy}"
      rc_read
      [[ -z "$werr" || -n "$R_ERROR" ]] || R_ERROR="$werr"
    fi
  fi
  local state; state="$(rc_state)"
  if [[ "$json" == true ]]; then
    printf '{"schema":"manage-sh.recovery/1","service":%s,"action":%s,"recovery":' \
      "$(rc_json_str "$SERVICE")" "$(rc_json_str "$action")"
    rc_recovery_json; printf '}\n'
  else
    rc_recovery_line
    local entry name conf eff pol
    for entry in ${R_COMPONENTS[@]+"${R_COMPONENTS[@]}"}; do
      IFS='|' read -r name conf eff pol <<<"$entry"
      printf '  %s: configured=%s effective=%s %s\n' "$name" "${conf:-?}" "${eff:-n/a}" "$pol"
    done
    [[ -z "$R_NOTE" ]] || printf '  note: %s\n' "$R_NOTE"
  fi
  case "$state" in
    error) return 1 ;;
    unsupported) return 3 ;;
  esac
  rc_aggregate
  [[ -z "$want" || "$RC_CONFIGURED" == "$want" ]] || return 1
  return 0
}
# <<< manage-sh recovery core v1 <<<
# >>> manage-sh recovery launchd v1 >>>
# Source: manage-sh skill assets/recovery/launchd.sh. Requires the core block
# and svc-ctl v3 (recovery-status / recovery-on / recovery-off).
# manage.sh sets before this block (with RECOVERY_BACKEND=launchd):
#   RECOVERY_LABELS=(com.koven.x)   business daemons only (no tunnels, timers)
#   SVC_CTL=/usr/local/bin/svc-ctl
# Policy = KeepAlive in /Library/LaunchDaemons/<label>.plist. A loaded job
# keeps the policy it was loaded with, so a change made while it runs is
# pending until the next restart (reload) or start; status reports it.
rc_svc_ctl() { sudo -n "$SVC_CTL" "$@"; }

rc_launchd_read() {
  R_MANAGER=launchd; R_ONLINE=false; R_TARGET="${RECOVERY_LABELS[*]}"
  local label out conf eff loaded lit
  for label in "${RECOVERY_LABELS[@]}"; do
    if [[ ! -f "/Library/LaunchDaemons/$label.plist" ]]; then
      R_NOTE="$label is not installed as a system LaunchDaemon"; return 0
    fi
    if ! out="$(rc_svc_ctl recovery-status "$label" 2>&1)"; then
      R_ERROR="svc-ctl v3 unavailable: ${out//$'\n'/ }"; return 0
    fi
    conf="$(sed -n 's/^configured=//p' <<<"$out")"
    lit="$(sed -n 's/^literal=//p' <<<"$out")"
    loaded="$(sed -n 's/^loaded=//p' <<<"$out")"
    eff="$(sed -n 's/^effective=//p' <<<"$out")"
    [[ -n "$conf" ]] || { R_ERROR="svc-ctl returned no policy for $label"; return 0; }
    [[ "$loaded" == true ]] || eff=""
    R_COMPONENTS+=("$label|$conf|$eff|KeepAlive=$lit")
  done
  R_SUPPORTED=true
}

rc_launchd_write() {
  local label verb=recovery-on
  [[ "$1" == off ]] && verb=recovery-off
  for label in "${RECOVERY_LABELS[@]}"; do
    rc_svc_ctl "$verb" "$label" >/dev/null 2>&1 || { R_ERROR="svc-ctl $verb $label failed"; return 1; }
  done
}

# Job state as launchd sees it. A loaded job whose process exited is not
# running: with KeepAlive off launchd leaves it loaded and idle.
rc_launchd_loaded() { /bin/launchctl print "system/$1" &>/dev/null; }
rc_launchd_pid() {
  /bin/launchctl print "system/$1" 2>/dev/null | awk '/^\tpid = /{print $3; exit}'
}
# 0 when every label is loaded with a live process (manage.sh status uses it
# for lifecycle=running; loaded without a process is lifecycle=down).
rc_launchd_running() {
  local label
  for label in "${RECOVERY_LABELS[@]}"; do
    [[ -n "$(rc_launchd_pid "$label")" ]] || return 1
  done
}

# Start helper for manage.sh start on the hosted instance (idempotent):
# load a job that manual stop unloaded, kickstart a loaded job whose process
# exited, leave a running job alone.
rc_launchd_start() {
  local label
  for label in "${RECOVERY_LABELS[@]}"; do
    if ! rc_launchd_loaded "$label"; then
      rc_svc_ctl enable "$label" >/dev/null 2>&1 || return 1
    elif [[ -z "$(rc_launchd_pid "$label")" ]]; then
      rc_svc_ctl kickstart "$label" >/dev/null 2>&1 || return 1
    fi
  done
}

# Restart helper for manage.sh restart: load an unloaded job, reload when
# the policy is pending, otherwise kickstart -k. Works with exit recovery
# on or off and when the process has already exited.
rc_launchd_restart() {
  local label state
  rc_read; state="$(rc_state)"
  for label in "${RECOVERY_LABELS[@]}"; do
    if ! rc_launchd_loaded "$label"; then
      rc_svc_ctl enable "$label" >/dev/null 2>&1 || return 1
    elif [[ "$state" == pending ]]; then
      rc_svc_ctl disable "$label" >/dev/null 2>&1 || return 1
      rc_svc_ctl enable "$label" >/dev/null 2>&1 || return 1
    else
      rc_svc_ctl kickstart "$label" >/dev/null 2>&1 || return 1
    fi
  done
}
# <<< manage-sh recovery launchd v1 <<<
# >>> manage-sh recovery systemd v1 >>>
# Source: manage-sh skill assets/recovery/systemd.sh. Requires the core block.
# manage.sh sets before this block (with RECOVERY_BACKEND=systemd):
#   RECOVERY_SCOPE=user|system    systemd domain that owns the business units
#   RECOVERY_UNITS=(x.service)    business components only (no timers, tunnels)
# Policy lives in a drop-in next to each unit, outside the deploy directory,
# so redeploys and unit reinstalls keep it. Without a drop-in the unit's own
# Restart= stays in force (existing policy preserved on upgrade).
RC_DROPIN_NAME=50-manage-recovery.conf
rc_systemctl() {
  if [[ "$RECOVERY_SCOPE" == user ]]; then systemctl --user "$@"; else systemctl "$@"; fi
}
rc_dropin_file() {
  if [[ "$RECOVERY_SCOPE" == user ]]; then
    printf '%s/systemd/user/%s.d/%s' "${XDG_CONFIG_HOME:-$HOME/.config}" "$1" "$RC_DROPIN_NAME"
  else
    printf '/etc/systemd/system/%s.d/%s' "$1" "$RC_DROPIN_NAME"
  fi
}
# Restart= values that bring the unit back after an abnormal exit.
rc_restart_on() { case "${1:-no}" in no|on-success) echo off ;; *) echo on ;; esac; }

rc_systemd_read() {
  R_MANAGER="systemd-$RECOVERY_SCOPE"; R_ONLINE=true
  R_TARGET="${RECOVERY_UNITS[*]}"
  command -v systemctl >/dev/null 2>&1 || { R_ERROR="systemctl not found"; return 0; }
  R_SUPPORTED=true
  local unit out load restart reload eff conf file dropin
  for unit in "${RECOVERY_UNITS[@]}"; do
    if ! out="$(rc_systemctl show "$unit" -p LoadState -p Restart -p NeedDaemonReload 2>&1)"; then
      R_ERROR="cannot read $unit: ${out//$'\n'/ }"; return 0
    fi
    load="$(sed -n 's/^LoadState=//p' <<<"$out")"
    restart="$(sed -n 's/^Restart=//p' <<<"$out")"
    reload="$(sed -n 's/^NeedDaemonReload=//p' <<<"$out")"
    [[ "$load" == loaded ]] || { R_ERROR="$unit is ${load:-unknown}"; return 0; }
    eff="$(rc_restart_on "$restart")"; conf="$eff"
    file="$(rc_dropin_file "$unit")"
    if [[ "$reload" == yes ]]; then
      if [[ -f "$file" ]]; then
        dropin="$(sed -n 's/^Restart=//p' "$file" | tail -n 1)"
        conf="$(rc_restart_on "$dropin")"
      fi
      R_NOTE="unit files changed since the last daemon-reload"
    fi
    R_COMPONENTS+=("$unit|$conf|$eff|Restart=$restart")
  done
}

rc_systemd_write() {
  local want="$1" unit file restart
  for unit in "${RECOVERY_UNITS[@]}"; do
    file="$(rc_dropin_file "$unit")"
    if [[ "$want" == off ]]; then
      mkdir -p "$(dirname "$file")"
      printf '[Service]\nRestart=no\n' > "$file"
    else
      rm -f "$file"
      rmdir "$(dirname "$file")" 2>/dev/null || true
    fi
  done
  rc_systemctl daemon-reload || { R_ERROR="daemon-reload failed"; return 1; }
  [[ "$want" == on ]] || return 0
  # The unit's own Restart= is off: add an on-failure drop-in.
  local again=false
  for unit in "${RECOVERY_UNITS[@]}"; do
    restart="$(rc_systemctl show "$unit" -p Restart --value 2>/dev/null || true)"
    if [[ "$(rc_restart_on "$restart")" == off ]]; then
      file="$(rc_dropin_file "$unit")"
      mkdir -p "$(dirname "$file")"
      printf '[Service]\nRestart=on-failure\n' > "$file"
      again=true
    fi
  done
  if [[ "$again" == true ]]; then
    rc_systemctl daemon-reload || { R_ERROR="daemon-reload failed"; return 1; }
  fi
  return 0
}
# <<< manage-sh recovery systemd v1 <<<
# 托管实例才有恢复策略：mini 有章 + plist 在（人工停服期间也能读写）；
# Linux 有章 + 单元跑本目录。Test 检出 → unsupported。
recovery_managed() {
  if on_linux; then unit_managed_here; else is_prod_instance && plist_present; fi
}

# ── pretty box for status ───────────────────────────────────────────────────
box_line() { printf '│ %-9s : %s\n' "$1" "$2"; }

cmd_init() {
  log_step "Initializing $SERVICE …"
  command -v "$PY" &>/dev/null || { log_error "python3 not found."; exit 1; }
  mkdir -p "$SCRIPT_DIR/run" "$SCRIPT_DIR/config"
  if [[ ! -f "$SCRIPT_DIR/config/deploy.cfg.example" ]]; then
    cat > "$SCRIPT_DIR/config/deploy.cfg.example" <<'EOF'
env = production
ssh_target = admin@ts-macmini-m4
remote_path = Services/jiangshan-map
EOF
    log_info "Created config/deploy.cfg.example — copy to config/deploy.cfg and edit."
  fi
  log_ok "Init complete."
}

start_service() {
  if is_running; then log_ok "Already running (pid $(cat "$PIDFILE")) — idempotent, exit 0"; return 0; fi
  # 端口已被监听但 pidfile 缺失/失效（如 launchd 直接拉起的实例）：视为已在
  # 运行，直接返回(0)，不再启动第二个实例。
  local listener; listener="$(port_listener_pid)"
  if [[ -n "${listener:-}" ]]; then
    log_ok "Port $PORT already in use (pid $listener) — already running, skip second start, exit 0"
    return 0
  fi
  rm -f "$PIDFILE"
  mkdir -p "$SCRIPT_DIR/run"
  log_step "Starting $SERVICE on port $PORT …"
  PORT="$PORT" nohup "${START_CMD[@]}" >>"$LOGFILE" 2>&1 &
  echo $! >"$PIDFILE"; sleep 1
  if is_running; then
    log_ok "Started.  pid $(cat "$PIDFILE")  →  http://localhost:$PORT"
  else
    log_error "Failed to start. See $LOGFILE"; rm -f "$PIDFILE"; return 1
  fi
  return 0
}

cmd_start() {
  if unit_managed_here; then
    # 云端镜像：用户单元托管；start = 运行意图（enable --now，幂等）。
    usvc enable --now "$SYSTEMD_UNIT" || { log_error "systemctl --user enable --now $SYSTEMD_UNIT failed"; exit 1; }
    wait_health || { log_error "/health not passing after ${JM_HEALTH_WAIT:-15}s."; exit 1; }
    log_ok "Running under $SYSTEMD_UNIT (pid $(unit_main_pid))  →  http://localhost:$PORT"
    return 0
  fi
  if daemon_managed_here; then
    # 本目录实例由 KeepAlive 保活，start 幂等。
    log_ok "Managed by system LaunchDaemon ($LAUNCHD_LABEL) — instance kept alive; start is a no-op."
    return 0
  fi
  if port_held_elsewhere; then
    # 同机另一副本（~/Services 生产实例）占着端口：Test 与生产同端口不能并存。
    log_error "端口 $PORT 已被本服务的生产实例占用（~/Services 副本，系统 Daemon 托管）。"
    log_error "Test 与生产同端口不能并存：要跑本目录实例，先停生产（去 ~/Services 副本执行 stop 会给出 sudo 命令）。"
    exit 1
  fi
  # 有章 = 生产副本（此前被停用）：v2.6 enable = load -w（清持久禁用 + 加载，
  # KeepAlive 立即拉起）；darwin 27 上 bootstrap 组合对 unload 过的服务报 I/O error 5，弃用。
  if is_prod_instance; then
    # 未加载 → load -w；已加载但进程已退出（恢复关闭时崩溃）→ kickstart。
    if ! rc_launchd_start; then
      log_error "免密启动失败：svc-ctl helper 未安装或调用失败（root 一次性安装）：sudo bash ~/Services/install-svc-ctl.sh"
      return 1
    fi
    sleep 2
    if wait_health; then
      log_ok "已回托管。  pid $(port_listener_pid)  →  http://localhost:$PORT"
      return 0
    fi
    log_error "已交给 launchd 启动，但健康检查未通过。看日志与 launchctl print system/$LAUNCHD_LABEL。"
    exit 1
  fi
  start_service || exit 1
}

cmd_stop() {
  if unit_managed_here; then
    # 人工停服：disable --now（停止且不随 linger 自启），直到下次 start。
    usvc disable --now "$SYSTEMD_UNIT" || { log_error "systemctl --user disable --now $SYSTEMD_UNIT failed"; exit 1; }
    log_ok "Stopped ($SYSTEMD_UNIT disabled; ./manage.sh start brings it back)."
    return 0
  fi
  local grc=0; guard_prod_daemon_stop || grc=$?
  [[ "$grc" -eq 0 ]] && return 0   # guard 已真停
  [[ "$grc" -eq 2 ]] && exit 1     # 托管但 helper 缺失：拒绝假成功（面板如实显示失败）
  if port_held_elsewhere; then
    log_error "端口 $PORT 上的实例属于生产副本（~/Services，系统 Daemon 托管），不属于本目录——本目录无可停。"
    log_error "要停生产：去 ~/Services 副本执行 ./manage.sh stop（同样会给 sudo 命令），或直接 sudo bootout。"
    exit 1
  fi
  # 停止目标 = pidfile 里的 PID + 监听 $PORT 的本目录实例。Test 模式（本目录
  # nohup）实例有 pidfile；launchd 直接拉起的实例没有——只认 pidfile 会
  # 「nothing to stop」，restart 就成了空转。身份不确认的进程绝不杀。
  local targets=() pid t dup
  if [[ -f "$PIDFILE" ]]; then
    pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    if [[ -n "${pid:-}" ]] && alive "$pid"; then
      if pid_is_ours "$pid"; then
        targets+=("$pid")
      else
        log_warn "pidfile pid $pid is not this checkout's $SERVICE (stale pidfile?) — not killing it."
      fi
    else
      log_warn "Process not running."
    fi
  fi
  while IFS= read -r pid; do
    if [[ -n "$pid" ]]; then
      dup=0
      if [[ ${#targets[@]} -gt 0 ]]; then
        for t in "${targets[@]}"; do
          if [[ "$t" == "$pid" ]]; then dup=1; break; fi
        done
      fi
      if [[ "$dup" != 1 ]]; then targets+=("$pid"); fi
    fi
  done < <(confirmed_server_pids)

  if [[ ${#targets[@]} -eq 0 ]]; then
    log_warn "No pidfile and no confirmed $SERVICE instance on port $PORT — nothing to stop."
    rm -f "$PIDFILE"
    return 0
  fi

  log_step "Stopping $SERVICE (pid ${targets[*]}) …"
  local failed=0
  for pid in "${targets[@]}"; do
    stop_pid "$pid" || { log_error "Could not stop pid $pid."; failed=1; }
  done
  rm -f "$PIDFILE"
  if [[ "$failed" == 1 ]]; then return 1; fi
  # KeepAlive=true 的 launchd 会在老实例死掉的瞬间拉起新实例：老 PID 全死即视
  # 为停止成功（要真正停住 launchd 服务需 sudo bootout，不属于本脚本）。
  local respawned; respawned="$(confirmed_server_pids | head -n 1)"
  if [[ -n "${respawned:-}" ]]; then
    log_ok "Old instance stopped (launchd KeepAlive already respawned pid $respawned)."
  else
    log_ok "Stopped."
  fi
  return 0
}

cmd_restart() {
  log_step "Restarting $SERVICE …"
  if unit_managed_here; then
    # 云端镜像：人工停服中 restart = start；否则 systemctl --user restart（与恢复策略无关）。
    if unit_disabled; then cmd_start; return; fi
    usvc restart "$SYSTEMD_UNIT" || { log_error "systemctl --user restart $SYSTEMD_UNIT failed"; return 1; }
    log_info "Waiting for health check (GET /health) …"
    wait_health || { log_error "Restart failed: /health not passing after ${JM_HEALTH_WAIT:-15}s."; return 1; }
    log_ok "Restarted.  pid $(unit_main_pid)  →  http://localhost:$PORT"
    return 0
  fi
  # 本目录实例被系统 Daemon 托管：svc-ctl kickstart -k 显式重启（自动恢复关闭时
  # 同样有效）；策略待生效时改走 unload/load 按新 KeepAlive 重新加载。绝不 nohup 第二实例。
  if daemon_managed_here || recovery_managed; then  # 进程已退出/已人工停止的生产副本同样走 launchd
    log_info "system LaunchDaemon — restarting via svc-ctl …"
    rc_launchd_restart || { log_error "Restart failed: svc-ctl restart of $LAUNCHD_LABEL failed."; return 1; }
  elif port_held_elsewhere; then
    log_error "端口 $PORT 被生产实例（~/Services 副本）占用——restart 不越目录杀生产进程。"
    log_error "要重启生产：去 ~/Services 副本执行 ./manage.sh restart。"
    exit 1
  else
    # 先记下旧实例，restart 结束时必须换成新进程。
    local old_pids=" " pid
    while IFS= read -r pid; do
      if [[ -n "$pid" ]]; then old_pids+="$pid "; fi
    done < <(confirmed_server_pids)
    cmd_stop || { log_error "Restart failed: old instance would not stop."; return 1; }

    # Test（非托管）：nohup 拉起本目录实例；查不到 launchctl → 退化为
    # ${JM_LAUNCHD_GRACE:-5}s 观察窗判断（非 mac 宿主）。
    local md=0
    launchd_managed || md=$?
    if [[ "$md" -eq 0 ]]; then
      log_info "launchd ($LAUNCHD_LABEL) KeepAlive owns respawn — waiting for it; never starting a second instance."
    elif [[ "$md" -eq 1 ]]; then
      log_info "Not launchd-managed (label $LAUNCHD_LABEL not loaded) — starting via nohup."
      start_service || { log_error "Restart failed: start failed."; return 1; }
    else
      local grace="${JM_LAUNCHD_GRACE:-5}" i respawned=""
      for ((i = 0; i < grace * 2; i++)); do
        while IFS= read -r pid; do
          if [[ -n "$pid" ]]; then
            if [[ "$old_pids" != *" $pid "* ]]; then respawned="$pid"; break 2; fi
          fi
        done < <(confirmed_server_pids)
        sleep 0.5
      done
      if [[ -n "$respawned" ]]; then
        log_info "Instance respawned externally (launchd KeepAlive, pid $respawned) — not starting a second one."
      else
        start_service || { log_error "Restart failed: start failed."; return 1; }
      fi
    fi
  fi

  # 健康检查不通过就不算重启完成——否则卡死的服务也会被报成「重启完成」。
  log_info "Waiting for health check (GET /health) …"
  if wait_health; then
    local now; now="$(confirmed_server_pids | head -n 1)"
    log_ok "Restarted.  pid ${now:-unknown}  →  http://localhost:$PORT"
    return 0
  fi
  log_error "Restart failed: /health not passing after ${JM_HEALTH_WAIT:-15}s."
  return 1
}

cmd_status() {
  local json=false
  case "${1:-}" in "") ;; --json) json=true ;; *) usage >&2; return 2 ;; esac
  local pid="" health="not responding"
  if unit_managed_here; then
    pid="$(unit_main_pid)"
  elif is_running; then
    pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  fi
  if [[ -z "${pid:-}" ]] && ! unit_managed_here; then
    pid="$(confirmed_server_pids | head -n 1)"   # launchd 拉起的实例无 pidfile
  fi
  if [[ -n "${pid:-}" ]]; then
    if command -v curl &>/dev/null; then
      curl -sf --max-time 3 "http://127.0.0.1:$PORT/health" &>/dev/null && health="OK" || true
      [[ "$health" != "OK" ]] && health="FAILED"
    fi
  fi
  local state="not running"
  if [[ "$health" == "OK" ]]; then
    state="running"
    [[ -n "${pid:-}" ]] && state="running (PID $pid)"
  elif [[ -n "${pid:-}" ]]; then
    state="running (PID $pid)"
  fi
  # 生命周期四态（方案二；互斥完备，巡检者按 Lifecycle 行豁免/判异常）。
  local lifecycle="not installed"
  if unit_managed_here; then
    if usvc is-active --quiet "$SYSTEMD_UNIT"; then lifecycle="running"
    elif unit_disabled; then lifecycle="stopped (intentional)"
    else lifecycle="down"
    fi
  elif plist_present; then
    if rc_launchd_running; then lifecycle="running"
    elif system_managed; then lifecycle="down"   # 已加载但进程已退出
    elif is_disabled; then lifecycle="stopped (intentional)"
    else lifecycle="down"
    fi
  fi
  local rc=0
  if [[ "$lifecycle" != "stopped (intentional)" ]]; then
    [[ -n "${pid:-}" && "$health" == "OK" ]] || rc=1
  fi
  if [[ "$json" == true ]]; then
    rc_status_json "$lifecycle" "$health" "http://localhost:$PORT" "$rc"
    return "$rc"
  fi
  echo -e "${CYAN}┌─ $SERVICE (physical) · port $PORT ─────────────────${NC}"
  box_line "Status"  "$state"
  box_line "URL"     "http://localhost:$PORT"
  box_line "Health"  "$health"
  box_line "Public"  "https://deanchen.me/jiangshan-map/ (GitHub Pages, upstream repo)"
  box_line "Log"     "${LOGFILE#$SCRIPT_DIR/}"
  echo "Lifecycle: $lifecycle"
  rc_read; rc_recovery_line
  echo -e "${CYAN}└──────────────────────────────────────────────────${NC}"
  # 有意停用是合法状态不算故障 → exit 0（巡检豁免的机器依据）；
  # 全绿才 exit 0：未运行或健康失败 → 非零（监控依赖）
  return "$rc"
}

cmd_logs() {
  [[ -f "$LOGFILE" ]] || { log_warn "No log yet: $LOGFILE"; exit 0; }
  log_info "Tailing $LOGFILE (Ctrl-C to exit) …"
  tail -f "$LOGFILE"
}

# ── install-daemon / uninstall-daemon：生产托管显式安装（需 root 执行打印的命令）──
# 防呆是本命令的核心：先判章——Test 机（无部署章）一律拒绝——Test 绝不托管
# 给系统（2026-11-13 规约）；有章才查 plist 模板并打印准确 sudo 指令。
cmd_install_daemon() {
  if is_prod_instance; then
    local src="$SCRIPT_DIR/deploy/$LAUNCHD_LABEL.plist"
    [[ -f "$src" ]] || { log_error "Missing plist template $src"; exit 1; }
    log_ok "生产实例（部署章在身）。安装命令（需 root，可用 ! 前缀执行）："
    echo "  sudo install -o root -g wheel -m 644 '$src' /Library/LaunchDaemons/$LAUNCHD_LABEL.plist"
    echo "  sudo launchctl bootstrap system /Library/LaunchDaemons/$LAUNCHD_LABEL.plist"
    log_info "托管后：restart 免 sudo（kill+KeepAlive）；真正停用用 sudo bootout 或 ./manage.sh stop。"
  else
    log_error "拒绝安装：本目录无部署章（config/env ≠ production）——这是 Test 检出，Test 不托管给系统。"
    log_error "生产副本由 deploy-local 盖章；盖章后在生产副本上执行本命令。"
    exit 1
  fi
}

cmd_uninstall_daemon() {
  if is_prod_instance; then
    log_ok "生产机卸载托管命令（需 root）："
    echo "  sudo launchctl bootout system/$LAUNCHD_LABEL 2>/dev/null"
    echo "  sudo rm /Library/LaunchDaemons/$LAUNCHD_LABEL.plist"
    log_info "卸载后本目录 ./manage.sh start 即回到 Test 形态（nohup）。"
  else
    log_error "本目录无部署章（Test 检出本就不该有托管），无需卸载。"
    exit 1
  fi
}

cmd_deploy() {
  local dry_run=false
  while [[ $# -gt 0 ]]; do case "$1" in -d|--dry-run) dry_run=true;; *) log_error "Unknown opt: $1"; exit 1;; esac; shift; done
  local cfg="$SCRIPT_DIR/config/deploy.cfg"
  [[ -f "$cfg" ]] || { log_error "config/deploy.cfg not found. Copy from .example."; exit 1; }
  local env_val
  env_val="$(grep '^env' "$cfg" | head -1 | cut -d '=' -f2 | xargs || true)"
  [[ "$env_val" == production || "$env_val" == test ]] || { log_error "deploy.cfg: env must be production or test"; exit 1; }
  refuse_if_prod_source && exit 1
  local branch; branch="$(git -C "$SCRIPT_DIR" branch --show-current)"
  [[ -n "$branch" ]] || { log_error "detached HEAD — checkout a branch first."; exit 1; }

  # 1. 只发布已提交内容
  if [[ -n "$(git -C "$SCRIPT_DIR" status --porcelain)" ]]; then
    log_error "工作区有未提交改动——先 commit 再 deploy（deploy 只发布已提交内容）"
    git -C "$SCRIPT_DIR" status --porcelain | head -5
    exit 1
  fi

  # 2. 发布闸：零依赖校验套件全绿才推
  local node_bin; node_bin="$(pick_node)"
  [[ -n "$node_bin" ]] || { log_error "node 不可用——发布前验证（scripts/validate_atlas.js）无法执行"; exit 1; }
  if [[ "$dry_run" == true ]]; then
    log_info "DRY RUN ($env_val): 验证 ✓ → git push origin $branch（koven2049/jiangshan-map）"
    return 0
  fi
  log_step "发布闸：node scripts/validate_atlas.js …"
  "$node_bin" scripts/validate_atlas.js \
    || { log_error "验证未通过——不发布"; exit 1; }

  # 3. 发布：唯一目标 = origin（koven2049 fork），不推任何其他仓
  log_step "推送 origin（koven2049/jiangshan-map）…"
  git -C "$SCRIPT_DIR" push origin "$branch" || { log_error "推 origin 失败"; exit 1; }
  log_ok "已发布 → origin（koven2049/jiangshan-map）。"
}

cmd_deploy_local() {
  # 同机部署正门：本机开发 = 本机生产（mini 常态）。不走 SSH、不查
  # deploy-check（它拦的就是"目标=本机"，那是给跨机 deploy 防配置错指的）。
  local dry_run=false target=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--dry-run) dry_run=true ;;
      -*) log_error "Unknown opt: $1"; exit 1 ;;
      *) [[ -n "$target" ]] && { log_error "多余的参数: $1"; exit 1; }; target="$1" ;;
    esac; shift
  done
  target="${target:-$HOME/Services/$(basename "$SCRIPT_DIR")}"
  local excl="$SCRIPT_DIR/.rsync-exclude"
  [[ -f "$excl" ]] || { log_error ".rsync-exclude missing — refusing bare --delete deploy."; exit 1; }
  [[ -d "$target" ]] || { log_error "目标目录不存在: ${target}（不自动创建，防拼错路径静默部署；确认后 mkdir -p）"; exit 1; }
  [[ "$(cd "$target" && pwd)" == "$SCRIPT_DIR" ]] && { log_error "目标与源目录相同，拒绝执行"; exit 1; }
  refuse_if_prod_source && exit 1
  local args=(-avz --delete --exclude-from="$excl")
  [[ "$dry_run" == true ]] && args+=(--dry-run)
  log_info "Deploying (local) → ${target} …"
  rsync "${args[@]}" "$SCRIPT_DIR/" "$target/"
  if [[ "$dry_run" == true ]]; then
    log_warn "Dry-run only — 检查列表里不得出现 data/ logs/ config/*.cfg，确认后去掉 -d 正式部署"
  else
    # 部署盖章（唯一写入点，每次部署重盖）
    mkdir -p "$target/config"; echo production > "$target/config/env"
    log_ok "Deploy complete (code only). 本机执行: cd ${target} && ./manage.sh init && ./manage.sh restart"
  fi
}

# 云端镜像部署：rsync 代码到 config/deploy.cfg 的 mirror_target（user@host:path，
# 公网静态站点的 docroot），随后盖章。镜像目录整体对外可读，额外排除
# .workflow/ .github/；远端自有的 health 探活文件由 .rsync-exclude 保护。
cmd_deploy_mirror() {
  local dry_run=false
  while [[ $# -gt 0 ]]; do case "$1" in -d|--dry-run) dry_run=true;; *) log_error "Unknown opt: $1"; exit 1;; esac; shift; done
  local cfg="$SCRIPT_DIR/config/deploy.cfg" target host path
  [[ -f "$cfg" ]] || { log_error "config/deploy.cfg not found. Copy from .example."; exit 1; }
  target="$(grep '^mirror_target' "$cfg" | head -1 | cut -d '=' -f2- | xargs || true)"
  [[ "$target" == *:* ]] || { log_error "deploy.cfg: mirror_target (user@host:/path) missing"; exit 1; }
  host="${target%%:*}"; path="${target#*:}"
  refuse_if_prod_source && exit 1
  _check_deploy_target "$host" || { log_error "mirror_target points at this machine; use deploy-local"; exit 1; }
  local excl="$SCRIPT_DIR/.rsync-exclude"
  [[ -f "$excl" ]] || { log_error ".rsync-exclude missing — refusing bare --delete deploy."; exit 1; }
  ssh "$host" "test -d '$path'" || { log_error "Remote dir not found: $target"; exit 1; }
  local args=(-az -e ssh --itemize-changes --delete --exclude-from="$excl" --exclude=.workflow/ --exclude=.github/)
  [[ "$dry_run" == true ]] && args+=(--dry-run)
  log_info "Deploying (mirror) → ${target} …"
  rsync "${args[@]}" "$SCRIPT_DIR/" "$target/"
  if [[ "$dry_run" == true ]]; then
    log_warn "Dry-run only — 列表里不得出现 run/ logs/ config/ health，确认后去掉 -d"
    return 0
  fi
  # 部署盖章（唯一写入点，每次部署重盖）
  ssh "$host" "mkdir -p '$path/config' && echo production > '$path/config/env'"
  log_ok "Mirror deployed. 静态文件即时生效；manage.sh 变更后远端: ./manage.sh status"
}

pick_node() {
  local mise_bin
  if [[ "$OSTYPE" == darwin* && -f "$SCRIPT_DIR/mise.toml" ]]; then
    mise_bin="${HOME:-}/.local/bin/mise"
    [[ -x "$mise_bin" ]] || mise_bin="$(command -v mise || true)"
    if [[ -n "$mise_bin" ]]; then
      "$mise_bin" which node
      return
    fi
  fi
  command -v node || true
}

usage() {
  cat <<EOF
${SERVICE} (physical) — interactive historical atlas of China (static site)

Serves the repo root over HTTP from this directory (port $PORT). Deploy runs
entirely in this directory — validate, then push origin
(koven2049/jiangshan-map, the only publish target). Nothing is transferred
to any machine; no other remote is fetched or pushed.

Dual form: production (mini ~/Services copy, deploy-stamped) runs under a
system LaunchDaemon; the Linux cloud mirror (deploy-mirror, stamped) runs
under the systemd user unit $SYSTEMD_UNIT; a Test checkout (no stamp) runs
under nohup in this directory and is never installed into launchd.

Usage: ./manage.sh <command> [options]

Commands:
  init      Create run/ dir and config/deploy.cfg.example
  start     Start local static server on port $PORT (idempotent; managed:
            no-op; stamped: load back into launchd; Linux mirror: enable
            --now the user unit)
  stop      Stop server (managed: svc-ctl unload -w real stop; Linux mirror:
            disable --now; test: SIGTERM → SIGKILL, confirmed pids only);
            stays down until start
  restart   Restart now, whatever the recovery policy (managed: svc-ctl
            kickstart; Linux mirror: systemctl --user restart); /health
            gates exit 0
  status [--json]  Process + /health probe + Recovery (exit 0 only when
            fully green); --json prints the manage-sh.status/1 document
  recovery [status|enable|disable] [--json]  Exit recovery of the hosted
            process (mini: LaunchDaemon KeepAlive via svc-ctl; Linux mirror:
            systemd user unit drop-in). Run state is untouched
  logs      Tail server.log
  deploy [-d]  Validate → push origin (koven2049/jiangshan-map); refuses a
            production-stamped source. Validation uses the project Node from
            mise on macOS when available, otherwise Node on PATH.
  deploy-local [-d] [path]  Rsync code to local prod dir (same-machine dev);
            default $HOME/Services/<repo-name>; -d dry-run; stamps the target
  deploy-mirror [-d]  Rsync code to mirror_target (config/deploy.cfg, the
            Linux cloud mirror) and stamp it; -d dry-run
  install-daemon  Print sudo commands to install the LaunchDaemon from
            deploy/<label>.plist (production-stamped dirs only; Test refused)
  uninstall-daemon  Print sudo commands to unload and remove the daemon
  help      Show this help

Examples:
  ./manage.sh start
  ./manage.sh deploy -d
  ./manage.sh status --json
  ./manage.sh recovery disable
EOF
}

main() {
  local cmd="${1:-}"; [[ $# -gt 0 ]] && shift || true
  case "$cmd" in
    init) cmd_init;; start) cmd_start;; stop) cmd_stop;; restart) cmd_restart;;
    status) cmd_status "$@";; recovery) cmd_recovery "$@";; deploy-mirror) cmd_deploy_mirror "$@";; logs) cmd_logs "$@";; deploy) cmd_deploy "$@";; deploy-local) cmd_deploy_local "$@";;
    install-daemon) cmd_install_daemon;; uninstall-daemon) cmd_uninstall_daemon;;
    help|--help|-h) usage;;
    "") usage; exit 1;;
    *) log_error "Unknown command: $cmd"; usage; exit 1;;
  esac
}
main "$@"
